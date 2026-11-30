package local.edgebar.portal

import org.json.JSONArray
import org.json.JSONObject
import java.net.URI
import java.net.URLDecoder

data class PairingQrPayload(
    val host: String,
    val wsPort: Int,
    val httpPort: Int,
    val secret: String,
    val fingerprint: String,
    val fallbackHosts: List<String> = emptyList()
)

data class ApkUpdateInfo(
    val versionCode: Int,
    val versionName: String,
    val sizeBytes: Long,
    val sha256: String,
    val appVersion: String? = null,
    val downloadUrl: String? = null
) {
    companion object {
        fun fromJson(obj: JSONObject?): ApkUpdateInfo? = obj?.let {
            ApkUpdateInfo(
                versionCode = it.optInt("versionCode", 0),
                versionName = it.optString("versionName", "unknown"),
                sizeBytes = it.optLong("sizeBytes", 0L),
                sha256 = it.optString("sha256", ""),
                appVersion = it.optString("appVersion", "").ifBlank { null },
                downloadUrl = it.optString("downloadUrl", "").ifBlank { null }
            )
        }
    }
}

data class PortalShareFileMeta(
    val id: String,
    val name: String,
    val size: Long,
    val mime: String,
    val thumbnail: String? = null
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("name", name)
        put("size", size)
        put("mime", mime)
        if (!thumbnail.isNullOrBlank()) put("thumbnail", thumbnail)
    }

    companion object {
        fun fromJson(obj: JSONObject): PortalShareFileMeta = PortalShareFileMeta(
            id = obj.optString("id", "f0"),
            name = obj.optString("name", "file"),
            size = obj.optLong("size", 0L),
            mime = obj.optString("mime", "application/octet-stream"),
            thumbnail = obj.optString("thumbnail", "").ifBlank { null }
        )
    }
}

data class PortalPeerSummary(
    val deviceId: String,
    val name: String,
    val platform: PortalPlatform,
    val status: PortalPeerStatus,
    val edgePlacement: PortalPeerArrangement,
    val batteryPct: Int? = null,
    val logicalClock: Long = 0L
) {
    companion object {
        fun fromJson(obj: JSONObject): PortalPeerSummary {
            val arr = obj.optJSONObject("edgePlacement")
            val edge = PortalEdge.fromWire(arr?.optString("edge", "left") ?: "left")
            val slot = arr?.optInt("slotOrder", 0) ?: 0
            return PortalPeerSummary(
                deviceId = obj.optString("deviceId"),
                name = obj.optString("name", "Peer"),
                platform = PortalPlatform.fromWire(obj.optString("platform", "mac")),
                status = PortalPeerStatus.fromWire(obj.optString("status", "offline")),
                edgePlacement = PortalPeerArrangement(edge, slot),
                batteryPct = if (obj.has("batteryPct") && !obj.isNull("batteryPct")) obj.optInt("batteryPct") else null,
                logicalClock = obj.optLong("logicalClock", 0L)
            )
        }
    }
}

sealed class IncomingPortalMessage {
    data class HelloAck(
        val accepted: Boolean,
        val deviceId: String,
        val deviceToken: String?,
        val httpPort: Int,
        val reason: String?,
        val apk: ApkUpdateInfo?
    ) : IncomingPortalMessage()

    data class TransferProgress(val id: String, val percent: Int, val deviceId: String? = null, val bytesPerSec: Long? = null) : IncomingPortalMessage()
    data class TransferDone(val id: String, val path: String, val deviceId: String? = null, val sha256: String? = null) : IncomingPortalMessage()
    data class ApkUpdate(val info: ApkUpdateInfo) : IncomingPortalMessage()
    data class PortalOpen(
        val id: String,
        val side: PortalEdge,
        val y: Double,
        val targetId: String? = null,
        val phaseSeed: Double = 0.0,
        val mode: PortalAnimMode = PortalAnimMode.AURORA_ISLAND,
        val fileCount: Int = 1
    ) : IncomingPortalMessage()
    data class DragMove(val id: String, val progress: Double, val y: Double) : IncomingPortalMessage()
    data class PortalClose(val id: String) : IncomingPortalMessage()
    data class AnimSync(
        val state: String,
        val progress: Double,
        val y: Double,
        val gradientPhaseSeed: Double,
        val mode: PortalAnimMode? = null,
        val deviceId: String? = null,
        val fileCount: Int = 1
    ) : IncomingPortalMessage()
    data class PeersSnapshot(val senderId: String, val peers: List<PortalPeerSummary>) : IncomingPortalMessage()
    data class PeerUpdate(
        val deviceId: String,
        val name: String? = null,
        val platform: PortalPlatform? = null,
        val status: PortalPeerStatus,
        val batteryPct: Int? = null,
        val edgePlacement: PortalPeerArrangement? = null,
        val logicalClock: Long? = null
    ) : IncomingPortalMessage()
    data class ShareOffer(
        val transferId: String,
        val senderId: String,
        val senderName: String?,
        val targets: List<String>,
        val files: List<PortalShareFileMeta>,
        val animMode: PortalAnimMode = PortalAnimMode.AURORA_ISLAND,
        val clipboardText: String? = null
    ) : IncomingPortalMessage()
    data class OfferAccept(
        val transferId: String,
        val deviceId: String,
        val acceptedFileIds: List<String> = emptyList(),
        val resumeOffsets: Map<String, Long> = emptyMap()
    ) : IncomingPortalMessage()
    data class OfferDecline(val transferId: String, val deviceId: String, val code: String, val message: String? = null) : IncomingPortalMessage()
    data class ChunkAck(val transferId: String, val fileId: String, val deviceId: String, val nextOffset: Long) : IncomingPortalMessage()
    data class TransferError(val transferId: String, val deviceId: String, val code: String, val message: String) : IncomingPortalMessage()
    data class HistoryEventMsg(val event: PortalHistoryEvent) : IncomingPortalMessage()
    data class SettingsSync(
        val deviceId: String,
        val logicalClock: Long,
        val preferredMode: PortalAnimMode? = null,
        val clipboardEnabled: Boolean? = null
    ) : IncomingPortalMessage()
    data class TrustIntro(
        val candidateId: String,
        val candidateName: String,
        val candidatePlatform: PortalPlatform,
        val candidateEd25519Pub: String,
        val candidateX25519Pub: String,
        val candidateTlsFingerprint: String?,
        val introducedBy: String,
        val introducedByName: String
    ) : IncomingPortalMessage()
    data class PairRequest(
        val deviceId: String,
        val name: String,
        val platform: PortalPlatform,
        val ed25519Pub: String,
        val x25519Pub: String,
        val code: String,
        val signature: String
    ) : IncomingPortalMessage()
    data class PairConfirm(val deviceId: String, val sasDigits: String, val accepted: Boolean) : IncomingPortalMessage()
    data class PeerRevoked(val deviceId: String, val reason: String?) : IncomingPortalMessage()
    data class ProtocolError(val id: String?, val code: String, val message: String) : IncomingPortalMessage()
    data class Unknown(val type: String, val version: Int) : IncomingPortalMessage()
}

object PortalProtocol {
    const val VERSION = 2

    fun encodeHello(
        deviceName: String,
        token: String,
        deviceId: String? = null,
        ed25519Pub: String? = null,
        preferredMode: PortalAnimMode = PortalAnimMode.AURORA_ISLAND,
        clipboardEnabled: Boolean = false,
        authSig: String? = null,
        appVersion: String? = null,
        versionCode: Int? = null
    ): String {
        return JSONObject()
            .put("v", VERSION)
            .put("type", "hello")
            .put("deviceName", deviceName)
            .put("token", token)
            .apply {
                if (!deviceId.isNullOrBlank()) put("deviceId", deviceId)
                put("platform", PortalPlatform.ANDROID.wireValue)
                if (!ed25519Pub.isNullOrBlank()) put("ed25519Pub", ed25519Pub)
                if (!authSig.isNullOrBlank()) put("authSig", authSig)
                if (!appVersion.isNullOrBlank()) put("appVersion", appVersion)
                if (versionCode != null) put("versionCode", versionCode)
                put("protocol", VERSION)
                put("caps", JSONObject().apply {
                    put("animationModes", JSONArray(PortalAnimMode.entries.map { it.wireValue }))
                    put("preferredMode", preferredMode.wireValue)
                    put("maxParallelTransfers", 3)
                    put("maxRefreshRateHz", 120)
                    put("protocolMin", 1)
                    put("protocolMax", VERSION)
                    put("resumableChunks", true)
                    put("clipboardSupported", true)
                    put("clipboardEnabled", clipboardEnabled)
                })
            }
            .toString()
    }

    fun encodePairRequest(
        identity: LocalMeshIdentity,
        code: String,
        targetPeerId: String = "mac"
    ): String {
        val sig = PortalIdentityCrypto.signChallenge(identity.ed25519PrivateB64, code, identity.deviceId, targetPeerId)
        return JSONObject()
            .put("v", VERSION)
            .put("type", "pair_request")
            .put("deviceId", identity.deviceId)
            .put("name", identity.name)
            .put("platform", PortalPlatform.ANDROID.wireValue)
            .put("ed25519Pub", identity.ed25519PublicB64)
            .put("x25519Pub", identity.x25519PublicB64)
            .put("code", code)
            .put("signature", sig)
            .toString()
    }

    fun encodePairConfirm(deviceId: String, sasDigits: String, accepted: Boolean): String = JSONObject()
        .put("v", VERSION)
        .put("type", "pair_confirm")
        .put("deviceId", deviceId)
        .put("sasDigits", sasDigits)
        .put("accepted", accepted)
        .toString()

    fun encodeShareOffer(
        transferId: String,
        senderId: String,
        senderName: String,
        targets: List<String>,
        files: List<PortalShareFileMeta>,
        animMode: PortalAnimMode,
        clipboardText: String? = null
    ): String = JSONObject().apply {
        put("v", VERSION)
        put("type", "share_offer")
        put("transferId", transferId)
        put("senderId", senderId)
        put("senderName", senderName)
        put("targets", JSONArray(targets))
        put("files", JSONArray(files.map { it.toJson() }))
        put("animMode", animMode.wireValue)
        if (!clipboardText.isNullOrBlank()) put("clipboardText", clipboardText)
    }.toString()

    fun encodeOfferAccept(transferId: String, deviceId: String, acceptedFileIds: List<String>, resumeOffsets: Map<String, Long>): String {
        val offsetsJson = JSONObject()
        resumeOffsets.forEach { (k, v) -> offsetsJson.put(k, v) }
        return JSONObject()
            .put("v", VERSION)
            .put("type", "offer_accept")
            .put("transferId", transferId)
            .put("deviceId", deviceId)
            .put("acceptedFileIds", JSONArray(acceptedFileIds))
            .put("resumeOffsets", offsetsJson)
            .toString()
    }

    fun encodeOfferDecline(transferId: String, deviceId: String, code: String, message: String? = null): String = JSONObject()
        .put("v", VERSION)
        .put("type", "offer_decline")
        .put("transferId", transferId)
        .put("deviceId", deviceId)
        .put("code", code)
        .apply { if (message != null) put("message", message) }
        .toString()

    fun encodeHistoryEvent(ev: PortalHistoryEvent): String {
        val obj = ev.toJson()
        obj.put("v", VERSION)
        obj.put("type", "history_event")
        return obj.toString()
    }

    fun encodePeerUpdate(
        deviceId: String,
        name: String? = null,
        status: PortalPeerStatus,
        batteryPct: Int? = null,
        logicalClock: Long? = null
    ): String = JSONObject().apply {
        put("v", VERSION)
        put("type", "peer_update")
        put("deviceId", deviceId)
        if (name != null) put("name", name)
        put("platform", PortalPlatform.ANDROID.wireValue)
        put("status", status.wireValue)
        if (batteryPct != null) put("batteryPct", batteryPct)
        if (logicalClock != null) put("logicalClock", logicalClock)
    }.toString()

    fun encodeSettingsSync(deviceId: String, logicalClock: Long, mode: PortalAnimMode, clipboardEnabled: Boolean): String = JSONObject()
        .put("v", VERSION)
        .put("type", "settings_sync")
        .put("deviceId", deviceId)
        .put("logicalClock", logicalClock)
        .put("preferredMode", mode.wireValue)
        .put("clipboardEnabled", clipboardEnabled)
        .toString()

    fun encodeDragStart(id: String, name: String, size: Long, mime: String, thumbnailBase64: String?): String =
        JSONObject()
            .put("v", VERSION)
            .put("type", "drag_start")
            .put("id", id)
            .put("name", name)
            .put("size", size)
            .put("mime", mime)
            .apply { if (!thumbnailBase64.isNullOrBlank()) put("thumbnail", thumbnailBase64) }
            .toString()

    fun encodePortalOpen(
        id: String,
        edge: PortalEdge,
        normalizedY: Double,
        targetId: String? = null,
        phaseSeed: Double? = null,
        mode: PortalAnimMode? = null,
        fileCount: Int? = null
    ): String = JSONObject()
        .put("v", VERSION)
        .put("type", "portal_open")
        .put("id", id)
        .put("side", edge.wireValue)
        .put("y", normalizedY.coerceIn(0.05, 0.95))
        .apply {
            if (!targetId.isNullOrBlank()) put("targetId", targetId)
            if (phaseSeed != null) put("phaseSeed", phaseSeed)
            if (mode != null) put("mode", mode.wireValue)
            if (fileCount != null) put("fileCount", fileCount)
        }
        .toString()

    fun encodeDragMove(id: String, progress: Double, normalizedY: Double): String = JSONObject()
        .put("v", VERSION)
        .put("type", "drag_move")
        .put("id", id)
        .put("progress", progress.coerceIn(0.0, 1.0))
        .put("y", normalizedY.coerceIn(0.05, 0.95))
        .toString()

    fun encodeDragCancel(id: String): String = JSONObject()
        .put("v", VERSION)
        .put("type", "drag_cancel")
        .put("id", id)
        .toString()

    fun encodePortalClose(id: String): String = JSONObject()
        .put("v", VERSION)
        .put("type", "portal_close")
        .put("id", id)
        .toString()

    fun encodeDragDrop(id: String): String = JSONObject()
        .put("v", VERSION)
        .put("type", "drag_drop")
        .put("id", id)
        .toString()

    fun encodeAnimSync(
        state: String,
        progress: Double,
        y: Double,
        gradientPhaseSeed: Double,
        mode: PortalAnimMode? = null,
        deviceId: String? = null,
        fileCount: Int? = null
    ): String = JSONObject()
        .put("v", VERSION)
        .put("type", "anim_sync")
        .put("state", state)
        .put("progress", progress.coerceIn(0.0, 1.0))
        .put("y", y.coerceIn(0.05, 0.95))
        .put("gradientPhaseSeed", gradientPhaseSeed)
        .apply {
            if (mode != null) put("mode", mode.wireValue)
            if (!deviceId.isNullOrBlank()) put("deviceId", deviceId)
            if (fileCount != null) put("fileCount", fileCount)
        }
        .toString()

    fun decode(rawJson: String): IncomingPortalMessage? {
        return runCatching {
            val root = JSONObject(rawJson)
            val version = when {
                root.has("v") -> root.optInt("v", VERSION)
                root.has("version") -> root.optInt("version", VERSION)
                else -> VERSION
            }
            val type = root.optString("type", "")
            if (type.isBlank()) return null
            val payload = root.optJSONObject("payload") ?: root

            when (type) {
                "hello_ack" -> IncomingPortalMessage.HelloAck(
                    accepted = payload.optBoolean("accepted", false),
                    deviceId = payload.optString("deviceId", ""),
                    deviceToken = payload.optString("deviceToken", "").ifBlank { null },
                    httpPort = payload.optInt("httpPort", 0),
                    reason = payload.optString("reason", "").ifBlank { null },
                    apk = ApkUpdateInfo.fromJson(payload.optJSONObject("apk"))
                )
                "apk_update" -> ApkUpdateInfo.fromJson(payload)?.let { IncomingPortalMessage.ApkUpdate(it) }
                "portal_open" -> IncomingPortalMessage.PortalOpen(
                    id = payload.optString("id"),
                    side = PortalEdge.fromWire(payload.optString("side", "left")),
                    y = payload.optDouble("y", 0.5),
                    targetId = payload.optString("targetId", "").ifBlank { null },
                    phaseSeed = payload.optDouble("phaseSeed", 0.0),
                    mode = PortalAnimMode.fromWire(payload.optString("mode", "aurora_island")),
                    fileCount = payload.optInt("fileCount", 1)
                )
                "drag_move" -> IncomingPortalMessage.DragMove(
                    id = payload.optString("id"),
                    progress = payload.optDouble("progress", 0.0),
                    y = payload.optDouble("y", 0.5)
                )
                "portal_close" -> IncomingPortalMessage.PortalClose(payload.optString("id"))
                "anim_sync" -> IncomingPortalMessage.AnimSync(
                    state = payload.optString("state", "hidden"),
                    progress = payload.optDouble("progress", 0.0),
                    y = payload.optDouble("y", 0.5),
                    gradientPhaseSeed = payload.optDouble("gradientPhaseSeed", 0.0),
                    mode = payload.optString("mode", "").takeIf { it.isNotBlank() }?.let { PortalAnimMode.fromWire(it) },
                    deviceId = payload.optString("deviceId", "").ifBlank { null },
                    fileCount = payload.optInt("fileCount", 1)
                )
                "peers_snapshot" -> {
                    val arr = payload.optJSONArray("peers")
                    val peers = buildList {
                        if (arr != null) {
                            for (i in 0 until arr.length()) {
                                arr.optJSONObject(i)?.let { add(PortalPeerSummary.fromJson(it)) }
                            }
                        }
                    }
                    IncomingPortalMessage.PeersSnapshot(payload.optString("senderId"), peers)
                }
                "peer_update" -> {
                    val arr = payload.optJSONObject("edgePlacement")
                    val placement = arr?.let {
                        PortalPeerArrangement(
                            edge = PortalEdge.fromWire(it.optString("edge", "left")),
                            slotOrder = it.optInt("slotOrder", 0)
                        )
                    }
                    IncomingPortalMessage.PeerUpdate(
                        deviceId = payload.optString("deviceId"),
                        name = payload.optString("name", "").ifBlank { null },
                        platform = payload.optString("platform", "").takeIf { it.isNotBlank() }?.let { PortalPlatform.fromWire(it) },
                        status = PortalPeerStatus.fromWire(payload.optString("status", "online")),
                        batteryPct = if (payload.has("batteryPct") && !payload.isNull("batteryPct")) payload.optInt("batteryPct") else null,
                        edgePlacement = placement,
                        logicalClock = if (payload.has("logicalClock")) payload.optLong("logicalClock") else null
                    )
                }
                "share_offer" -> {
                    val targetsArr = payload.optJSONArray("targets")
                    val targets = buildList {
                        if (targetsArr != null) {
                            for (i in 0 until targetsArr.length()) add(targetsArr.optString(i))
                        }
                    }
                    val filesArr = payload.optJSONArray("files")
                    val files = buildList {
                        if (filesArr != null) {
                            for (i in 0 until filesArr.length()) {
                                filesArr.optJSONObject(i)?.let { add(PortalShareFileMeta.fromJson(it)) }
                            }
                        }
                    }
                    IncomingPortalMessage.ShareOffer(
                        transferId = payload.optString("transferId"),
                        senderId = payload.optString("senderId"),
                        senderName = payload.optString("senderName", "").ifBlank { null },
                        targets = targets,
                        files = files,
                        animMode = PortalAnimMode.fromWire(payload.optString("animMode", "aurora_island")),
                        clipboardText = payload.optString("clipboardText", "").ifBlank { null }
                    )
                }
                "offer_accept" -> {
                    val ids = payload.optJSONArray("acceptedFileIds")
                    val acceptedList = buildList {
                        if (ids != null) for (i in 0 until ids.length()) add(ids.optString(i))
                    }
                    val offsetsObj = payload.optJSONObject("resumeOffsets")
                    val offsets = mutableMapOf<String, Long>()
                    offsetsObj?.keys()?.forEach { k -> offsets[k] = offsetsObj.optLong(k, 0L) }
                    IncomingPortalMessage.OfferAccept(
                        transferId = payload.optString("transferId"),
                        deviceId = payload.optString("deviceId"),
                        acceptedFileIds = acceptedList,
                        resumeOffsets = offsets
                    )
                }
                "offer_decline" -> IncomingPortalMessage.OfferDecline(
                    transferId = payload.optString("transferId"),
                    deviceId = payload.optString("deviceId"),
                    code = payload.optString("code", "DECLINED"),
                    message = payload.optString("message", "").ifBlank { null }
                )
                "chunk_ack" -> IncomingPortalMessage.ChunkAck(
                    transferId = payload.optString("transferId"),
                    fileId = payload.optString("fileId"),
                    deviceId = payload.optString("deviceId"),
                    nextOffset = payload.optLong("nextOffset", 0L)
                )
                "transfer_error" -> IncomingPortalMessage.TransferError(
                    transferId = payload.optString("transferId"),
                    deviceId = payload.optString("deviceId"),
                    code = payload.optString("code", "TRANSFER_ERROR"),
                    message = payload.optString("message", "Transfer error")
                )
                "history_event" -> IncomingPortalMessage.HistoryEventMsg(PortalHistoryEvent.fromJson(payload))
                "settings_sync" -> IncomingPortalMessage.SettingsSync(
                    deviceId = payload.optString("deviceId"),
                    logicalClock = payload.optLong("logicalClock", 0L),
                    preferredMode = payload.optString("preferredMode", "").takeIf { it.isNotBlank() }?.let { PortalAnimMode.fromWire(it) },
                    clipboardEnabled = if (payload.has("clipboardEnabled")) payload.optBoolean("clipboardEnabled") else null
                )
                "trust_intro" -> IncomingPortalMessage.TrustIntro(
                    candidateId = payload.optString("candidateId"),
                    candidateName = payload.optString("candidateName"),
                    candidatePlatform = PortalPlatform.fromWire(payload.optString("candidatePlatform", "android")),
                    candidateEd25519Pub = payload.optString("candidateEd25519Pub"),
                    candidateX25519Pub = payload.optString("candidateX25519Pub"),
                    candidateTlsFingerprint = payload.optString("candidateTlsFingerprint", "").ifBlank { null },
                    introducedBy = payload.optString("introducedBy"),
                    introducedByName = payload.optString("introducedByName", "Peer")
                )
                "pair_request" -> IncomingPortalMessage.PairRequest(
                    deviceId = payload.optString("deviceId"),
                    name = payload.optString("name"),
                    platform = PortalPlatform.fromWire(payload.optString("platform", "mac")),
                    ed25519Pub = payload.optString("ed25519Pub"),
                    x25519Pub = payload.optString("x25519Pub"),
                    code = payload.optString("code"),
                    signature = payload.optString("signature")
                )
                "pair_confirm" -> IncomingPortalMessage.PairConfirm(
                    deviceId = payload.optString("deviceId"),
                    sasDigits = payload.optString("sasDigits"),
                    accepted = payload.optBoolean("accepted", false)
                )
                "peer_revoked" -> IncomingPortalMessage.PeerRevoked(
                    deviceId = payload.optString("deviceId"),
                    reason = payload.optString("reason", "").ifBlank { null }
                )
                "transfer_progress" -> IncomingPortalMessage.TransferProgress(
                    id = payload.optString("id"),
                    percent = payload.optInt("percent", 0),
                    deviceId = payload.optString("deviceId", "").ifBlank { null },
                    bytesPerSec = if (payload.has("bytesPerSec")) payload.optLong("bytesPerSec") else null
                )
                "transfer_done" -> IncomingPortalMessage.TransferDone(
                    id = payload.optString("id"),
                    path = payload.optString("path", ""),
                    deviceId = payload.optString("deviceId", "").ifBlank { null },
                    sha256 = payload.optString("sha256", "").ifBlank { null }
                )
                "error" -> IncomingPortalMessage.ProtocolError(
                    id = payload.optString("id", "").ifBlank { null },
                    code = payload.optString("code", "UNKNOWN"),
                    message = payload.optString("message", "Unknown protocol error")
                )
                else -> IncomingPortalMessage.Unknown(type, version)
            }
        }.getOrNull()
    }

    fun parsePairingQr(raw: String): PairingQrPayload? {
        val trimmed = raw.trim()
        if (!trimmed.startsWith("sendwave://pair", ignoreCase = true) &&
            !trimmed.startsWith("edgeportal://pair", ignoreCase = true)
        ) {
            return null
        }
        return runCatching {
            val uri = URI(trimmed)
            val params = parseQueryParams(uri.rawQuery.orEmpty())
            val ip = params["ip"].orEmpty()
            val wsPort = params["port"]?.toIntOrNull() ?: 0
            val httpPort = params["http"]?.toIntOrNull() ?: 0
            val secret = params["secret"].orEmpty()
            val fp = params["fp"].orEmpty().lowercase()
            val fallbackHosts = params["ips"]
                ?.split(',')
                ?.map { it.trim() }
                ?.filter { it.isNotBlank() && it != ip }
                .orEmpty()
            if (ip.isBlank() || wsPort <= 0 || httpPort <= 0 || secret.isBlank() || fp.length < 32) {
                null
            } else {
                PairingQrPayload(ip, wsPort, httpPort, secret, fp, fallbackHosts)
            }
        }.getOrNull()
    }

    private fun parseQueryParams(rawQuery: String): Map<String, String> {
        if (rawQuery.isBlank()) return emptyMap()
        val result = linkedMapOf<String, String>()
        for (pair in rawQuery.split('&')) {
            val idx = pair.indexOf('=')
            if (idx <= 0) continue
            val k = URLDecoder.decode(pair.substring(0, idx), Charsets.UTF_8.name())
            val v = URLDecoder.decode(pair.substring(idx + 1), Charsets.UTF_8.name())
            result[k] = v
        }
        return result
    }
}
