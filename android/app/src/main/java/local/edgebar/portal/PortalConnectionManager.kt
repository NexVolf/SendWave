package local.edgebar.portal

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.SystemClock
import android.provider.OpenableColumns
import android.provider.Settings
import androidx.core.content.FileProvider
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.BufferedSink
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.net.Inet4Address
import java.net.Inet6Address
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicReference

sealed class ConnectionState {
    data object Unpaired : ConnectionState()
    data object Disconnected : ConnectionState()
    data object Connecting : ConnectionState()
    data object WaitingMacApproval : ConnectionState()
    data class Connected(val host: String, val port: Int) : ConnectionState()
    data class Error(val message: String) : ConnectionState()
}

data class TransferProgressState(
    val active: Boolean = false,
    val fileName: String = "",
    val fileIndex: Int = 0,
    val totalFiles: Int = 0,
    val percent: Int = 0,
    val done: Boolean = false,
    val error: String? = null
)

data class ApkUpdateState(
    val available: Boolean = false,
    val info: ApkUpdateInfo? = null,
    val downloading: Boolean = false,
    val installing: Boolean = false,
    val progress: Int = 0,
    val readyToInstall: Boolean = false,
    val needInstallPermission: Boolean = false,
    val error: String? = null
)

class PortalConnectionManager private constructor(private val appContext: Context) {
    private val prefs = PortalPreferences(appContext)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    // Single-threaded IO writer preserves WebSocket frame order without blocking the UI thread.
    @OptIn(ExperimentalCoroutinesApi::class)
    private val wsWriteScope = CoroutineScope(SupervisorJob() + Dispatchers.IO.limitedParallelism(1))
    private val connectMutex = Mutex()

    private val _connectionState = MutableStateFlow<ConnectionState>(
        if (prefs.load().isPaired) ConnectionState.Disconnected else ConnectionState.Unpaired
    )
    val connectionState: StateFlow<ConnectionState> = _connectionState.asStateFlow()

    private val _transferState = MutableStateFlow(TransferProgressState())
    val transferState: StateFlow<TransferProgressState> = _transferState.asStateFlow()

    private val _preferredEdge = MutableStateFlow(prefs.load().edge)
    val preferredEdge: StateFlow<PortalEdge> = _preferredEdge.asStateFlow()

    private val _apkUpdate = MutableStateFlow(ApkUpdateState())
    val apkUpdate: StateFlow<ApkUpdateState> = _apkUpdate.asStateFlow()

    private val nsdManager = appContext.getSystemService(Context.NSD_SERVICE) as? NsdManager
    private val connectivityManager = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var wifiNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private val nsdResolveMutex = Mutex()
    private val discoveryFallbackMutex = Mutex()
    @Volatile
    private var lastKnownWifiSignature: String = ""
    private var reconnectJob: Job? = null
    private var apkPollJob: Job? = null
    @Volatile
    private var apkClient: OkHttpClient? = null
    @Volatile
    private var apkClientFingerprint: String = ""

    @Volatile
    private var activeClient: OkHttpClient? = null
    @Volatile
    private var activeWebSocket: WebSocket? = null
    @Volatile
    private var lastMoveSentMs: Long = 0L

    private val pendingTransfers = ConcurrentHashMap<String, CompletableDeferred<Result<String>>>()

    val mesh: PortalMeshCoordinator by lazy {
        PortalMeshCoordinator(
            context = appContext,
            sendPrimaryWs = { text -> sendRawWs(text) },
            primaryMacConfigProvider = { prefs.load() }
        )
    }

    fun sendRawWs(text: String): Boolean {
        val ws = activeWebSocket ?: return false
        wsWriteScope.launch { ws.send(text) }
        return true
    }

    /** WebSocket loss is an exit path: the phone overlay must never outlive the link. */
    private fun onLinkLost(why: String) {
        PortalLog.w("websocket disconnected ($why) -> teardown overlay")
        DragPortalOverlayManager.activeInstance?.teardownPortal("websocket_disconnected")
    }

    fun sendPortalClose(dragId: String) {
        wsWriteScope.launch {
            val ws = activeWebSocket
            if (ws == null) {
                PortalLog.w("portal_close skipped for $dragId: no WebSocket")
            } else {
                ws.send(PortalProtocol.encodePortalClose(dragId))
            }
        }
    }

    fun sendAnimSync(state: String, progress: Double, y: Double, gradientPhaseSeed: Double) {
        wsWriteScope.launch {
            activeWebSocket?.send(PortalProtocol.encodeAnimSync(state, progress, y, gradientPhaseSeed))
        }
    }

    fun currentConfig(): PairedMacConfig = prefs.load()

    fun setPreferredEdge(edge: PortalEdge) {
        prefs.setPreferredEdge(edge)
        _preferredEdge.value = edge
    }

    fun startDiscoveryAndConnect() {
        registerWifiNetworkCallback()
        startNsdDiscovery()
        startApkUpdatePolling()
        val cfg = prefs.load()
        if (cfg.isPaired) {
            scope.launch {
                val ok = ensureConnected(cfg)
                if (!ok) scheduleReconnectLoop()
            }
        } else {
            _connectionState.value = ConnectionState.Unpaired
        }
    }

    fun unpair() {
        reconnectJob?.cancel()
        val old = activeWebSocket
        activeWebSocket = null
        old?.close(1000, "Unpaired")
        prefs.clearPairing()
        _apkUpdate.value = ApkUpdateState()
        _connectionState.value = ConnectionState.Unpaired
    }

    suspend fun pairWithQr(payload: PairingQrPayload): Result<PairedMacConfig> = connectMutex.withLock {
        reconnectJob?.cancel()
        val prev = activeWebSocket
        activeWebSocket = null
        prev?.close(1000, "Re-pairing")

        _connectionState.value = ConnectionState.WaitingMacApproval
        val localIfaces = LanDiscoveryHelper.localLanInterfaces(appContext)
        val candidates = LanDiscoveryHelper.orderCandidateHosts(
            listOf(payload.host) + payload.fallbackHosts,
            localIfaces
        )

        var lastTransportFailure: Throwable? = null
        for (host in candidates) {
            when (val attempt = attemptPairHost(host, payload.wsPort, payload.httpPort, payload)) {
                is PairAttemptOutcome.Completed -> return@withLock attempt.result
                is PairAttemptOutcome.Unreachable -> lastTransportFailure = attempt.error
            }
        }

        // Hotspot / multi-NIC fallback: QR IP unreachable; scan LAN matching exact QR fingerprint.
        val discovered = LanDiscoveryHelper.discoverMacEndpoint(
            context = appContext,
            expectedFingerprint = payload.fingerprint,
            preferredWsPort = payload.wsPort
        )
        if (discovered != null && discovered.host !in candidates) {
            when (val attempt = attemptPairHost(discovered.host, discovered.wsPort, discovered.httpPort, payload)) {
                is PairAttemptOutcome.Completed -> return@withLock attempt.result
                is PairAttemptOutcome.Unreachable -> lastTransportFailure = attempt.error
            }
        }

        val err = lastTransportFailure ?: IllegalStateException("Could not reach Mac on Wi-Fi/hotspot")
        _connectionState.value = ConnectionState.Error(err.message ?: "Could not reach Mac")
        Result.failure(err)
    }

    private sealed class PairAttemptOutcome {
        data class Completed(val result: Result<PairedMacConfig>) : PairAttemptOutcome()
        data class Unreachable(val error: Throwable) : PairAttemptOutcome()
    }

    private suspend fun attemptPairHost(
        host: String,
        wsPort: Int,
        httpPortFallback: Int,
        payload: PairingQrPayload
    ): PairAttemptOutcome {
        val opened = CompletableDeferred<Boolean>()
        val deferred = CompletableDeferred<Result<PairedMacConfig>>()
        val client = buildPinnedClient(payload.fingerprint)
        activeClient = client

        val request = Request.Builder()
            .url("wss://$host:$wsPort/")
            .build()

        val socketRef = AtomicReference<WebSocket?>(null)
        val ws = client.newWebSocket(request, object : WebSocketListener() {
            private fun isCurrent(webSocket: WebSocket): Boolean =
                socketRef.get() === webSocket && activeWebSocket === webSocket

            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (!isCurrent(webSocket)) {
                    webSocket.close(1000, "Stale")
                    return
                }
                opened.complete(true)
                val id = mesh.localIdentity
                val hello = PortalProtocol.encodeHello(
                    deviceName = prefs.deviceName(),
                    token = payload.secret,
                    deviceId = id.deviceId,
                    ed25519Pub = id.ed25519PublicB64,
                    preferredMode = mesh.requestedMode.value,
                    clipboardEnabled = mesh.clipboardShareEnabled.value,
                    appVersion = BuildConfig.VERSION_NAME,
                    versionCode = BuildConfig.VERSION_CODE
                )
                webSocket.send(hello)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (!isCurrent(webSocket)) return
                when (val msg = PortalProtocol.decode(text)) {
                    is IncomingPortalMessage.HelloAck -> {
                        msg.apk?.let { noteApkInfo(it) }
                        if (msg.accepted && !msg.deviceToken.isNullOrBlank()) {
                            val httpPort = if (msg.httpPort > 0) msg.httpPort else httpPortFallback
                            prefs.savePairing(
                                host = host,
                                wsPort = wsPort,
                                httpPort = httpPort,
                                fingerprint = payload.fingerprint,
                                deviceToken = msg.deviceToken,
                                deviceId = msg.deviceId
                            )
                            val saved = prefs.load()
                            _connectionState.value = ConnectionState.Connected(saved.host, saved.wsPort)
                            mesh.syncPrimaryMacPeerRecord(status = PortalPeerStatus.ONLINE)
                            deferred.complete(Result.success(saved))
                        } else {
                            val reason = msg.reason ?: "Denied by Mac"
                            _connectionState.value = ConnectionState.Error(reason)
                            deferred.complete(Result.failure(IllegalStateException(reason)))
                            activeWebSocket = null
                            webSocket.close(1000, "Rejected")
                        }
                    }
                    is IncomingPortalMessage.TransferProgress -> handleTransferProgress(msg)
                    is IncomingPortalMessage.TransferDone -> handleTransferDone(msg)
                    is IncomingPortalMessage.ApkUpdate -> noteApkInfo(msg.info)
                    is IncomingPortalMessage.ProtocolError -> handleServerError(msg)
                    else -> if (msg != null) mesh.handleIncomingControlMessage(msg, prefs.load().deviceId)
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (!isCurrent(webSocket)) return
                activeWebSocket = null
                onLinkLost("pair_failure")
                if (!opened.isCompleted) {
                    opened.complete(false)
                }
                if (!deferred.isCompleted) {
                    deferred.complete(Result.failure(t))
                } else {
                    _connectionState.value = ConnectionState.Disconnected
                    scheduleReconnectLoop()
                }
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (!isCurrent(webSocket)) return
                activeWebSocket = null
                onLinkLost("pair_closed")
                if (!opened.isCompleted) {
                    opened.complete(false)
                }
                if (!deferred.isCompleted) {
                    val err = reason.ifBlank { "Closed during pairing" }
                    deferred.complete(Result.failure(IllegalStateException(err)))
                } else if (prefs.load().isPaired) {
                    _connectionState.value = ConnectionState.Disconnected
                    scheduleReconnectLoop()
                }
            }
        })
        socketRef.set(ws)
        activeWebSocket = ws

        val isOpen = withTimeoutOrNull(4_800L) { opened.await() } ?: false
        if (!isOpen) {
            if (activeWebSocket === ws) {
                activeWebSocket = null
            }
            ws.cancel()
            val err = if (deferred.isCompleted) {
                deferred.await().exceptionOrNull() ?: IllegalStateException("Cannot reach $host:$wsPort")
            } else {
                IllegalStateException("Timed out reaching $host:$wsPort")
            }
            return PairAttemptOutcome.Unreachable(err)
        }

        val outcome = withTimeoutOrNull(45_000L) { deferred.await() }
            ?: Result.failure(IllegalStateException("Timed out waiting for Mac approval"))
        return PairAttemptOutcome.Completed(outcome)
    }

    // MARK: - Live Drag Streaming (Path A Global Drag & Path B In-App Gallery Drag)

    fun beginLiveDrag(
        dragId: String,
        name: String,
        size: Long,
        mime: String,
        thumbnailBase64: String?,
        edge: PortalEdge,
        normalizedY: Double
    ) {
        val cfg = prefs.load()
        if (!cfg.isPaired) return
        lastMoveSentMs = 0L

        wsWriteScope.launch {
            val ws = activeWebSocket ?: if (ensureConnected(cfg)) activeWebSocket else null
            ws ?: return@launch
            ws.send(PortalProtocol.encodeDragStart(dragId, name, size, mime, thumbnailBase64))
            ws.send(PortalProtocol.encodePortalOpen(dragId, edge, normalizedY))
        }
    }

    fun sendLiveDragMove(dragId: String, progress: Double, normalizedY: Double) {
        val now = SystemClock.uptimeMillis()
        if (now - lastMoveSentMs < 16L) return
        lastMoveSentMs = now
        wsWriteScope.launch {
            activeWebSocket?.send(PortalProtocol.encodeDragMove(dragId, progress, normalizedY))
        }
    }

    fun cancelLiveDrag(dragId: String) {
        wsWriteScope.launch {
            val ws = activeWebSocket
            if (ws == null) {
                PortalLog.w("cancelLiveDrag($dragId): no WebSocket for drag_cancel/portal_close")
                return@launch
            }
            PortalLog.i("drag_cancel + portal_close sent dragId=$dragId")
            runCatching {
                ws.send(PortalProtocol.encodeDragCancel(dragId))
                ws.send(PortalProtocol.encodePortalClose(dragId))
            }.onFailure { PortalLog.w("cancelLiveDrag send failed: ${it.message}") }
        }
    }

    suspend fun completeLiveDragDrop(
        context: Context,
        primaryDragId: String,
        uris: List<Uri>
    ): Result<Unit> = withContext(Dispatchers.IO) {
        if (uris.isEmpty()) {
            cancelLiveDrag(primaryDragId)
            return@withContext Result.failure(IllegalArgumentException("No readable files in drop"))
        }
        val cfg = prefs.load()
        if (!cfg.isPaired || !ensureConnected(cfg)) {
            cancelLiveDrag(primaryDragId)
            return@withContext Result.failure(IllegalStateException("Not connected to Mac"))
        }

        val resolver = context.contentResolver
        for ((index, uri) in uris.withIndex()) {
            val id = if (index == 0) primaryDragId else UUID.randomUUID().toString()
            val result = runCatching {
                withTimeout(30_000L + 5_000L) {
                    streamSingleFile(
                        resolver = resolver,
                        cfg = cfg,
                        uri = uri,
                        dragId = id,
                        sendOpenSequence = index > 0,
                        fileIndex = index + 1,
                        totalFiles = uris.size
                    )
                }
            }.getOrElse { Result.failure(it) }
            if (result.isFailure) {
                return@withContext Result.failure(result.exceptionOrNull()!!)
            }
        }
        Result.success(Unit)
    }

    suspend fun sendFiles(context: Context, uris: List<Uri>): Result<Unit> = withContext(Dispatchers.IO) {
        if (uris.isEmpty()) return@withContext Result.failure(IllegalArgumentException("No files selected"))

        val cfg = prefs.load()
        if (!cfg.isPaired) {
            return@withContext Result.failure(IllegalStateException("Not paired with a Mac yet"))
        }
        if (!ensureConnected(cfg)) {
            return@withContext Result.failure(IllegalStateException("Could not reach paired Mac on LAN (${cfg.host}:${cfg.wsPort})"))
        }

        val resolver = context.contentResolver
        for ((index, uri) in uris.withIndex()) {
            val dragId = UUID.randomUUID().toString()
            val result = runCatching {
                withTimeout(35_000L) {
                    streamSingleFile(
                        resolver = resolver,
                        cfg = cfg,
                        uri = uri,
                        dragId = dragId,
                        sendOpenSequence = true,
                        fileIndex = index + 1,
                        totalFiles = uris.size
                    )
                }
            }.getOrElse { Result.failure(it) }
            if (result.isFailure) {
                return@withContext Result.failure(result.exceptionOrNull()!!)
            }
        }
        Result.success(Unit)
    }

    private suspend fun streamSingleFile(
        resolver: ContentResolver,
        cfg: PairedMacConfig,
        uri: Uri,
        dragId: String,
        sendOpenSequence: Boolean,
        fileIndex: Int,
        totalFiles: Int
    ): Result<String> {
        val meta = runCatching { queryFileMeta(resolver, uri) }.getOrElse { err ->
            cancelLiveDrag(dragId)
            return Result.failure(err)
        }

        _transferState.value = TransferProgressState(
            active = true,
            fileName = meta.name,
            fileIndex = fileIndex,
            totalFiles = totalFiles,
            percent = 0,
            done = false,
            error = null
        )

        val ws = activeWebSocket ?: return Result.failure(IllegalStateException("WebSocket disconnected"))
        val edge = cfg.edge

        if (sendOpenSequence) {
            val thumb = ThumbnailGenerator.generateBase64(resolver, uri, meta.mime)
            ws.send(PortalProtocol.encodeDragStart(dragId, meta.name, meta.size, meta.mime, thumb))
            ws.send(PortalProtocol.encodePortalOpen(dragId, edge, 0.45))

            val animSteps = 10
            for (step in 1..animSteps) {
                delay(22)
                ws.send(PortalProtocol.encodeDragMove(dragId, 0.88 * (step.toDouble() / animSteps), 0.45))
            }
        } else {
            // Ensure drag_start metadata matches actual dropped URI before drag_drop.
            val thumb = ThumbnailGenerator.generateBase64(resolver, uri, meta.mime)
            ws.send(PortalProtocol.encodeDragStart(dragId, meta.name, meta.size, meta.mime, thumb))
            delay(35)
        }

        ws.send(PortalProtocol.encodeDragDrop(dragId))

        val completionDeferred = CompletableDeferred<Result<String>>()
        pendingTransfers[dragId] = completionDeferred

        val callerJob = currentCoroutineContext()[Job]
        val client = activeClient ?: buildPinnedClient(cfg.fingerprint).also { activeClient = it }
        val streamingBody = object : RequestBody() {
            override fun contentType() = meta.mime.toMediaTypeOrNull()
            override fun contentLength() = meta.size

            override fun writeTo(sink: BufferedSink) {
                val input = resolver.openInputStream(uri)
                    ?: throw IllegalStateException("Cannot open URI for reading: $uri")
                input.use { stream ->
                    val buffer = ByteArray(64 * 1024)
                    var sent = 0L
                    while (true) {
                        callerJob?.ensureActive()
                        val read = stream.read(buffer)
                        if (read <= 0) break
                        sink.write(buffer, 0, read)
                        sent += read
                        if (meta.size > 0) {
                            val pct = ((sent * 100) / meta.size).toInt().coerceIn(0, 100)
                            _transferState.value = _transferState.value.copy(percent = pct)
                        }
                    }
                }
            }
        }

        val uploadRequest = Request.Builder()
            .url("https://${cfg.host}:${cfg.httpPort}/upload?id=$dragId")
            .header("X-Portal-Id", dragId)
            .header("X-Portal-Token", cfg.deviceToken)
            .header("X-Portal-Filename", meta.name)
            .header("Connection", "close")
            .put(streamingBody)
            .build()

        val httpResult = runCatching {
            client.newCall(uploadRequest).execute().use { response ->
                val body = response.body?.string().orEmpty()
                if (!response.isSuccessful) {
                    throw IllegalStateException("Upload failed (${response.code}): $body")
                }
                body
            }
        }

        if (httpResult.isFailure) {
            pendingTransfers.remove(dragId)
            ws.send(PortalProtocol.encodeDragCancel(dragId))
            sendPortalClose(dragId)
            val err = httpResult.exceptionOrNull()?.message ?: "Upload failed"
            PortalLog.e("upload failed dragId=$dragId: $err")
            _transferState.value = _transferState.value.copy(active = false, error = err)
            return Result.failure(httpResult.exceptionOrNull()!!)
        }

        val finalResult = withTimeoutOrNull(5_000L) { completionDeferred.await() }
            ?: Result.success(httpResult.getOrDefault(""))
        pendingTransfers.remove(dragId)
        // Every transfer terminal path closes the Mac-side HUD, success or failure.
        sendPortalClose(dragId)

        if (finalResult.isSuccess) {
            _transferState.value = _transferState.value.copy(
                active = fileIndex < totalFiles,
                percent = 100,
                done = fileIndex == totalFiles
            )
        } else {
            _transferState.value = _transferState.value.copy(
                active = false,
                error = finalResult.exceptionOrNull()?.message
            )
        }
        return finalResult
    }

    private enum class ConnectAttempt {
        CONNECTED,
        UNREACHABLE,
        AUTH_REJECTED
    }

    private suspend fun ensureConnected(cfg: PairedMacConfig): Boolean = connectMutex.withLock {
        if (_connectionState.value is ConnectionState.Connected && activeWebSocket != null) {
            return true
        }
        val currentCfg = prefs.load()
        if (!currentCfg.isPaired) return false

        val direct = connectAndWait(currentCfg)
        if (direct == ConnectAttempt.CONNECTED) return true
        if (direct == ConnectAttempt.AUTH_REJECTED) return false

        val discovered = discoveryFallbackMutex.withLock {
            LanDiscoveryHelper.discoverMacEndpoint(
                context = appContext,
                expectedFingerprint = currentCfg.fingerprint,
                preferredWsPort = currentCfg.wsPort
            )
        } ?: return false

        if (discovered.host != currentCfg.host ||
            discovered.wsPort != currentCfg.wsPort ||
            discovered.httpPort != currentCfg.httpPort
        ) {
            prefs.updateEndpoints(discovered.host, discovered.wsPort, discovered.httpPort)
        }
        return connectAndWait(prefs.load()) == ConnectAttempt.CONNECTED
    }

    private suspend fun connectAndWait(cfg: PairedMacConfig): ConnectAttempt {
        val ready = CompletableDeferred<ConnectAttempt>()
        connectInternal(cfg) { outcome ->
            if (!ready.isCompleted) ready.complete(outcome)
        }
        return withTimeoutOrNull(5_200L) { ready.await() } ?: run {
            val stale = activeWebSocket
            activeWebSocket = null
            stale?.cancel()
            if (_connectionState.value is ConnectionState.Connecting) {
                _connectionState.value = ConnectionState.Disconnected
            }
            ConnectAttempt.UNREACHABLE
        }
    }

    private fun scheduleReconnectLoop() {
        if (reconnectJob?.isActive == true) return
        reconnectJob = scope.launch {
            var backoffMs = 1_500L
            while (isActive) {
                val cfg = prefs.load()
                if (!cfg.isPaired) break
                if (_connectionState.value is ConnectionState.Connected && activeWebSocket != null) break
                delay(backoffMs)
                val ok = ensureConnected(cfg)
                if (ok) break
                backoffMs = (backoffMs * 2).coerceAtMost(12_000L)
            }
        }
    }

    private fun buildPinnedClient(fingerprint: String): OkHttpClient =
        PinnedTlsClient.build(
            expectedFingerprintHex = fingerprint,
            socketFactory = LanDiscoveryHelper.wifiSocketFactory(appContext)
        )

    private fun connectInternal(cfg: PairedMacConfig, onHandshake: ((ConnectAttempt) -> Unit)?) {
        val old = activeWebSocket
        activeWebSocket = null
        old?.close(1000, "Replacing connection")

        _connectionState.value = ConnectionState.Connecting
        val client = buildPinnedClient(cfg.fingerprint)
        activeClient = client

        val request = Request.Builder()
            .url("wss://${cfg.host}:${cfg.wsPort}/")
            .build()

        val socketRef = AtomicReference<WebSocket?>(null)
        val ws = client.newWebSocket(request, object : WebSocketListener() {
            private fun isCurrent(webSocket: WebSocket): Boolean =
                socketRef.get() === webSocket && activeWebSocket === webSocket

            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (!isCurrent(webSocket)) {
                    webSocket.close(1000, "Stale")
                    return
                }
                val id = mesh.localIdentity
                webSocket.send(
                    PortalProtocol.encodeHello(
                        deviceName = id.name,
                        token = cfg.deviceToken,
                        deviceId = id.deviceId,
                        ed25519Pub = id.ed25519PublicB64,
                        preferredMode = mesh.requestedMode.value,
                        clipboardEnabled = mesh.clipboardShareEnabled.value,
                        appVersion = BuildConfig.VERSION_NAME,
                        versionCode = BuildConfig.VERSION_CODE
                    )
                )
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (!isCurrent(webSocket)) return
                when (val msg = PortalProtocol.decode(text)) {
                    is IncomingPortalMessage.HelloAck -> {
                        msg.apk?.let { noteApkInfo(it) }
                        if (msg.accepted) {
                            if (msg.httpPort > 0 && msg.httpPort != cfg.httpPort) {
                                prefs.updateEndpoints(cfg.host, cfg.wsPort, msg.httpPort)
                            }
                            _connectionState.value = ConnectionState.Connected(cfg.host, cfg.wsPort)
                            mesh.syncPrimaryMacPeerRecord(status = PortalPeerStatus.ONLINE)
                            mesh.flushPrimaryOnline(cfg.deviceId)
                            onHandshake?.invoke(ConnectAttempt.CONNECTED)
                        } else {
                            _connectionState.value = ConnectionState.Error(msg.reason ?: "Revoked or unauthorized")
                            onHandshake?.invoke(ConnectAttempt.AUTH_REJECTED)
                            activeWebSocket = null
                            webSocket.close(1000, "Unauthorized")
                        }
                    }
                    is IncomingPortalMessage.TransferProgress -> handleTransferProgress(msg)
                    is IncomingPortalMessage.TransferDone -> handleTransferDone(msg)
                    is IncomingPortalMessage.ApkUpdate -> noteApkInfo(msg.info)
                    is IncomingPortalMessage.ProtocolError -> handleServerError(msg)
                    else -> if (msg != null) mesh.handleIncomingControlMessage(msg, cfg.deviceId)
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (!isCurrent(webSocket)) return
                activeWebSocket = null
                onLinkLost("transport_failure")
                mesh.syncPrimaryMacPeerRecord(status = PortalPeerStatus.OFFLINE)
                _connectionState.value = ConnectionState.Disconnected
                onHandshake?.invoke(ConnectAttempt.UNREACHABLE)
                scheduleReconnectLoop()
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (!isCurrent(webSocket)) return
                activeWebSocket = null
                onLinkLost("transport_closed")
                mesh.syncPrimaryMacPeerRecord(status = PortalPeerStatus.OFFLINE)
                _connectionState.value = ConnectionState.Disconnected
                onHandshake?.invoke(ConnectAttempt.UNREACHABLE)
                scheduleReconnectLoop()
            }
        })
        socketRef.set(ws)
        activeWebSocket = ws
    }

    // MARK: - In-app APK updates

    fun startApkUpdatePolling() {
        if (apkPollJob?.isActive == true) return
        apkPollJob = scope.launch {
            while (isActive) {
                checkForApkUpdate()
                delay(APK_POLL_INTERVAL_MS)
            }
        }
    }

    /** Called from hello_ack and apk_update WebSocket frames for instant notification. */
    fun noteApkInfo(info: ApkUpdateInfo) {
        if (info.sha256.isBlank()) return
        val installedSha = prefs.installedApkSha()
        // versionCode is authoritative so a QR/manual install is not offered as an
        // update forever. SHA is only used for same-version rebuilds from the updater.
        val isNew = info.versionCode > BuildConfig.VERSION_CODE ||
            (info.versionCode == BuildConfig.VERSION_CODE &&
                installedSha.isNotBlank() &&
                info.sha256 != installedSha)
        val current = _apkUpdate.value
        if (!isNew) {
            if (current.info?.sha256 != info.sha256 && !current.downloading) {
                File(appContext.cacheDir, APK_UPDATE_FILE).delete()
                _apkUpdate.value = ApkUpdateState()
            }
            return
        }
        if (current.info?.sha256 == info.sha256) {
            _apkUpdate.value = current.copy(available = true)
        } else {
            if (!current.downloading) File(appContext.cacheDir, APK_UPDATE_FILE).delete()
            _apkUpdate.value = ApkUpdateState(available = true, info = info)
        }
    }

    /** HTTPS fallback (also fires on app start / resume) if a WebSocket push was missed. */
    fun checkForApkUpdate() {
        scope.launch {
            val cfg = prefs.load()
            if (!cfg.isPaired || cfg.httpPort <= 0) return@launch
            val request = Request.Builder()
                .url("https://${cfg.host}:${cfg.httpPort}/sendwave/version")
                .build()
            val info = withContext(Dispatchers.IO) {
                runCatching {
                    apkHttpClient(cfg).newCall(request).execute().use { response ->
                        if (!response.isSuccessful) return@use null
                        val obj = JSONObject(response.body?.string().orEmpty())
                        ApkUpdateInfo(
                            versionCode = obj.optInt("versionCode", 0),
                            versionName = obj.optString("versionName", "unknown"),
                            sizeBytes = obj.optLong("sizeBytes", 0L),
                            sha256 = obj.optString("sha256", ""),
                            appVersion = obj.optString("appVersion", "").ifBlank { null },
                            downloadUrl = obj.optString("downloadUrl", "").ifBlank { null }
                        )
                    }
                }.getOrNull()
            }
            if (info != null) noteApkInfo(info)
        }
    }

    fun downloadApkUpdate() {
        scope.launch {
            val cfg = prefs.load()
            val info = _apkUpdate.value.info
            if (!cfg.isPaired || info == null || _apkUpdate.value.downloading) return@launch
            _apkUpdate.value = _apkUpdate.value.copy(
                downloading = true,
                installing = false,
                progress = 0,
                error = null,
                readyToInstall = false,
                needInstallPermission = false
            )

            val result = withContext(Dispatchers.IO) {
                runCatching {
                    val url = info.downloadUrl?.takeIf {
                        it.startsWith("http://", ignoreCase = true) || it.startsWith("https://", ignoreCase = true)
                    } ?: "https://${cfg.host}:${cfg.httpPort}/sendwave.apk"
                    val request = Request.Builder()
                        .url(url)
                        .build()
                    apkHttpClient(cfg).newCall(request).execute().use { response ->
                        if (!response.isSuccessful) {
                            throw IllegalStateException("Update download failed (${response.code})")
                        }
                        val body = response.body ?: throw IllegalStateException("Empty APK response")
                        val total = body.contentLength()
                        val file = File(appContext.cacheDir, APK_UPDATE_FILE)
                        FileOutputStream(file).use { output ->
                            body.byteStream().use { input ->
                                val buffer = ByteArray(64 * 1024)
                                var count = 0L
                                while (true) {
                                    val read = input.read(buffer)
                                    if (read <= 0) break
                                    output.write(buffer, 0, read)
                                    count += read
                                    if (total > 0) {
                                        val pct = ((count * 100) / total).toInt().coerceIn(0, 100)
                                        _apkUpdate.value = _apkUpdate.value.copy(progress = pct)
                                    }
                                }
                            }
                        }
                        val sha = sha256File(file)
                        if (info.sha256.isNotBlank() && sha != info.sha256) {
                            file.delete()
                            throw IllegalStateException("APK checksum mismatch — download discarded")
                        }
                        file
                    }
                }
            }

            result.fold(
                onSuccess = { downloadedFile ->
                    val allowed = canInstallApks()
                    if (!allowed) {
                        _apkUpdate.value = _apkUpdate.value.copy(
                            downloading = false,
                            installing = false,
                            progress = 100,
                            readyToInstall = true,
                            needInstallPermission = true,
                            error = null
                        )
                    } else {
                        _apkUpdate.value = _apkUpdate.value.copy(
                            downloading = false,
                            installing = true,
                            progress = 100,
                            readyToInstall = true,
                            needInstallPermission = false,
                            error = null
                        )
                        commitDownloadedApk(downloadedFile)
                    }
                },
                onFailure = {
                    _apkUpdate.value = _apkUpdate.value.copy(
                        downloading = false,
                        installing = false,
                        error = it.message ?: "Update download failed"
                    )
                }
            )
        }
    }

    /** Opens the Mac-hosted download page in the browser for manual install/QR parity. */
    fun openApkDownloadLink() {
        val cfg = prefs.load()
        val explicitUrl = _apkUpdate.value.info?.downloadUrl?.takeIf { it.isNotBlank() }
        val url = explicitUrl ?: cfg.host.takeIf { it.isNotBlank() }?.let { "http://$it:51723/" } ?: return
        if (!url.startsWith("http://", ignoreCase = true) && !url.startsWith("https://", ignoreCase = true)) return
        runCatching {
            appContext.startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        }
    }

    fun canInstallApks(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O || appContext.packageManager.canRequestPackageInstalls()

    fun refreshInstallPermission() {
        val current = _apkUpdate.value
        if (!current.available && !current.readyToInstall) return
        val allowed = canInstallApks()
        _apkUpdate.value = current.copy(needInstallPermission = !allowed)
        val file = File(appContext.cacheDir, APK_UPDATE_FILE)
        if (allowed && current.readyToInstall && !current.installing && file.isFile) {
            installDownloadedApk()
        }
    }

    fun installDownloadedApk() {
        val file = File(appContext.cacheDir, APK_UPDATE_FILE)
        if (!file.isFile) {
            downloadApkUpdate()
            return
        }
        if (!canInstallApks()) {
            _apkUpdate.value = _apkUpdate.value.copy(
                installing = false,
                readyToInstall = true,
                needInstallPermission = true
            )
            return
        }
        _apkUpdate.value = _apkUpdate.value.copy(
            installing = true,
            readyToInstall = true,
            needInstallPermission = false,
            error = null
        )
        scope.launch {
            commitDownloadedApk(file)
        }
    }

    private suspend fun commitDownloadedApk(file: File) {
        val sessionRes = withContext(Dispatchers.IO) {
            ApkUpdateInstaller.commitSession(appContext, file)
        }
        sessionRes.onFailure { err ->
            PortalLog.e("PackageInstaller commit failed, trying ACTION_VIEW fallback: ${err.message}")
            val fallbackIntent = buildInstallIntent(forActivityResult = false)
            if (fallbackIntent != null) {
                deliverInstallConfirmation(appContext, fallbackIntent)
            } else {
                reportUpdateError(err.message ?: "Unable to start update installer", keepDownloadedApk = true)
            }
        }
    }

    fun deliverInstallConfirmation(context: Context, confirmIntent: Intent) {
        _apkUpdate.value = _apkUpdate.value.copy(
            downloading = false,
            installing = false,
            readyToInstall = true,
            needInstallPermission = false,
            error = null
        )
        val activity = PortalActivityTracker.current()
        if (activity != null && !activity.isFinishing && !activity.isDestroyed) {
            activity.runOnUiThread {
                runCatching {
                    activity.startActivity(confirmIntent)
                }.onFailure { err ->
                    PortalLog.e("Activity install launch failed: ${err.message}")
                    reportUpdateError(err.message ?: "Tap Install to open package installer", keepDownloadedApk = true)
                }
            }
        } else {
            val newTaskIntent = Intent(confirmIntent).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            runCatching {
                context.startActivity(newTaskIntent)
            }.onFailure { err ->
                PortalLog.w("Background install launch deferred until foreground: ${err.message}")
            }
        }
    }

    fun onInstallCancelled() {
        _apkUpdate.value = _apkUpdate.value.copy(
            downloading = false,
            installing = false,
            readyToInstall = File(appContext.cacheDir, APK_UPDATE_FILE).isFile,
            error = null
        )
    }

    fun reportUpdateError(message: String, keepDownloadedApk: Boolean = false) {
        _apkUpdate.value = _apkUpdate.value.copy(
            downloading = false,
            installing = false,
            readyToInstall = keepDownloadedApk && File(appContext.cacheDir, APK_UPDATE_FILE).isFile,
            error = message
        )
    }

    @Suppress("DEPRECATION")
    fun buildInstallIntent(forActivityResult: Boolean = true): Intent? {
        val file = File(appContext.cacheDir, APK_UPDATE_FILE)
        if (!file.isFile || !canInstallApks()) return null
        val uri = runCatching {
            FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", file)
        }.onFailure { err ->
            PortalLog.e("FileProvider URI failed for update APK: ${err.message}")
            reportUpdateError(err.message ?: "Unable to read update file")
        }.getOrNull() ?: return null

        val viewIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (!forActivityResult) {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        }
        if (viewIntent.resolveActivity(appContext.packageManager) != null) {
            return viewIntent
        }

        val installPkg = Intent(Intent.ACTION_INSTALL_PACKAGE).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            putExtra(Intent.EXTRA_RETURN_RESULT, true)
        }
        if (installPkg.resolveActivity(appContext.packageManager) != null) {
            return installPkg
        }
        return viewIntent
    }

    fun installPermissionIntent(): Intent {
        val uri = Uri.parse("package:${appContext.packageName}")
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, uri)
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, uri)
        }
    }

    /** Called only after the system installer reports success. */
    fun markUpdateInstalled() {
        _apkUpdate.value.info?.sha256?.takeIf { it.isNotBlank() }?.let { prefs.setInstalledApkSha(it) }
        File(appContext.cacheDir, APK_UPDATE_FILE).delete()
        _apkUpdate.value = ApkUpdateState()
    }

    private fun apkHttpClient(cfg: PairedMacConfig): OkHttpClient {
        val cached = apkClient
        if (cached != null && apkClientFingerprint == cfg.fingerprint) return cached
        val client = buildPinnedClient(cfg.fingerprint)
        apkClient = client
        apkClientFingerprint = cfg.fingerprint
        return client
    }

    private fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read <= 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun handleTransferProgress(msg: IncomingPortalMessage.TransferProgress) {
        _transferState.value = _transferState.value.copy(percent = msg.percent.coerceIn(0, 100))
    }

    private fun handleTransferDone(msg: IncomingPortalMessage.TransferDone) {
        pendingTransfers.remove(msg.id)?.complete(Result.success(msg.path))
    }

    private fun handleServerError(msg: IncomingPortalMessage.ProtocolError) {
        val transferId = msg.id
        if (transferId != null) {
            pendingTransfers.remove(transferId)?.complete(Result.failure(IllegalStateException(msg.message)))
        }
        _transferState.value = _transferState.value.copy(active = false, error = msg.message)
    }

    private fun registerWifiNetworkCallback() {
        val cm = connectivityManager ?: return
        if (wifiNetworkCallback != null) return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                onNetworkEnvironmentChanged("wifi_available")
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                onNetworkEnvironmentChanged("wifi_link_changed")
            }

            override fun onLost(network: Network) {
                onNetworkEnvironmentChanged("wifi_lost")
            }
        }
        wifiNetworkCallback = callback
        runCatching {
            val req = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .build()
            cm.registerNetworkCallback(req, callback)
        }.onFailure {
            wifiNetworkCallback = null
        }
    }

    private fun onNetworkEnvironmentChanged(reason: String) {
        scope.launch {
            val localIfaces = LanDiscoveryHelper.localLanInterfaces(appContext)
            val wifiNet = LanDiscoveryHelper.activeWifiNetwork(appContext)
            val signature = "${wifiNet?.toString().orEmpty()}|${localIfaces.joinToString(",") { "${it.name}:${it.ip}/${it.prefixLength}" }}"
            if (signature == lastKnownWifiSignature) return@launch
            lastKnownWifiSignature = signature

            PortalLog.i("network changed ($reason) -> $signature")
            activeClient = null
            apkClient = null
            apkClientFingerprint = ""
            restartNsdDiscovery()

            val cfg = prefs.load()
            if (!cfg.isPaired) return@launch

            val currentState = _connectionState.value
            if (currentState is ConnectionState.Connected &&
                !LanDiscoveryHelper.isIpInLocalSubnets(currentState.host, localIfaces)
            ) {
                val stale = activeWebSocket
                activeWebSocket = null
                stale?.cancel()
                _connectionState.value = ConnectionState.Disconnected
            }

            reconnectJob?.cancel()
            val ok = ensureConnected(cfg)
            if (!ok) {
                scheduleReconnectLoop()
            }
        }
    }

    private fun restartNsdDiscovery() {
        val manager = nsdManager ?: return
        discoveryListener?.let { old ->
            runCatching { manager.stopServiceDiscovery(old) }
        }
        discoveryListener = null
        startNsdDiscovery()
    }

    private fun startNsdDiscovery() {
        val manager = nsdManager ?: return
        if (discoveryListener != null) return

        if (multicastLock?.isHeld != true) {
            multicastLock = LanDiscoveryHelper.acquireMulticastLock(appContext)
        }

        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                discoveryListener = null
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                discoveryListener = null
            }
            override fun onServiceLost(serviceInfo: NsdServiceInfo) = Unit

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (!serviceInfo.serviceType.contains("_edgeportal._tcp")) return
                scope.launch {
                    nsdResolveMutex.withLock {
                        resolveNsdServiceSequential(manager, serviceInfo)
                    }
                }
            }
        }
        discoveryListener = listener
        runCatching {
            manager.discoverServices("_edgeportal._tcp.", NsdManager.PROTOCOL_DNS_SD, listener)
        }.onFailure {
            discoveryListener = null
        }
    }

    @Suppress("DEPRECATION")
    private suspend fun resolveNsdServiceSequential(manager: NsdManager, serviceInfo: NsdServiceInfo) {
        val resolvedDeferred = CompletableDeferred<NsdServiceInfo?>()
        runCatching {
            manager.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                    resolvedDeferred.complete(null)
                }

                override fun onServiceResolved(resolved: NsdServiceInfo) {
                    resolvedDeferred.complete(resolved)
                }
            })
        }.onFailure {
            resolvedDeferred.complete(null)
        }
        val resolved = withTimeoutOrNull(2_500L) { resolvedDeferred.await() } ?: return
        handleResolvedMacService(resolved)
    }

    private fun handleResolvedMacService(resolved: NsdServiceInfo) {
        val cfg = prefs.load()
        if (!cfg.isPaired) return
        val fpAttr = resolved.attributes["fp"]?.toString(Charsets.UTF_8)?.lowercase()
        if (fpAttr != null && fpAttr != cfg.fingerprint) return

        val localIfaces = LanDiscoveryHelper.localLanInterfaces(appContext)
        val txtIps = resolved.attributes["ips"]?.toString(Charsets.UTF_8)
            ?.split(',')
            ?.map { it.trim() }
            ?.filter { it.isNotBlank() }
            .orEmpty()
        val direct4 = (resolved.host as? Inet4Address)?.hostAddress
        val allCandidates = buildList {
            if (direct4 != null) add(direct4)
            addAll(txtIps)
        }
        val host = LanDiscoveryHelper.pickPreferredIp(allCandidates, localIfaces)
            ?: (resolved.host as? Inet6Address)
                ?.takeIf { !it.isLinkLocalAddress }
                ?.hostAddress
                ?.let { "[$it]" }
            ?: return

        val wsPort = resolved.port.takeIf { it > 0 } ?: cfg.wsPort
        val httpPort = resolved.attributes["httpPort"]?.toString(Charsets.UTF_8)?.toIntOrNull()
            ?: cfg.httpPort

        if (host != cfg.host || wsPort != cfg.wsPort || httpPort != cfg.httpPort ||
            _connectionState.value !is ConnectionState.Connected
        ) {
            prefs.updateEndpoints(host, wsPort, httpPort)
            scope.launch {
                reconnectJob?.cancel()
                val ok = ensureConnected(prefs.load())
                if (!ok) scheduleReconnectLoop()
            }
        }
    }

    private data class FileMeta(val name: String, val size: Long, val mime: String)

    private fun queryFileMeta(resolver: ContentResolver, uri: Uri): FileMeta {
        var name = "shared_file"
        var size = -1L
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (nameIdx >= 0 && !cursor.isNull(nameIdx)) {
                    name = cursor.getString(nameIdx)
                }
                if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                    size = cursor.getLong(sizeIdx)
                }
            }
        }
        if (size < 0L) {
            size = resolver.openInputStream(uri)?.use { stream ->
                val buf = ByteArray(16384)
                var total = 0L
                while (true) {
                    val n = stream.read(buf)
                    if (n <= 0) break
                    total += n
                }
                total
            } ?: 0L
        }
        val mime = resolver.getType(uri) ?: "application/octet-stream"
        return FileMeta(name = name, size = size, mime = mime)
    }

    companion object {
        private const val APK_UPDATE_FILE = "edgeportal-update.apk"
        private const val APK_POLL_INTERVAL_MS = 30_000L

        @Volatile
        private var instance: PortalConnectionManager? = null

        fun get(context: Context): PortalConnectionManager =
            instance ?: synchronized(this) {
                instance ?: PortalConnectionManager(context.applicationContext).also { instance = it }
            }
    }
}
