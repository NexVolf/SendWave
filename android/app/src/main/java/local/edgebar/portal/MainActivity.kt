package local.edgebar.portal

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color
import androidx.core.view.WindowCompat

class MainActivity : ComponentActivity() {
    private lateinit var manager: PortalConnectionManager
    private val selectedTabState = androidx.compose.runtime.mutableStateOf(TAB_SETUP)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.getInsetsController(window, window.decorView)?.apply {
            isAppearanceLightStatusBars = true
            isAppearanceLightNavigationBars = true
        }
        manager = PortalConnectionManager.get(this)
        manager.checkForApkUpdate()
        PortalService.start(this)

        val paired = manager.currentConfig().isPaired
        selectedTabState.value = resolveTab(intent, defaultIfPaired = paired)

        setContent {
            MaterialTheme(
                colorScheme = lightColorScheme(
                    primary = Color(0xFF007AFF),
                    onPrimary = Color.White,
                    secondary = Color(0xFF5856D6),
                    background = Color(0xFFF2F2F7),
                    onBackground = Color(0xFF1C1C1E),
                    surface = Color.White,
                    onSurface = Color(0xFF1C1C1E),
                    surfaceVariant = Color(0xFFE5E5EA),
                    onSurfaceVariant = Color(0xFF6E6E73),
                    error = Color(0xFFFF3B30),
                    outline = Color(0xFFD1D1D6)
                )
            ) {
                EdgePortalMainScreen(
                    manager = manager,
                    selectedTab = selectedTabState.value,
                    onSelectTab = { selectedTabState.value = it }
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        selectedTabState.value = resolveTab(intent, defaultIfPaired = manager.currentConfig().isPaired)
    }

    override fun onResume() {
        super.onResume()
        PortalActivityTracker.onResume(this)
        manager.checkForApkUpdate()
        PortalService.start(this)
        DragPortalOverlayManager.activeInstance?.syncAttachment()
    }

    override fun onPause() {
        if (!isChangingConfigurations) {
            DragPortalOverlayManager.activeInstance?.endInAppDrag(dropped = false)
        }
        PortalActivityTracker.onPause(this)
        super.onPause()
    }

    override fun onStop() {
        DragPortalOverlayManager.activeInstance?.endInAppDrag(dropped = false)
        super.onStop()
    }

    private fun resolveTab(intent: Intent?, defaultIfPaired: Boolean): String {
        val explicit = intent?.getStringExtra(EXTRA_OPEN_TAB)
        if (explicit == TAB_GALLERY || explicit == TAB_MESH || explicit == TAB_DIAGNOSTICS || explicit == TAB_SETUP) {
            return explicit
        }
        return if (defaultIfPaired) TAB_GALLERY else TAB_SETUP
    }

    companion object {
        const val EXTRA_OPEN_TAB = "extra_open_tab"
        const val TAB_GALLERY = "gallery"
        const val TAB_MESH = "mesh"
        const val TAB_DIAGNOSTICS = "diagnostics"
        const val TAB_SETUP = "setup"
    }
}
