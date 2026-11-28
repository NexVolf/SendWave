package local.edgebar.portal

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/**
 * Quick Settings tile (Path C fallback) that reflects EdgePortal link status and opens
 * Guaranteed Gallery Drag in a single tap from anywhere.
 */
class PortalTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        val manager = PortalConnectionManager.get(this)
        val state = manager.connectionState.value
        val edge = manager.preferredEdge.value

        qsTile?.let { tile ->
            tile.state = when (state) {
                is ConnectionState.Connected -> Tile.STATE_ACTIVE
                else -> Tile.STATE_INACTIVE
            }
            tile.label = "SendWave"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                tile.subtitle = when (state) {
                    is ConnectionState.Connected -> "${edge.label} edge ready"
                    is ConnectionState.Unpaired -> "Tap to pair"
                    else -> "Reconnecting…"
                }
            }
            tile.updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra(MainActivity.EXTRA_OPEN_TAB, MainActivity.TAB_GALLERY)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pi = PendingIntent.getActivity(
                this,
                401,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            startActivityAndCollapse(pi)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}

