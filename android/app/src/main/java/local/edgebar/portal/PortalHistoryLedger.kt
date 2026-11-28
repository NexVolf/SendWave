package local.edgebar.portal

import org.json.JSONArray
import org.json.JSONObject

data class PortalHistoryEvent(
    val eventId: String,
    val deviceId: String,
    val logicalClock: Long,
    val wallTimeMs: Long,
    val transferId: String,
    val senderId: String,
    val senderName: String,
    val targetIds: List<String>,
    val fileSummary: String,
    val totalBytes: Long,
    val fileCount: Int,
    val status: String,
    val direction: String
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("eventId", eventId)
        put("deviceId", deviceId)
        put("logicalClock", logicalClock)
        put("wallTimeMs", wallTimeMs)
        put("transferId", transferId)
        put("senderId", senderId)
        put("senderName", senderName)
        put("targetIds", JSONArray(targetIds))
        put("fileSummary", fileSummary)
        put("totalBytes", totalBytes)
        put("fileCount", fileCount)
        put("status", status)
        put("direction", direction)
    }

    companion object {
        fun fromJson(obj: JSONObject): PortalHistoryEvent {
            val arr = obj.optJSONArray("targetIds")
            val targets = buildList {
                if (arr != null) {
                    for (i in 0 until arr.length()) {
                        add(arr.optString(i))
                    }
                }
            }
            return PortalHistoryEvent(
                eventId = obj.optString("eventId"),
                deviceId = obj.optString("deviceId"),
                logicalClock = obj.optLong("logicalClock", 0L),
                wallTimeMs = obj.optLong("wallTimeMs", 0L),
                transferId = obj.optString("transferId"),
                senderId = obj.optString("senderId"),
                senderName = obj.optString("senderName"),
                targetIds = targets,
                fileSummary = obj.optString("fileSummary"),
                totalBytes = obj.optLong("totalBytes", 0L),
                fileCount = obj.optInt("fileCount", 1),
                status = obj.optString("status", "done"),
                direction = obj.optString("direction", "outgoing")
            )
        }
    }
}

/**
 * Deterministic LWW history ledger keyed by `eventId` and resolved via `(logicalClock, deviceId)`,
 * matching Swift `PortalHistoryLedger` and Windows `HistoryLedger`.
 */
class PortalHistoryLedger(private val maxEntries: Int = 200) {
    private val mutableEvents = mutableListOf<PortalHistoryEvent>()
    val events: List<PortalHistoryEvent>
        get() = mutableEvents.toList()

    @Synchronized
    fun merge(candidate: PortalHistoryEvent): Boolean {
        val idx = mutableEvents.indexOfFirst { it.eventId == candidate.eventId }
        if (idx >= 0) {
            val existing = mutableEvents[idx]
            val newer = candidate.logicalClock > existing.logicalClock ||
                (candidate.logicalClock == existing.logicalClock && candidate.deviceId > existing.deviceId)
            if (!newer) return false
            mutableEvents[idx] = candidate
        } else {
            mutableEvents.add(candidate)
        }
        mutableEvents.sortWith { a, b ->
            when {
                a.wallTimeMs != b.wallTimeMs -> b.wallTimeMs.compareTo(a.wallTimeMs)
                a.logicalClock != b.logicalClock -> b.logicalClock.compareTo(a.logicalClock)
                else -> b.deviceId.compareTo(a.deviceId)
            }
        }
        while (mutableEvents.size > maxEntries) {
            mutableEvents.removeAt(mutableEvents.lastIndex)
        }
        return true
    }

    @Synchronized
    fun exportJsonArray(): String {
        val arr = JSONArray()
        mutableEvents.forEach { arr.put(it.toJson()) }
        return arr.toString()
    }

    @Synchronized
    fun importJsonArray(raw: String) {
        if (raw.isBlank()) return
        runCatching {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                merge(PortalHistoryEvent.fromJson(obj))
            }
        }
    }
}

