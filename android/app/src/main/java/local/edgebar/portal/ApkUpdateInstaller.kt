package local.edgebar.portal

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import java.io.File

/**
 * Streams a verified update APK into Android's PackageInstaller session so updates begin
 * installing immediately upon reaching 100% download without relying on external FileProvider URIs.
 */
object ApkUpdateInstaller {
    const val ACTION_INSTALL_STATUS = "local.edgebar.portal.ACTION_INSTALL_STATUS"

    fun commitSession(context: Context, apkFile: File): Result<Unit> = runCatching {
        require(apkFile.isFile && apkFile.length() > 0L) {
            "Downloaded APK file is missing or empty"
        }

        val appContext = context.applicationContext
        val installer = appContext.packageManager.packageInstaller

        // Abort any stale sessions left behind by interrupted updates.
        runCatching {
            installer.mySessions.forEach { info ->
                runCatching { installer.abandonSession(info.sessionId) }
            }
        }

        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(appContext.packageName)
            setSize(apkFile.length())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                setPackageSource(PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                setRequestUpdateOwnership(true)
            }
        }

        val sessionId = installer.createSession(params)
        val session = installer.openSession(sessionId)
        try {
            session.openWrite("EdgePortal.apk", 0L, apkFile.length()).use { out ->
                apkFile.inputStream().use { input ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val read = input.read(buffer)
                        if (read <= 0) break
                        out.write(buffer, 0, read)
                    }
                }
                session.fsync(out)
            }

            // Explicit PendingIntent required with FLAG_MUTABLE on Android 14+ (API 34+).
            val callbackIntent = Intent(appContext, ApkInstallReceiver::class.java).apply {
                action = ACTION_INSTALL_STATUS
            }
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
            val statusIntent = PendingIntent.getBroadcast(appContext, sessionId, callbackIntent, flags)
            session.commit(statusIntent.intentSender)
        } catch (t: Throwable) {
            runCatching { session.abandon() }
            throw t
        } finally {
            runCatching { session.close() }
        }
    }
}

class ApkInstallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
        val manager = PortalConnectionManager.get(context)

        when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                val confirmIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_INTENT)
                }
                if (confirmIntent != null) {
                    PortalLog.i("PackageInstaller requesting user confirmation")
                    manager.deliverInstallConfirmation(context, confirmIntent)
                } else {
                    manager.reportUpdateError("System installer did not return a confirmation dialog")
                }
            }

            PackageInstaller.STATUS_SUCCESS -> {
                PortalLog.i("PackageInstaller STATUS_SUCCESS")
                manager.markUpdateInstalled()
            }

            PackageInstaller.STATUS_FAILURE_ABORTED -> {
                PortalLog.i("PackageInstaller aborted by user")
                manager.onInstallCancelled()
            }

            else -> {
                val detail = message?.takeIf { it.isNotBlank() } ?: "Install failed (code $status)"
                PortalLog.e("PackageInstaller failed status=$status detail=$detail")
                manager.reportUpdateError(detail, keepDownloadedApk = true)
            }
        }
    }
}

