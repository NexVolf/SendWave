package local.edgebar.portal

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.provider.OpenableColumns
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okio.BufferedSink
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

data class AndroidTargetProgress(
    val targetId: String,
    val targetName: String,
    val platform: PortalPlatform,
    val percent: Int = 0,
    val bytesPerSec: Long = 0L,
    val state: String = "offered", // queued_offline | offered | streaming | done | failed
    val error: String? = null,
    val retryable: Boolean = true
)

data class AndroidOutgoingBatch(
    val id: String,
    val uris: List<Uri>,
    val fileSummary: String,
    val totalBytes: Long,
    val createdAtMs: Long,
    val targets: List<AndroidTargetProgress>
) {
    val overallPercent: Int
        get() = if (targets.isEmpty()) 0 else targets.sumOf { it.percent } / targets.size
}

data class PendingTrustIntroUi(
    val intro: IncomingPortalMessage.TrustIntro,
    val sasDigits: String
)

data class PendingIncomingOfferUi(
    val offer: IncomingPortalMessage.ShareOffer,
    val senderName: String
)

data class IncomingPortalVisualState(
    val active: Boolean = false,
    val edge: PortalEdge = PortalEdge.RIGHT,
    val y: Float = 0.5f,
    val progress: Float = 0f,
    val mode: PortalAnimMode = PortalAnimMode.AURORA_ISLAND,
    val senderName: String = "",
    val fileCount: Int = 1
)

data class OfflineQueuedJob(
    val id: String,
    val targetId: String,
    val uriStrings: List<String>,
    val edge: PortalEdge,
    val clipboardText: String?
)

/**
 * Coordinates Android's v2 multi-device mesh, multi-target single-read fan-out, SAS & Trust
 * Groups, offline queue, replicated LWW history, animation mode state, and bidirectional receive engine.
 */
class PortalMeshCoordinator(
    private val context: Context,
    private val sendPrimaryWs: (String) -> Boolean,
    private val primaryMacConfigProvider: () -> PairedMacConfig
) {
    private val appContext = context.applicationContext
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val prefs = appContext.getSharedPreferences("sendwave_mesh_v2", Context.MODE_PRIVATE)
    private val logicalClock = AtomicLong(prefs.getLong("logicalClock", 1L))

    var localIdentity: LocalMeshIdentity = PortalIdentityCrypto.loadOrCreateIdentity(
        appContext,
        "${Build.MANUFACTURER} ${Build.MODEL}".trim()
    )
        private set

    private val ledger = PortalHistoryLedger().apply {
        importJsonArray(prefs.getString("history_json", "").orEmpty())
    }

    private val _trustedPeers = MutableStateFlow<List<TrustedPeerRecord>>(loadPersistedPeers())
    val trustedPeers: StateFlow<List<TrustedPeerRecord>> = _trustedPeers.asStateFlow()

    private val _selectedTargetIds = MutableStateFlow<Set<String>>(loadSelectedTargets())
    val selectedTargetIds: StateFlow<Set<String>> = _selectedTargetIds.asStateFlow()

    private val _activeBatches = MutableStateFlow<List<AndroidOutgoingBatch>>(emptyList())
    val activeBatches: StateFlow<List<AndroidOutgoingBatch>> = _activeBatches.asStateFlow()

    private val _historyEvents = MutableStateFlow<List<PortalHistoryEvent>>(ledger.events)
    val historyEvents: StateFlow<List<PortalHistoryEvent>> = _historyEvents.asStateFlow()

    private val _pendingTrustIntros = MutableStateFlow<List<PendingTrustIntroUi>>(emptyList())
    val pendingTrustIntros: StateFlow<List<PendingTrustIntroUi>> = _pendingTrustIntros.asStateFlow()

    private val _pendingIncomingOffer = MutableStateFlow<PendingIncomingOfferUi?>(null)
    val pendingIncomingOffer: StateFlow<PendingIncomingOfferUi?> = _pendingIncomingOffer.asStateFlow()

    private val _offlineQueue = MutableStateFlow<List<OfflineQueuedJob>>(emptyList())
    val offlineQueue: StateFlow<List<OfflineQueuedJob>> = _offlineQueue.asStateFlow()

    private val _requestedMode = MutableStateFlow(
        PortalAnimMode.fromWire(prefs.getString("anim_mode", PortalAnimMode.AURORA_ISLAND.wireValue))
    )
    val requestedMode: StateFlow<PortalAnimMode> = _requestedMode.asStateFlow()

    private val _effectiveMode = MutableStateFlow(_requestedMode.value)
    val effectiveMode: StateFlow<PortalAnimMode> = _effectiveMode.asStateFlow()

    private val _simulateOverBudget = MutableStateFlow(false)
    val simulateOverBudget: StateFlow<Boolean> = _simulateOverBudget.asStateFlow()

    private val _queueOfflineEnabled = MutableStateFlow(prefs.getBoolean("queue_offline", true))
    val queueOfflineEnabled: StateFlow<Boolean> = _queueOfflineEnabled.asStateFlow()

    private val _clipboardShareEnabled = MutableStateFlow(prefs.getBoolean("clipboard_enabled", false))
    val clipboardShareEnabled: StateFlow<Boolean> = _clipboardShareEnabled.asStateFlow()

    private val _maxFileMb = MutableStateFlow(prefs.getInt("max_file_mb", 512))
    val maxFileMb: StateFlow<Int> = _maxFileMb.asStateFlow()

    private val _lastSasDigits = MutableStateFlow<String?>(null)
    val lastSasDigits: StateFlow<String?> = _lastSasDigits.asStateFlow()

    private val _incomingVisual = MutableStateFlow(IncomingPortalVisualState())
    val incomingVisual: StateFlow<IncomingPortalVisualState> = _incomingVisual.asStateFlow()

    val frameBudgetMonitor = PortalFrameBudgetMonitor()
    private val pendingOfferWaiters = ConcurrentHashMap<String, CompletableDeferred<Boolean>>()
    private val outgoingAcceptWaiters = ConcurrentHashMap<String, CompletableDeferred<IncomingPortalMessage.OfferAccept>>()
    private val tlsClients = ConcurrentHashMap<String, OkHttpClient>()

    @Volatile
    var isPaused: Boolean = false
        private set

    fun setPaused(paused: Boolean) {
        isPaused = paused
    }

    fun cancelActiveTransfers() {
        _activeBatches.value = _activeBatches.value.map { batch ->
            batch.copy(targets = batch.targets.map {
                if (it.state == "streaming" || it.state == "offered") it.copy(state = "failed", error = "Cancelled") else it
            })
        }
    }

    fun flushPrimaryOnline(deviceId: String) {
        if (deviceId.isNotBlank()) flushOfflineQueueFor(deviceId)
    }

    val peerServer = AndroidPeerServer(
        context = appContext,
        identity = localIdentity,
        trustedPeersProvider = { _trustedPeers.value },
        onPeerStatus = { id, status -> updatePeerStatus(id, status) },
        onIncomingOfferPrompt = { offer -> handleIncomingOffer(offer) },
        onIncomingPortalVisual = { edge, y, prog, mode, sender, count, active ->
            _incomingVisual.value = IncomingPortalVisualState(
                active = active,
                edge = edge,
                y = y.toFloat().coerceIn(0.05f, 0.95f),
                progress = prog.toFloat().coerceIn(0f, 1f),
                mode = mode,
                senderName = sender,
                fileCount = maxOf(1, count)
            )
            DragPortalOverlayManager.activeInstance?.showRemoteReceivePortal(
                active = active,
                edge = edge,
                normalizedY = y.toFloat(),
                progress = prog.toFloat(),
                mode = mode,
                senderName = sender,
                fileCount = count
            )
        },
        onReceiveComplete = { tid, senderName, fileName, savedDest, sha, totalBytes ->
            recordHistoryEvent(
                transferId = tid,
                senderId = senderName,
                senderName = senderName,
                targetIds = listOf(localIdentity.deviceId),
                summary = fileName,
                totalBytes = totalBytes,
                fileCount = 1,
                status = "done",
                direction = "incoming"
            )
            PortalLog.i("Received file $fileName sha=$sha -> $savedDest")
        },
        onIncomingControlMessage = { msg, fromId -> handleIncomingControlMessage(msg, fromId) }
    )

    init {
        refreshEffectiveMode()
        peerServer.start()
        syncPrimaryMacPeerRecord()
    }

    fun shutdown() {
        peerServer.stop()
    }

    fun updateDeviceName(name: String) {
        val clean = name.trim().ifBlank { "Android Phone" }
        PortalIdentityCrypto.saveIdentityName(appContext, clean)
        localIdentity = localIdentity.copy(name = clean)
    }

    fun setRequestedMode(mode: PortalAnimMode) {
        _requestedMode.value = mode
        prefs.edit().putString("anim_mode", mode.wireValue).apply()
        frameBudgetMonitor.reset()
        refreshEffectiveMode()
        sendPrimaryWs(PortalProtocol.encodeSettingsSync(localIdentity.deviceId, nextClock(), mode, _clipboardShareEnabled.value))
    }

    fun setSimulateOverBudget(over: Boolean) {
        _simulateOverBudget.value = over
        refreshEffectiveMode()
    }

    fun recordRenderFrameDuration(frameMs: Double, nowMs: Long) {
        if (_requestedMode.value == PortalAnimMode.LIQUID_GLASS_MERGE) {
            val tripped = frameBudgetMonitor.recordFrame(frameMs, nowMs)
            if (tripped) refreshEffectiveMode()
        }
    }

    fun refreshEffectiveMode() {
        val cap = PortalCapabilityInspector.inspect(appContext)
        _effectiveMode.value = cap.resolveEffectiveMode(
            requested = _requestedMode.value,
            budgetDowngraded = frameBudgetMonitor.autoDowngradedToBloom,
            simulatedOverBudget = _simulateOverBudget.value
        )
    }

    fun setQueueOfflineEnabled(enabled: Boolean) {
        _queueOfflineEnabled.value = enabled
        prefs.edit().putBoolean("queue_offline", enabled).apply()
    }

    fun setClipboardShareEnabled(enabled: Boolean) {
        _clipboardShareEnabled.value = enabled
        prefs.edit().putBoolean("clipboard_enabled", enabled).apply()
    }

    fun setMaxFileMb(mb: Int) {
        val clamped = mb.coerceIn(10, 4096)
        _maxFileMb.value = clamped
        prefs.edit().putInt("max_file_mb", clamped).apply()
    }

    fun currentBatteryPercent(): Int? {
        return runCatching {
            val bm = appContext.getSystemService(Context.BATTERY_SERVICE) as? BatteryManager ?: return null
            val pct = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
            if (pct in 0..100) pct else null
        }.getOrNull()
    }

    fun toggleTargetSelection(deviceId: String) {
        val next = _selectedTargetIds.value.toMutableSet()
        if (!next.add(deviceId)) next.remove(deviceId)
        persistSelectedTargets(next)
    }

    fun selectAllOnline() {
        val online = _trustedPeers.value.filter { it.status != PortalPeerStatus.OFFLINE }.map { it.deviceId }.toSet()
        persistSelectedTargets(online)
    }

    fun selectAllPeers() {
        persistSelectedTargets(_trustedPeers.value.map { it.deviceId }.toSet())
    }

    fun clearTargetSelection() {
        persistSelectedTargets(emptySet())
    }

    fun renamePeer(deviceId: String, newName: String) {
        val clean = newName.trim()
        if (clean.isEmpty()) return
        mutatePeers { list ->
            list.map { if (it.deviceId == deviceId) it.copy(name = clean) else it }
        }
    }

    fun setPeerAutoAccept(deviceId: String, enabled: Boolean) {
        mutatePeers { list ->
            list.map { if (it.deviceId == deviceId) it.copy(autoAccept = enabled) else it }
        }
    }

    fun setPeerArrangement(deviceId: String, edge: PortalEdge, slotOrder: Int) {
        mutatePeers { list ->
            list.map {
                if (it.deviceId == deviceId) it.copy(arrangement = PortalPeerArrangement(edge, slotOrder.coerceAtLeast(0))) else it
            }
        }
    }

    fun revokePeer(deviceId: String) {
        mutatePeers { list -> list.filterNot { it.deviceId == deviceId } }
        val sel = _selectedTargetIds.value.toMutableSet()
        if (sel.remove(deviceId)) persistSelectedTargets(sel)
    }

    fun syncPrimaryMacPeerRecord(macName: String = "Paired Mac", status: PortalPeerStatus = PortalPeerStatus.OFFLINE) {
        val cfg = primaryMacConfigProvider()
        if (!cfg.isPaired || cfg.deviceId.isBlank()) return
        upsertPeer(
            TrustedPeerRecord(
                deviceId = cfg.deviceId,
                name = _trustedPeers.value.firstOrNull { it.deviceId == cfg.deviceId }?.name ?: macName,
                platform = PortalPlatform.MAC,
                host = cfg.host,
                wsPort = cfg.wsPort,
                httpPort = cfg.httpPort,
                fingerprint = cfg.fingerprint,
                token = cfg.deviceToken,
                status = status,
                arrangement = _trustedPeers.value.firstOrNull { it.deviceId == cfg.deviceId }?.arrangement
                    ?: PortalPeerArrangement(cfg.edge, 0),
                autoAccept = _trustedPeers.value.firstOrNull { it.deviceId == cfg.deviceId }?.autoAccept ?: true
            )
        )
        if (_selectedTargetIds.value.isEmpty()) {
            persistSelectedTargets(setOf(cfg.deviceId))
        }
    }

    fun handleIncomingControlMessage(msg: IncomingPortalMessage, fromDeviceId: String?) {
        when (msg) {
            is IncomingPortalMessage.PeersSnapshot -> {
                for (summary in msg.peers) {
                    val existing = _trustedPeers.value.firstOrNull { it.deviceId == summary.deviceId } ?: continue
                    val nsd = peerServer.discoveredLanPeers[summary.deviceId]
                    upsertPeer(
                        existing.copy(
                            name = summary.name,
                            platform = summary.platform,
                            status = summary.status,
                            batteryPct = summary.batteryPct ?: existing.batteryPct,
                            arrangement = summary.edgePlacement,
                            host = nsd?.host ?: existing.host,
                            httpPort = nsd?.httpPort ?: existing.httpPort,
                            fingerprint = nsd?.fingerprint?.ifBlank { existing.fingerprint } ?: existing.fingerprint
                        )
                    )
                    if (summary.status == PortalPeerStatus.ONLINE) {
                        flushOfflineQueueFor(summary.deviceId)
                    }
                }
            }
            is IncomingPortalMessage.PeerUpdate -> {
                updatePeerStatus(msg.deviceId, msg.status, msg.batteryPct, msg.name)
            }
            is IncomingPortalMessage.PairConfirm -> {
                _lastSasDigits.value = msg.sasDigits
            }
            is IncomingPortalMessage.TrustIntro -> {
                val peerEd = msg.candidateEd25519Pub
                val peerX = msg.candidateX25519Pub
                val sas = runCatching {
                    val shared = PortalIdentityCrypto.computeSharedSecret(localIdentity.x25519PrivateB64, peerX)
                    PortalIdentityCrypto.derive6DigitSAS(
                        sharedSecret = shared,
                        idA = localIdentity.deviceId,
                        idB = msg.candidateId,
                        pubA = java.util.Base64.getDecoder().decode(localIdentity.ed25519PublicB64),
                        pubB = java.util.Base64.getDecoder().decode(peerEd),
                        code = "intro-${msg.introducedBy}"
                    )
                }.getOrDefault("000-000")
                val list = _pendingTrustIntros.value.filterNot { it.intro.candidateId == msg.candidateId } +
                    PendingTrustIntroUi(msg, sas)
                _pendingTrustIntros.value = list
            }
            is IncomingPortalMessage.HistoryEventMsg -> {
                if (ledger.merge(msg.event)) {
                    persistAndPublishHistory()
                }
            }
            is IncomingPortalMessage.SettingsSync -> {
                msg.preferredMode?.let {
                    _requestedMode.value = it
                    prefs.edit().putString("anim_mode", it.wireValue).apply()
                    refreshEffectiveMode()
                }
                msg.clipboardEnabled?.let { setClipboardShareEnabled(it) }
            }
            is IncomingPortalMessage.OfferAccept -> {
                val key = "${msg.transferId}|${msg.deviceId}"
                outgoingAcceptWaiters.remove(key)?.complete(msg)
            }
            is IncomingPortalMessage.OfferDecline -> {
                val key = "${msg.transferId}|${msg.deviceId}"
                outgoingAcceptWaiters.remove(key)?.cancel()
            }
            is IncomingPortalMessage.PeerRevoked -> {
                revokePeer(msg.deviceId)
            }
            is IncomingPortalMessage.ShareOffer -> {
                scope.launch {
                    val ok = handleIncomingOffer(msg)
                    val reply = if (ok) {
                        PortalProtocol.encodeOfferAccept(msg.transferId, localIdentity.deviceId, msg.files.map { it.id }, emptyMap())
                    } else {
                        PortalProtocol.encodeOfferDecline(msg.transferId, localIdentity.deviceId, "USER_DECLINED", "Declined")
                    }
                    sendPrimaryWs(reply)
                }
            }
            else -> Unit
        }
    }

    fun resolveTrustIntro(candidateId: String, approve: Boolean) {
        val entry = _pendingTrustIntros.value.firstOrNull { it.intro.candidateId == candidateId } ?: return
        _pendingTrustIntros.value = _pendingTrustIntros.value.filterNot { it.intro.candidateId == candidateId }
        if (!approve) return
        val nsd = peerServer.discoveredLanPeers[candidateId]
        upsertPeer(
            TrustedPeerRecord(
                deviceId = entry.intro.candidateId,
                name = entry.intro.candidateName,
                platform = entry.intro.candidatePlatform,
                host = nsd?.host.orEmpty(),
                wsPort = nsd?.wsPort ?: 0,
                httpPort = nsd?.httpPort ?: 0,
                fingerprint = nsd?.fingerprint ?: entry.intro.candidateTlsFingerprint.orEmpty(),
                token = "",
                ed25519Pub = entry.intro.candidateEd25519Pub,
                x25519Pub = entry.intro.candidateX25519Pub,
                status = if (nsd != null) PortalPeerStatus.ONLINE else PortalPeerStatus.OFFLINE
            )
        )
    }

    private suspend fun handleIncomingOffer(offer: IncomingPortalMessage.ShareOffer): Boolean {
        val maxBytes = _maxFileMb.value.toLong() * 1024L * 1024L
        if (offer.files.any { it.size < 0L || it.size > maxBytes }) return false

        val peer = _trustedPeers.value.firstOrNull { it.deviceId == offer.senderId }
        val senderName = offer.senderName ?: peer?.name ?: "Sender"
        if (peer != null && !peer.autoAccept) {
            val waiter = CompletableDeferred<Boolean>()
            pendingOfferWaiters[offer.transferId] = waiter
            _pendingIncomingOffer.value = PendingIncomingOfferUi(offer, senderName)
            val approved = withTimeoutOrNull(30_000L) { waiter.await() } ?: false
            pendingOfferWaiters.remove(offer.transferId)
            if (_pendingIncomingOffer.value?.offer?.transferId == offer.transferId) {
                _pendingIncomingOffer.value = null
            }
            if (!approved) return false
        }

        if (_clipboardShareEnabled.value && !offer.clipboardText.isNullOrBlank()) {
            withContext(Dispatchers.Main) {
                runCatching {
                    val cm = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("SendWave Note", offer.clipboardText.take(32_768)))
                }
            }
        }
        return true
    }

    fun resolvePendingIncomingOffer(transferId: String, accepted: Boolean) {
        pendingOfferWaiters.remove(transferId)?.complete(accepted)
        if (_pendingIncomingOffer.value?.offer?.transferId == transferId) {
            _pendingIncomingOffer.value = null
        }
    }

    fun sendToTargets(
        uris: List<Uri>,
        targetIdsRaw: List<String> = emptyList(),
        edge: PortalEdge = PortalEdge.LEFT,
        clipboardText: String? = null,
        allowQueueOffline: Boolean = _queueOfflineEnabled.value
    ) {
        val targets = if (targetIdsRaw.isNotEmpty()) targetIdsRaw else _selectedTargetIds.value.toList()
        if (targets.isEmpty()) return
        scope.launch {
            executeFanOut(uris, targets, edge, clipboardText, allowQueueOffline)
        }
    }

    fun retryBatchTarget(batchId: String, targetId: String) {
        val batch = _activeBatches.value.firstOrNull { it.id == batchId } ?: return
        updateBatchTarget(batchId, targetId) { it.copy(state = "offered", error = null) }
        scope.launch {
            executeFanOut(batch.uris, listOf(targetId), PortalEdge.LEFT, null, allowQueueOffline = false, existingBatchId = batchId)
        }
    }

    private suspend fun executeFanOut(
        uris: List<Uri>,
        targetIds: List<String>,
        edge: PortalEdge,
        clipboardText: String?,
        allowQueueOffline: Boolean,
        existingBatchId: String? = null
    ) {
        val primary = primaryMacConfigProvider()
        val filesMeta = uris.mapIndexed { idx, uri ->
            val info = queryUriMeta(uri)
            PortalShareFileMeta("f$idx", info.name, info.size, info.mime)
        }
        val totalBytes = filesMeta.sumOf { it.size }
        val summary = when {
            filesMeta.isEmpty() -> "Clipboard Note"
            filesMeta.size == 1 -> filesMeta.first().name
            else -> "${filesMeta.first().name} +${filesMeta.size - 1} more"
        }

        val batchId = existingBatchId ?: UUID.randomUUID().toString()
        val resolvedTargets = targetIds.mapNotNull { tid ->
            val peer = resolveTargetEndpoint(tid, primary)
            val reachable = peer != null && peer.host.isNotBlank() && peer.httpPort > 0 && peer.status != PortalPeerStatus.OFFLINE
            if (!reachable && !allowQueueOffline) return@mapNotNull null
            if (!reachable && allowQueueOffline) {
                val job = OfflineQueuedJob(UUID.randomUUID().toString(), tid, uris.map { it.toString() }, edge, clipboardText)
                _offlineQueue.value = _offlineQueue.value + job
            }
            AndroidTargetProgress(
                targetId = tid,
                targetName = peer?.name ?: tid,
                platform = peer?.platform ?: PortalPlatform.MAC,
                state = if (reachable) "offered" else "queued_offline"
            )
        }
        if (resolvedTargets.isEmpty()) return

        if (existingBatchId == null) {
            val batch = AndroidOutgoingBatch(batchId, uris, summary, totalBytes, System.currentTimeMillis(), resolvedTargets)
            _activeBatches.value = listOf(batch) + _activeBatches.value.take(14)
        }
        recordHistoryEvent(batchId, localIdentity.deviceId, localIdentity.name, targetIds, summary, totalBytes, maxOf(1, filesMeta.size), "streaming", "outgoing")

        val onlineTargets = resolvedTargets.filter { it.state == "offered" }.map { it.targetId }
        if (onlineTargets.isEmpty()) return

        coroutineScope {
            onlineTargets.map { tid ->
                async {
                    streamFilesToPeer(batchId, tid, uris, filesMeta, clipboardText)
                }
            }.awaitAll()
        }

        val latest = _activeBatches.value.firstOrNull { it.id == batchId }
        val anyFailed = latest?.targets?.any { it.state == "failed" } == true
        recordHistoryEvent(
            batchId,
            localIdentity.deviceId,
            localIdentity.name,
            targetIds,
            summary,
            totalBytes,
            maxOf(1, filesMeta.size),
            if (anyFailed) "partial_or_failed" else "done",
            "outgoing"
        )
    }

    private suspend fun streamFilesToPeer(
        batchId: String,
        targetId: String,
        uris: List<Uri>,
        filesMeta: List<PortalShareFileMeta>,
        clipboardText: String?
    ) {
        val peer = resolveTargetEndpoint(targetId, primaryMacConfigProvider())
        if (peer == null || peer.host.isBlank() || peer.httpPort <= 0) {
            updateBatchTarget(batchId, targetId) { it.copy(state = "failed", error = "Unreachable endpoint") }
            return
        }
        updateBatchTarget(batchId, targetId) { it.copy(state = "streaming", error = null) }

        val client = tlsClients.getOrPut(peer.fingerprint.ifBlank { peer.host }) {
            PinnedTlsClient.build(peer.fingerprint)
        }

        // Send offer control for resume offsets if v2 peer control endpoint is reachable.
        var resumeOffsets: Map<String, Long> = emptyMap()
        runCatching {
            val offerJson = PortalProtocol.encodeShareOffer(batchId, localIdentity.deviceId, localIdentity.name, listOf(targetId), filesMeta, _effectiveMode.value, clipboardText)
            val ctrlReq = Request.Builder()
                .url("https://${peer.host}:${peer.httpPort}/v2/control")
                .header("X-Portal-Device-Id", localIdentity.deviceId)
                .post(offerJson.toRequestBody("application/json".toMediaType()))
                .build()
            client.newCall(ctrlReq).execute().use { resp ->
                if (resp.isSuccessful) {
                    val decoded = PortalProtocol.decode(resp.body?.string().orEmpty())
                    if (decoded is IncomingPortalMessage.OfferAccept) resumeOffsets = decoded.resumeOffsets
                }
            }
        }

        val resolver = appContext.contentResolver
        for ((idx, uri) in uris.withIndex()) {
            val meta = filesMeta[idx]
            val offset = resumeOffsets[meta.id] ?: 0L
            val shaHex = computeUriSha256(uri)
            val shared = peer.x25519Pub?.let {
                runCatching { PortalIdentityCrypto.computeSharedSecret(localIdentity.x25519PrivateB64, it) }.getOrNull()
            }
            val nonceA = UUID.randomUUID().toString()
            val nonceB = localIdentity.deviceId
            val transferKey = shared?.let { PortalChunkEnvelope.deriveTransferKey(it, batchId, nonceA, nonceB) }

            val res = runCatching {
                val endpoint = if (transferKey != null) "v2/upload" else "upload"
                val tempSealed = File.createTempFile("sw-up", ".bin", appContext.cacheDir)
                try {
                    val input = resolver.openInputStream(uri) ?: error("Cannot read $uri")
                    input.use { stream ->
                        if (offset > 0L) stream.skip(offset)
                        tempSealed.outputStream().use { out ->
                            val buf = ByteArray(PortalChunkEnvelope.CHUNK_SIZE)
                            var curOff = offset
                            while (true) {
                                val n = stream.read(buf)
                                if (n <= 0) break
                                val slice = if (n == buf.size) buf else buf.copyOf(n)
                                if (transferKey != null) {
                                    out.write(PortalChunkEnvelope.sealChunk(slice, transferKey, batchId, meta.id, curOff))
                                } else {
                                    out.write(slice)
                                }
                                curOff += n
                            }
                        }
                    }

                    val body = object : RequestBody() {
                        override fun contentType() = meta.mime.toMediaTypeOrNull()
                        override fun contentLength() = tempSealed.length()
                        override fun writeTo(sink: BufferedSink) {
                            val total = maxOf(1L, tempSealed.length())
                            val buf = ByteArray(64 * 1024)
                            var sent = 0L
                            val t0 = System.currentTimeMillis()
                            FileInputStream(tempSealed).use { fis ->
                                while (true) {
                                    val n = fis.read(buf)
                                    if (n <= 0) break
                                    sink.write(buf, 0, n)
                                    sent += n
                                    val dtMs = maxOf(1L, System.currentTimeMillis() - t0)
                                    val pct = (((idx.toDouble() + sent.toDouble() / total) / uris.size) * 100.0).toInt().coerceIn(0, 99)
                                    updateBatchTarget(batchId, targetId) { it.copy(percent = pct, bytesPerSec = (sent * 1000L) / dtMs) }
                                }
                            }
                        }
                    }

                    val reqBuilder = Request.Builder()
                        .url("https://${peer.host}:${peer.httpPort}/$endpoint")
                        .header("X-Portal-Transfer-Id", batchId)
                        .header("X-Portal-Id", batchId)
                        .header("X-Portal-File-Id", meta.id)
                        .header("X-Portal-Device-Id", localIdentity.deviceId)
                        .header("X-Portal-Token", peer.token)
                        .header("X-Portal-Filename", meta.name)
                        .header("X-Portal-Offset", offset.toString())
                        .header("X-Portal-Sha256", shaHex)
                        .put(body)
                    if (transferKey != null) {
                        reqBuilder
                            .header("X-Portal-Enc", "swc2")
                            .header("X-Portal-Nonce-A", nonceA)
                            .header("X-Portal-Nonce-B", nonceB)
                    }
                    client.newCall(reqBuilder.build()).execute().use { resp ->
                        if (!resp.isSuccessful) error("HTTP ${resp.code}")
                    }
                } finally {
                    tempSealed.delete()
                }
            }
            if (res.isFailure) {
                updateBatchTarget(batchId, targetId) {
                    it.copy(state = "failed", error = res.exceptionOrNull()?.message ?: "Upload failed", retryable = true)
                }
                return
            }
        }

        updateBatchTarget(batchId, targetId) { it.copy(percent = 100, state = "done", error = null) }
    }

    private fun resolveTargetEndpoint(targetId: String, primary: PairedMacConfig): TrustedPeerRecord? {
        val base = _trustedPeers.value.firstOrNull { it.deviceId == targetId }
        val nsd = peerServer.discoveredLanPeers[targetId]
        if (base != null) {
            return if (nsd != null) {
                base.copy(host = nsd.host, wsPort = nsd.wsPort, httpPort = nsd.httpPort, fingerprint = nsd.fingerprint.ifBlank { base.fingerprint }, status = PortalPeerStatus.ONLINE)
            } else if (base.deviceId == primary.deviceId && primary.host.isNotBlank()) {
                base.copy(host = primary.host, wsPort = primary.wsPort, httpPort = primary.httpPort, fingerprint = primary.fingerprint, token = primary.deviceToken)
            } else base
        }
        return null
    }

    private fun flushOfflineQueueFor(peerId: String) {
        val ready = _offlineQueue.value.filter { it.targetId == peerId }
        if (ready.isEmpty()) return
        _offlineQueue.value = _offlineQueue.value.filterNot { it.targetId == peerId }
        for (item in ready) {
            sendToTargets(
                uris = item.uriStrings.map { Uri.parse(it) },
                targetIdsRaw = listOf(peerId),
                edge = item.edge,
                clipboardText = item.clipboardText,
                allowQueueOffline = false
            )
        }
    }

    private fun recordHistoryEvent(
        transferId: String,
        senderId: String,
        senderName: String,
        targetIds: List<String>,
        summary: String,
        totalBytes: Long,
        fileCount: Int,
        status: String,
        direction: String
    ) {
        val ev = PortalHistoryEvent(
            eventId = "ev-$transferId",
            deviceId = localIdentity.deviceId,
            logicalClock = nextClock(),
            wallTimeMs = System.currentTimeMillis(),
            transferId = transferId,
            senderId = senderId,
            senderName = senderName,
            targetIds = targetIds,
            fileSummary = summary,
            totalBytes = totalBytes,
            fileCount = fileCount,
            status = status,
            direction = direction
        )
        if (ledger.merge(ev)) {
            persistAndPublishHistory()
            sendPrimaryWs(PortalProtocol.encodeHistoryEvent(ev))
        }
    }

    private fun updateBatchTarget(batchId: String, targetId: String, fn: (AndroidTargetProgress) -> AndroidTargetProgress) {
        _activeBatches.value = _activeBatches.value.map { batch ->
            if (batch.id != batchId) batch else batch.copy(
                targets = batch.targets.map { if (it.targetId == targetId) fn(it) else it }
            )
        }
    }

    private fun updatePeerStatus(deviceId: String, status: PortalPeerStatus, batteryPct: Int? = null, name: String? = null) {
        mutatePeers { list ->
            list.map { p ->
                if (p.deviceId == deviceId) {
                    p.copy(
                        status = status,
                        batteryPct = batteryPct ?: p.batteryPct,
                        name = name ?: p.name
                    )
                } else p
            }
        }
        if (status == PortalPeerStatus.ONLINE) {
            flushOfflineQueueFor(deviceId)
        }
    }

    private fun upsertPeer(peer: TrustedPeerRecord) {
        mutatePeers { list ->
            val filtered = list.filterNot { it.deviceId == peer.deviceId }
            listOf(peer) + filtered
        }
    }

    private fun mutatePeers(fn: (List<TrustedPeerRecord>) -> List<TrustedPeerRecord>) {
        val next = fn(_trustedPeers.value)
        _trustedPeers.value = next
        savePersistedPeers(next)
    }

    private fun persistSelectedTargets(ids: Set<String>) {
        _selectedTargetIds.value = ids
        prefs.edit().putStringSet("selected_targets", ids).apply()
    }

    private fun loadSelectedTargets(): Set<String> =
        prefs.getStringSet("selected_targets", emptySet())?.toSet() ?: emptySet()

    private fun persistAndPublishHistory() {
        _historyEvents.value = ledger.events
        prefs.edit().putString("history_json", ledger.exportJsonArray()).apply()
    }

    private fun nextClock(): Long {
        val v = logicalClock.incrementAndGet()
        prefs.edit().putLong("logicalClock", v).apply()
        return v
    }

    private data class UriMeta(val name: String, val size: Long, val mime: String)

    private fun queryUriMeta(uri: Uri): UriMeta {
        val resolver = appContext.contentResolver
        var name = "shared_file"
        var size = -1L
        runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val ni = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val si = c.getColumnIndex(OpenableColumns.SIZE)
                    if (ni >= 0 && !c.isNull(ni)) name = c.getString(ni)
                    if (si >= 0 && !c.isNull(si)) size = c.getLong(si)
                }
            }
        }
        if (size < 0L) size = 0L
        return UriMeta(name, size, resolver.getType(uri) ?: "application/octet-stream")
    }

    private fun computeUriSha256(uri: Uri): String {
        return runCatching {
            val md = MessageDigest.getInstance("SHA-256")
            appContext.contentResolver.openInputStream(uri)?.use { stream ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = stream.read(buf)
                    if (n <= 0) break
                    md.update(buf, 0, n)
                }
            }
            md.digest().joinToString("") { "%02x".format(it) }
        }.getOrDefault("")
    }

    private fun savePersistedPeers(list: List<TrustedPeerRecord>) {
        val arr = JSONArray()
        for (p in list) {
            arr.put(JSONObject().apply {
                put("deviceId", p.deviceId)
                put("name", p.name)
                put("platform", p.platform.wireValue)
                put("host", p.host)
                put("wsPort", p.wsPort)
                put("httpPort", p.httpPort)
                put("fingerprint", p.fingerprint)
                put("token", p.token)
                put("ed25519Pub", p.ed25519Pub)
                put("x25519Pub", p.x25519Pub)
                put("edge", p.arrangement.edge.wireValue)
                put("slotOrder", p.arrangement.slotOrder)
                put("autoAccept", p.autoAccept)
            })
        }
        prefs.edit().putString("peers_json", arr.toString()).apply()
    }

    private fun loadPersistedPeers(): List<TrustedPeerRecord> {
        val raw = prefs.getString("peers_json", null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i) ?: continue
                    add(
                        TrustedPeerRecord(
                            deviceId = o.optString("deviceId"),
                            name = o.optString("name", "Peer"),
                            platform = PortalPlatform.fromWire(o.optString("platform", "mac")),
                            host = o.optString("host"),
                            wsPort = o.optInt("wsPort"),
                            httpPort = o.optInt("httpPort"),
                            fingerprint = o.optString("fingerprint"),
                            token = o.optString("token"),
                            ed25519Pub = o.optString("ed25519Pub", "").ifBlank { null },
                            x25519Pub = o.optString("x25519Pub", "").ifBlank { null },
                            arrangement = PortalPeerArrangement(PortalEdge.fromWire(o.optString("edge", "left")), o.optInt("slotOrder", 0)),
                            autoAccept = o.optBoolean("autoAccept", true)
                        )
                    )
                }
            }
        }.getOrDefault(emptyList())
    }

    companion object {
        fun get(context: Context): PortalMeshCoordinator = PortalConnectionManager.get(context).mesh
    }
}
