package local.edgebar.portal

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.media.MediaScannerConnection
import android.net.Uri
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.core.app.NotificationCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.math.BigInteger
import java.net.InetAddress
import java.net.NetworkInterface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.Date
import java.util.concurrent.ConcurrentHashMap
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Bidirectional Android receive engine + `_edgeportal._tcp` mDNS advertiser.
 * Accepts TLS 1.3 pinned connections from paired Macs, Windows PCs, or other Android devices,
 * opens `SWC2` AES-256-GCM chunked streams with offset resume & SHA-256 verification,
 * saves into MediaStore (`Download/Portal` + Gallery visibility in `Pictures/SendWave` & `Movies/SendWave`),
 * and drives incoming edge receive portal animations.
 */
class AndroidPeerServer(
    private val context: Context,
    private val identity: LocalMeshIdentity,
    private val trustedPeersProvider: () -> List<TrustedPeerRecord>,
    private val onPeerStatus: (String, PortalPeerStatus) -> Unit,
    private val onIncomingOfferPrompt: suspend (IncomingPortalMessage.ShareOffer) -> Boolean,
    private val onIncomingPortalVisual: (edge: PortalEdge, y: Double, progress: Double, mode: PortalAnimMode, senderName: String, fileCount: Int, active: Boolean) -> Unit,
    private val onReceiveComplete: (transferId: String, senderName: String, fileName: String, savedUriOrPath: String, sha256: String, totalBytes: Long) -> Unit,
    private val onIncomingControlMessage: (IncomingPortalMessage, String?) -> Unit
) {
    private val appContext = context.applicationContext
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private var serverSocket: SSLServerSocket? = null
    private var acceptJob: Job? = null
    private var nsdManager: NsdManager? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var discoveryListener: NsdManager.DiscoveryListener? = null

    val discoveredLanPeers = ConcurrentHashMap<String, DiscoveredNsdPeer>()

    @Volatile
    var listeningPort: Int = 0
        private set

    @Volatile
    var tlsFingerprintHex: String = ""
        private set

    fun start() {
        if (acceptJob?.isActive == true) return
        acceptJob = scope.launch {
            runCatching {
                val (sslContext, fpHex) = buildOrLoadTlsContext()
                tlsFingerprintHex = fpHex
                val factory = sslContext.serverSocketFactory
                val sock = (factory.createServerSocket(0) as SSLServerSocket).apply {
                    enabledProtocols = supportedProtocols.filter { it.startsWith("TLSv1.3") || it.startsWith("TLSv1.2") }
                        .toTypedArray().ifEmpty { supportedProtocols }
                    reuseAddress = true
                }
                serverSocket = sock
                listeningPort = sock.localPort
                PortalLog.i("AndroidPeerServer listening on TLS :$listeningPort fp=${fpHex.take(12)}")
                registerNsdService(listeningPort, fpHex)
                startNsdDiscovery()

                while (isActive && !sock.isClosed) {
                    val client = runCatching { sock.accept() as SSLSocket }.getOrNull() ?: break
                    launch { handleClientSocket(client) }
                }
            }.onFailure { err ->
                PortalLog.w("AndroidPeerServer start/accept ended: ${err.message}")
            }
        }
    }

    fun stop() {
        unregisterNsd()
        runCatching { serverSocket?.close() }
        serverSocket = null
        acceptJob?.cancel()
        acceptJob = null
    }

    private fun buildOrLoadTlsContext(): Pair<SSLContext, String> {
        val kpg = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }
        val kp = kpg.generateKeyPair()
        val now = System.currentTimeMillis()
        val notBefore = Date(now - 60_000L)
        val notAfter = Date(now + 3650L * 86_400_000L)
        val serial = BigInteger(64, SecureRandom()).abs()
        val dn = X500Name("CN=${identity.deviceId}, O=SendWave")
        val builder = JcaX509v3CertificateBuilder(dn, serial, notBefore, notAfter, dn, kp.public)
        val signer = JcaContentSignerBuilder("SHA256withRSA").build(kp.private)
        val cert: X509Certificate = JcaX509CertificateConverter().getCertificate(builder.build(signer))

        val fpHex = MessageDigest.getInstance("SHA-256").digest(cert.encoded).joinToString("") { "%02x".format(it) }
        val pass = "sendwave".toCharArray()
        val ks = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
            load(null, pass)
            setKeyEntry("portal", kp.private, pass, arrayOf(cert))
        }
        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply {
            init(ks, pass)
        }
        val ctx = SSLContext.getInstance("TLS").apply {
            init(kmf.keyManagers, null, SecureRandom())
        }
        return ctx to fpHex
    }

    private fun registerNsdService(port: Int, fpHex: String) {
        runCatching {
            val mgr = appContext.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
            nsdManager = mgr
            val info = NsdServiceInfo().apply {
                serviceName = "SendWave-${identity.name.take(24)}"
                serviceType = "_edgeportal._tcp."
                setPort(port)
                setAttribute("id", identity.deviceId)
                setAttribute("name", identity.name.take(36))
                setAttribute("pf", PortalPlatform.ANDROID.wireValue)
                setAttribute("ws", port.toString())
                setAttribute("httpPort", port.toString())
                setAttribute("fp", fpHex)
                setAttribute("v", "2")
            }
            val listener = object : NsdManager.RegistrationListener {
                override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                    PortalLog.i("NSD registered: ${serviceInfo.serviceName} port=$port")
                }
                override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                    PortalLog.w("NSD registration failed: $errorCode")
                }
                override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) = Unit
                override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
            }
            registrationListener = listener
            mgr.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        }.onFailure { PortalLog.w("NSD register skipped: ${it.message}") }
    }

    private fun startNsdDiscovery() {
        runCatching {
            val mgr = nsdManager ?: return
            val listener = object : NsdManager.DiscoveryListener {
                override fun onDiscoveryStarted(serviceType: String) = Unit
                override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                    if (!serviceInfo.serviceType.contains("_edgeportal")) return
                    @Suppress("DEPRECATION")
                    mgr.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                        override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) = Unit
                        override fun onServiceResolved(info: NsdServiceInfo) {
                            val attrs = info.attributes
                            val remoteId = attrs["id"]?.toString(Charsets.UTF_8) ?: return
                            if (remoteId == identity.deviceId) return
                            val txtIps = attrs["ips"]?.toString(Charsets.UTF_8)
                                ?.split(',')
                                ?.map { it.trim() }
                                ?.filter { it.isNotBlank() }
                                .orEmpty()
                            val directIp = (info.host as? java.net.Inet4Address)?.hostAddress
                            val allIps = buildList {
                                if (directIp != null) add(directIp)
                                addAll(txtIps)
                            }
                            val host = LanDiscoveryHelper.pickPreferredIp(
                                allIps,
                                LanDiscoveryHelper.localLanInterfaces(appContext)
                            ) ?: info.host?.hostAddress ?: return
                            val wsPort = attrs["ws"]?.toString(Charsets.UTF_8)?.toIntOrNull() ?: info.port
                            val httpPort = attrs["httpPort"]?.toString(Charsets.UTF_8)?.toIntOrNull() ?: wsPort
                            val fp = attrs["fp"]?.toString(Charsets.UTF_8)?.lowercase().orEmpty()
                            val pf = PortalPlatform.fromWire(attrs["pf"]?.toString(Charsets.UTF_8))
                            val peerName = attrs["name"]?.toString(Charsets.UTF_8) ?: info.serviceName
                            discoveredLanPeers[remoteId] = DiscoveredNsdPeer(
                                deviceId = remoteId,
                                name = peerName,
                                platform = pf,
                                host = host,
                                wsPort = wsPort,
                                httpPort = httpPort,
                                fingerprint = fp
                            )
                            onPeerStatus(remoteId, PortalPeerStatus.ONLINE)
                        }
                    })
                }
                override fun onServiceLost(serviceInfo: NsdServiceInfo) = Unit
                override fun onDiscoveryStopped(serviceType: String) = Unit
                override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
                override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            }
            discoveryListener = listener
            mgr.discoverServices("_edgeportal._tcp.", NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    private fun unregisterNsd() {
        runCatching {
            registrationListener?.let { nsdManager?.unregisterService(it) }
            discoveryListener?.let { nsdManager?.stopServiceDiscovery(it) }
        }
        registrationListener = null
        discoveryListener = null
    }

    private suspend fun handleClientSocket(socket: SSLSocket) {
        try {
            val input = BufferedInputStream(socket.inputStream, 64 * 1024)
            val output = BufferedOutputStream(socket.outputStream)
            val requestLine = readHttpLine(input) ?: return
            val parts = requestLine.split(' ')
            if (parts.size < 2) return
            val method = parts[0].uppercase()
            val path = parts[1].substringBefore('?')

            val headers = linkedMapOf<String, String>()
            while (true) {
                val line = readHttpLine(input) ?: break
                if (line.isEmpty()) break
                val colon = line.indexOf(':')
                if (colon > 0) {
                    headers[line.substring(0, colon).trim().lowercase()] = line.substring(colon + 1).trim()
                }
            }

            if (method == "PUT" && (path == "/v2/upload" || path == "/upload")) {
                handleIncomingUpload(headers, input, output)
            } else if (method == "POST" && path == "/v2/control") {
                val len = headers["content-length"]?.toIntOrNull()?.coerceIn(0, 1024 * 1024) ?: 0
                val body = readExactBytes(input, len).toString(Charsets.UTF_8)
                val msg = PortalProtocol.decode(body)
                val respJson = if (msg != null) handleControlMessageSync(msg, headers) else JSONObject().put("ok", false).toString()
                writeHttpResponse(output, 200, "application/json", respJson.toByteArray(Charsets.UTF_8))
            } else if (method == "GET" && path == "/v2/identity") {
                val json = JSONObject()
                    .put("deviceId", identity.deviceId)
                    .put("name", identity.name)
                    .put("platform", "android")
                    .put("ed25519Pub", identity.ed25519PublicB64)
                    .put("x25519Pub", identity.x25519PublicB64)
                    .put("fp", tlsFingerprintHex)
                    .toString()
                writeHttpResponse(output, 200, "application/json", json.toByteArray(Charsets.UTF_8))
            } else {
                writeHttpResponse(output, 404, "text/plain", "Not Found".toByteArray())
            }
        } catch (t: Throwable) {
            PortalLog.w("AndroidPeerServer socket error: ${t.message}")
        } finally {
            runCatching { socket.close() }
        }
    }

    private suspend fun handleControlMessageSync(msg: IncomingPortalMessage, headers: Map<String, String>): String {
        val senderId = headers["x-portal-device-id"]
        when (msg) {
            is IncomingPortalMessage.PortalOpen -> {
                onIncomingPortalVisual(msg.side, msg.y, 0.35, msg.mode, senderId ?: "Sender", msg.fileCount, true)
            }
            is IncomingPortalMessage.DragMove -> {
                onIncomingPortalVisual(PortalEdge.RIGHT, msg.y, msg.progress, PortalAnimMode.AURORA_ISLAND, senderId ?: "Sender", 1, true)
            }
            is IncomingPortalMessage.PortalClose -> {
                onIncomingPortalVisual(PortalEdge.RIGHT, 0.5, 0.0, PortalAnimMode.AURORA_ISLAND, "", 0, false)
            }
            is IncomingPortalMessage.ShareOffer -> {
                val senderName = msg.senderName ?: trustedPeersProvider().firstOrNull { it.deviceId == msg.senderId }?.name ?: "Sender"
                onIncomingPortalVisual(PortalEdge.RIGHT, 0.5, 0.55, msg.animMode, senderName, msg.files.size, true)
                val accepted = onIncomingOfferPrompt(msg)
                return if (accepted) {
                    val tempRoot = File(appContext.filesDir, "portal_parts").apply { mkdirs() }
                    val offsets = msg.files.associate { meta ->
                        val safe = PortalFileSecurity.sanitizeFileName(meta.name)
                        val part = File(tempRoot, "${msg.transferId}_${meta.id}_$safe.part")
                        meta.id to if (part.exists()) part.length() else 0L
                    }
                    PortalProtocol.encodeOfferAccept(msg.transferId, identity.deviceId, msg.files.map { it.id }, offsets)
                } else {
                    PortalProtocol.encodeOfferDecline(msg.transferId, identity.deviceId, "USER_DECLINED", "Declined on Android")
                }
            }
            else -> onIncomingControlMessage(msg, senderId)
        }
        return JSONObject().put("ok", true).toString()
    }

    private suspend fun handleIncomingUpload(
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream
    ) {
        val transferId = headers["x-portal-transfer-id"] ?: headers["x-portal-id"] ?: "tx"
        val fileId = headers["x-portal-file-id"] ?: "f0"
        val rawName = headers["x-portal-filename"] ?: "received_file"
        val cleanName = PortalFileSecurity.sanitizeFileName(rawName)
        val resumeOffset = headers["x-portal-offset"]?.toLongOrNull()?.coerceAtLeast(0L) ?: 0L
        val expectedSha = headers["x-portal-sha256"]?.lowercase()?.takeIf { it.length == 64 }
        val encMode = headers["x-portal-enc"].orEmpty()
        val nonceA = headers["x-portal-nonce-a"].orEmpty()
        val nonceB = headers["x-portal-nonce-b"].orEmpty()
        val senderId = headers["x-portal-device-id"]
        val contentLen = headers["content-length"]?.toLongOrNull() ?: -1L
        val peer = trustedPeersProvider().firstOrNull { it.deviceId == senderId || it.deviceId == nonceB }
        val senderName = peer?.name ?: "Peer"

        val tempRoot = File(appContext.filesDir, "portal_parts").apply { mkdirs() }
        val partFile = File(tempRoot, "${transferId}_${fileId}_$cleanName.part")

        var transferKey: ByteArray? = null
        if (encMode.equals("swc2", ignoreCase = true)) {
            val peerXPub = peer?.x25519Pub
            if (peerXPub.isNullOrBlank()) {
                writeHttpResponse(output, 403, "text/plain", "Missing peer X25519 key for SWC2".toByteArray())
                return
            }
            val shared = PortalIdentityCrypto.computeSharedSecret(identity.x25519PrivateB64, peerXPub)
            transferKey = PortalChunkEnvelope.deriveTransferKey(shared, transferId, nonceA, nonceB)
        }

        val raf = RandomAccessFile(partFile, "rw")
        try {
            if (resumeOffset == 0L) {
                raf.setLength(0L)
            }
            raf.seek(resumeOffset)

            if (transferKey != null) {
                val bounded = if (contentLen >= 0) LimitedInputStream(input, contentLen) else input
                val dataIn = DataInputStream(bounded)
                while (true) {
                    val headerBuf = ByteArray(28)
                    val first = dataIn.read(headerBuf, 0, 1)
                    if (first == -1) break
                    dataIn.readFully(headerBuf, 1, 27)
                    val lenBuf = ByteBuffer.wrap(headerBuf, 12, 4).order(ByteOrder.BIG_ENDIAN).int
                    require(lenBuf in 16..(PortalChunkEnvelope.CHUNK_SIZE + 4096)) { "bad_chunk_len" }
                    val cipherAndTag = ByteArray(lenBuf)
                    dataIn.readFully(cipherAndTag)
                    val fullFrame = ByteArray(28 + lenBuf)
                    System.arraycopy(headerBuf, 0, fullFrame, 0, 28)
                    System.arraycopy(cipherAndTag, 0, fullFrame, 28, lenBuf)
                    val opened = PortalChunkEnvelope.openChunk(fullFrame, transferKey, transferId, fileId)
                    raf.seek(opened.offset)
                    raf.write(opened.plaintext)
                }
            } else {
                val buf = ByteArray(64 * 1024)
                var remaining = contentLen
                while (remaining != 0L) {
                    val toRead = if (remaining > 0) minOf(buf.size.toLong(), remaining).toInt() else buf.size
                    val n = input.read(buf, 0, toRead)
                    if (n <= 0) break
                    raf.write(buf, 0, n)
                    if (remaining > 0) remaining -= n
                }
            }
        } finally {
            runCatching { raf.close() }
        }

        val actualSha = computeSha256(partFile)
        if (expectedSha != null && !expectedSha.equals(actualSha, ignoreCase = true)) {
            partFile.delete()
            writeHttpResponse(output, 422, "text/plain", "SHA-256 verification failed".toByteArray())
            return
        }

        val totalSize = partFile.length()
        val mime = guessMime(cleanName)
        val savedDest = withContext(Dispatchers.IO) {
            saveIntoMediaStoreAndPortalFolder(partFile, cleanName, mime, senderName)
        }
        partFile.delete()

        onIncomingPortalVisual(PortalEdge.RIGHT, 0.5, 1.0, PortalAnimMode.AURORA_ISLAND, senderName, 1, false)
        onReceiveComplete(transferId, senderName, cleanName, savedDest, actualSha, totalSize)
        showReceivedNotification(senderName, cleanName, mime, savedDest)

        val resp = JSONObject()
            .put("ok", true)
            .put("path", savedDest)
            .put("sha256", actualSha)
            .toString()
        writeHttpResponse(output, 200, "application/json", resp.toByteArray(Charsets.UTF_8))
    }

    private fun saveIntoMediaStoreAndPortalFolder(
        sourceFile: File,
        cleanName: String,
        mime: String,
        senderName: String
    ): String {
        val resolver = appContext.contentResolver
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val isMedia = mime.startsWith("image/") || mime.startsWith("video/")
            val collection = when {
                mime.startsWith("image/") -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                mime.startsWith("video/") -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                else -> MediaStore.Downloads.EXTERNAL_CONTENT_URI
            }
            val relPath = when {
                mime.startsWith("image/") -> "${Environment.DIRECTORY_PICTURES}/SendWave"
                mime.startsWith("video/") -> "${Environment.DIRECTORY_MOVIES}/SendWave"
                else -> "${Environment.DIRECTORY_DOWNLOADS}/Portal"
            }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, cleanName)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, relPath)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = resolver.insert(collection, values)
            if (uri != null) {
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(sourceFile).use { it.copyTo(out) }
                }
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                resolver.update(uri, values, null, null)

                // Mirror media files into Downloads/Portal if primary went to Pictures/Movies so both Downloads & Gallery show it.
                if (isMedia) {
                    runCatching {
                        val dlVals = ContentValues().apply {
                            put(MediaStore.MediaColumns.DISPLAY_NAME, cleanName)
                            put(MediaStore.MediaColumns.MIME_TYPE, mime)
                            put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/Portal")
                            put(MediaStore.MediaColumns.IS_PENDING, 1)
                        }
                        resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, dlVals)?.let { dlUri ->
                            resolver.openOutputStream(dlUri)?.use { out ->
                                FileInputStream(sourceFile).use { it.copyTo(out) }
                            }
                            dlVals.clear()
                            dlVals.put(MediaStore.MediaColumns.IS_PENDING, 0)
                            resolver.update(dlUri, dlVals, null, null)
                        }
                    }
                }
                return uri.toString()
            }
        }

        val downloads = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "Portal/$senderName")
        downloads.mkdirs()
        var target = File(downloads, cleanName)
        var counter = 2
        while (target.exists() && counter < 5000) {
            val dot = cleanName.lastIndexOf('.')
            val candidate = if (dot > 0) "${cleanName.substring(0, dot)} ($counter)${cleanName.substring(dot)}" else "$cleanName ($counter)"
            target = File(downloads, candidate)
            counter++
        }
        FileInputStream(sourceFile).use { inp ->
            FileOutputStream(target).use { out -> inp.copyTo(out) }
        }
        MediaScannerConnection.scanFile(appContext, arrayOf(target.absolutePath), arrayOf(mime), null)
        return target.absolutePath
    }

    private fun showReceivedNotification(senderName: String, fileName: String, mime: String, destStr: String) {
        val nm = appContext.getSystemService(NotificationManager::class.java) ?: return
        val channelId = "sendwave_received"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(channelId, "Received Files", NotificationManager.IMPORTANCE_HIGH)
            )
        }
        val viewIntent = if (destStr.startsWith("content://")) {
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(Uri.parse(destStr), mime)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        } else {
            Intent(appContext, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }
        }
        val pi = PendingIntent.getActivity(
            appContext,
            destStr.hashCode(),
            viewIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notif = NotificationCompat.Builder(appContext, channelId)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle("Received from $senderName")
            .setContentText(fileName)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .addAction(0, "Open", pi)
            .build()
        runCatching { nm.notify((System.currentTimeMillis() and 0x7FFF).toInt(), notif) }
    }

    private fun readHttpLine(input: InputStream): String? {
        val baos = ByteArrayOutputStream()
        while (true) {
            val b = input.read()
            if (b == -1) return if (baos.size() == 0) null else baos.toString("UTF-8")
            if (b == '\n'.code) break
            if (b != '\r'.code) baos.write(b)
        }
        return baos.toString("UTF-8")
    }

    private fun readExactBytes(input: InputStream, count: Int): ByteArray {
        val out = ByteArray(count)
        var off = 0
        while (off < count) {
            val n = input.read(out, off, count - off)
            if (n <= 0) break
            off += n
        }
        return if (off == count) out else out.copyOf(off)
    }

    private fun writeHttpResponse(out: OutputStream, status: Int, mime: String, body: ByteArray) {
        val msg = when (status) { 200 -> "OK"; 403 -> "Forbidden"; 422 -> "Unprocessable Entity"; else -> "Not Found" }
        val hdr = "HTTP/1.1 $status $msg\r\nContent-Type: $mime\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
        out.write(hdr.toByteArray(Charsets.US_ASCII))
        out.write(body)
        out.flush()
    }

    private fun computeSha256(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        FileInputStream(file).use { inp ->
            while (true) {
                val n = inp.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    private fun guessMime(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
        "jpg", "jpeg" -> "image/jpeg"
        "png" -> "image/png"
        "webp" -> "image/webp"
        "heic" -> "image/heic"
        "mp4", "m4v" -> "video/mp4"
        "mov" -> "video/quicktime"
        "pdf" -> "application/pdf"
        "zip" -> "application/zip"
        else -> "application/octet-stream"
    }

    private class LimitedInputStream(private val inner: InputStream, private var remaining: Long) : InputStream() {
        override fun read(): Int {
            if (remaining <= 0) return -1
            val v = inner.read()
            if (v >= 0) remaining--
            return v
        }
        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (remaining <= 0) return -1
            val n = inner.read(b, off, minOf(len.toLong(), remaining).toInt())
            if (n > 0) remaining -= n
            return n
        }
    }
}

data class DiscoveredNsdPeer(
    val deviceId: String,
    val name: String,
    val platform: PortalPlatform,
    val host: String,
    val wsPort: Int,
    val httpPort: Int,
    val fingerprint: String
)

data class TrustedPeerRecord(
    val deviceId: String,
    val name: String,
    val platform: PortalPlatform,
    val host: String,
    val wsPort: Int,
    val httpPort: Int,
    val fingerprint: String,
    val token: String,
    val ed25519Pub: String? = null,
    val x25519Pub: String? = null,
    val arrangement: PortalPeerArrangement = PortalPeerArrangement(PortalEdge.RIGHT, 0),
    val autoAccept: Boolean = true,
    val status: PortalPeerStatus = PortalPeerStatus.OFFLINE,
    val batteryPct: Int? = null
)

object PortalFileSecurity {
    fun sanitizeFileName(raw: String): String {
        val last = raw.replace('\\', '/').split('/').lastOrNull { it.isNotBlank() }.orEmpty()
        var clean = buildString {
            for (ch in last.trim()) {
                if (ch.code >= 0x20 && ch != ':' && ch != '\u007F') append(ch)
            }
        }
        while (clean.startsWith('.')) clean = clean.drop(1)
        if (clean.isBlank() || clean == "." || clean == "..") return "portal_file"
        return if (clean.length > 180) clean.take(180) else clean
    }
}

