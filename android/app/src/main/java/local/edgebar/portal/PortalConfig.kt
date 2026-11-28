package local.edgebar.portal

import android.content.Context
import android.content.SharedPreferences
import android.os.Build

enum class PortalEdge(val wireValue: String, val label: String) {
    LEFT("left", "Left Edge"),
    RIGHT("right", "Right Edge"),
    TOP("top", "Top Edge");

    companion object {
        fun fromWire(value: String?): PortalEdge =
            entries.firstOrNull { it.wireValue == value } ?: LEFT
    }
}

data class PairedMacConfig(
    val host: String,
    val wsPort: Int,
    val httpPort: Int,
    val fingerprint: String,
    val deviceToken: String,
    val deviceId: String,
    val edge: PortalEdge
) {
    val isPaired: Boolean
        get() = host.isNotBlank() && wsPort > 0 && fingerprint.isNotBlank() && deviceToken.isNotBlank()
}

class PortalPreferences(context: Context) {
    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences("edgeportal_prefs", Context.MODE_PRIVATE)

    fun load(): PairedMacConfig = PairedMacConfig(
        host = prefs.getString(KEY_HOST, "") ?: "",
        wsPort = prefs.getInt(KEY_WS_PORT, 0),
        httpPort = prefs.getInt(KEY_HTTP_PORT, 0),
        fingerprint = prefs.getString(KEY_FP, "") ?: "",
        deviceToken = prefs.getString(KEY_TOKEN, "") ?: "",
        deviceId = prefs.getString(KEY_DEVICE_ID, "") ?: "",
        edge = PortalEdge.fromWire(prefs.getString(KEY_EDGE, PortalEdge.LEFT.wireValue))
    )

    fun savePairing(
        host: String,
        wsPort: Int,
        httpPort: Int,
        fingerprint: String,
        deviceToken: String,
        deviceId: String
    ) {
        prefs.edit()
            .putString(KEY_HOST, host)
            .putInt(KEY_WS_PORT, wsPort)
            .putInt(KEY_HTTP_PORT, httpPort)
            .putString(KEY_FP, fingerprint.lowercase())
            .putString(KEY_TOKEN, deviceToken)
            .putString(KEY_DEVICE_ID, deviceId)
            .apply()
    }

    fun updateEndpoints(host: String, wsPort: Int, httpPort: Int) {
        prefs.edit()
            .putString(KEY_HOST, host)
            .putInt(KEY_WS_PORT, wsPort)
            .putInt(KEY_HTTP_PORT, httpPort)
            .apply()
    }

    fun setPreferredEdge(edge: PortalEdge) {
        prefs.edit().putString(KEY_EDGE, edge.wireValue).apply()
    }

    fun clearPairing() {
        prefs.edit()
            .remove(KEY_HOST)
            .remove(KEY_WS_PORT)
            .remove(KEY_HTTP_PORT)
            .remove(KEY_FP)
            .remove(KEY_TOKEN)
            .remove(KEY_DEVICE_ID)
            .apply()
    }

    /** SHA-256 of the APK installed through the in-app updater, invalidated if app versionCode changes manually. */
    fun installedApkSha(): String {
        val recordedCode = prefs.getInt(KEY_INSTALLED_VERSION_CODE, -1)
        if (recordedCode != -1 && recordedCode != BuildConfig.VERSION_CODE) {
            prefs.edit()
                .remove(KEY_INSTALLED_APK_SHA)
                .putInt(KEY_INSTALLED_VERSION_CODE, BuildConfig.VERSION_CODE)
                .apply()
            return ""
        }
        return prefs.getString(KEY_INSTALLED_APK_SHA, "") ?: ""
    }

    fun setInstalledApkSha(sha: String) {
        prefs.edit()
            .putString(KEY_INSTALLED_APK_SHA, sha)
            .putInt(KEY_INSTALLED_VERSION_CODE, BuildConfig.VERSION_CODE)
            .apply()
    }

    fun deviceName(): String {
        val model = Build.MODEL?.trim().orEmpty()
        val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
        return if (model.startsWith(manufacturer, ignoreCase = true) || manufacturer.isEmpty()) {
            model.ifEmpty { "Android Phone" }
        } else {
            "$manufacturer $model"
        }
    }

    companion object {
        private const val KEY_HOST = "mac_host"
        private const val KEY_WS_PORT = "mac_ws_port"
        private const val KEY_HTTP_PORT = "mac_http_port"
        private const val KEY_FP = "mac_fingerprint"
        private const val KEY_TOKEN = "device_token"
        private const val KEY_DEVICE_ID = "device_id"
        private const val KEY_EDGE = "portal_edge"
        private const val KEY_INSTALLED_APK_SHA = "installed_apk_sha"
        private const val KEY_INSTALLED_VERSION_CODE = "installed_version_code"
    }
}

