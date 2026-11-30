package local.edgebar.portal

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.MediaStore
import android.util.LruCache
import android.util.Size
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material.icons.filled.SystemUpdate
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import kotlin.math.PI
import kotlin.math.max
import kotlin.math.min

data class GalleryMediaItem(
    val id: Long,
    val uri: Uri,
    val name: String,
    val mime: String,
    val sizeBytes: Long,
    val isVideo: Boolean
)

/**
 * Top-level Android home shell switching cleanly between Portal Gallery (Guaranteed Mode),
 * Diagnostics (drag logs + watchdog recovery simulator), and Setup & Pair.
 */
@Composable
fun EdgePortalMainScreen(
    manager: PortalConnectionManager,
    selectedTab: String,
    onSelectTab: (String) -> Unit
) {
    val connectionState by manager.connectionState.collectAsState()
    val apkUpdate by manager.apkUpdate.collectAsState()
    val permissionLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        manager.refreshInstallPermission()
    }
    Surface(
        modifier = Modifier.fillMaxSize(),
        color = Color(0xFFF2F2F7)
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding()
        ) {
            if (apkUpdate.available || apkUpdate.downloading || apkUpdate.installing || apkUpdate.readyToInstall ||
                apkUpdate.needInstallPermission || apkUpdate.error != null
            ) {
                ApkUpdateBanner(
                    state = apkUpdate,
                    onDownload = { manager.downloadApkUpdate() },
                    onCheck = { manager.checkForApkUpdate() },
                    onInstall = { manager.installDownloadedApk() },
                    onOpenLink = { manager.openApkDownloadLink() },
                    onGrantPermission = {
                        runCatching {
                            permissionLauncher.launch(manager.installPermissionIntent())
                        }.onFailure { err ->
                            manager.reportUpdateError(err.message ?: "Unable to open install permission settings")
                        }
                    }
                )
            }

            // iOS Light Segmented Pill Navigation Track
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 10.dp)
                    .clip(CircleShape)
                    .background(Color(0xFFE5E5EA))
                    .padding(3.5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                listOf(
                    MainActivity.TAB_GALLERY to "Photos",
                    MainActivity.TAB_MESH to "Mesh",
                    MainActivity.TAB_DIAGNOSTICS to "Studio",
                    MainActivity.TAB_SETUP to "Connect"
                ).forEach { (tabId, label) ->
                    val selected = selectedTab == tabId
                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier
                            .weight(1f)
                            .clip(CircleShape)
                            .background(if (selected) Color.White else Color.Transparent)
                            .then(
                                if (selected) {
                                    Modifier.border(0.6.dp, Color.Black.copy(alpha = 0.06f), CircleShape)
                                } else Modifier
                            )
                            .clickable { onSelectTab(tabId) }
                            .padding(vertical = 9.dp, horizontal = 6.dp)
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.Center
                        ) {
                            if (tabId == MainActivity.TAB_GALLERY) {
                                Box(
                                    modifier = Modifier
                                        .size(7.dp)
                                        .clip(CircleShape)
                                        .background(
                                            if (connectionState is ConnectionState.Connected) {
                                                Color(0xFF34C759)
                                            } else {
                                                Color(0xFFFF9500)
                                            }
                                        )
                                )
                                Spacer(modifier = Modifier.width(6.dp))
                            }
                            Text(
                                text = label,
                                style = MaterialTheme.typography.labelMedium,
                                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                                color = if (selected) Color(0xFF1C1C1E) else Color(0xFF6E6E73),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                }
            }

            Box(modifier = Modifier.weight(1f)) {
                when (selectedTab) {
                    MainActivity.TAB_GALLERY -> GalleryDragScreen(manager = manager)
                    MainActivity.TAB_MESH -> MeshDevicesAndHistoryScreen(manager = manager)
                    MainActivity.TAB_DIAGNOSTICS -> PortalDiagnosticsScreen()
                    else -> OnboardingScreen(manager = manager)
                }
            }
        }
    }
}

/** Sleek iOS Light Dynamic Pill banner shown as soon as Mac hosts a newer APK. */
@Composable
private fun ApkUpdateBanner(
    state: ApkUpdateState,
    onDownload: () -> Unit,
    onCheck: () -> Unit,
    onInstall: () -> Unit,
    onOpenLink: () -> Unit,
    onGrantPermission: () -> Unit
) {
    val sizeMbText = state.info?.sizeBytes?.takeIf { it > 0 }?.let {
        " · ${"%.1f".format(it / (1024f * 1024f))} MB"
    } ?: ""

    Surface(
        shape = RoundedCornerShape(22.dp),
        color = Color.White,
        shadowElevation = 2.dp,
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 4.dp)
            .border(
                width = 1.dp,
                brush = Brush.linearGradient(
                    listOf(
                        Color(0xFF007AFF).copy(alpha = 0.35f),
                        Color(0xFFAF52DE).copy(alpha = 0.30f),
                        Color(0xFFFF2D55).copy(alpha = 0.25f)
                    )
                ),
                shape = RoundedCornerShape(22.dp)
            )
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier.fillMaxWidth()
            ) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(34.dp)
                        .clip(CircleShape)
                        .background(Color(0xFF007AFF).copy(alpha = 0.12f))
                ) {
                    Icon(
                        imageVector = Icons.Default.SystemUpdate,
                        contentDescription = null,
                        tint = Color(0xFF007AFF),
                        modifier = Modifier.size(18.dp)
                    )
                }
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = when {
                            state.downloading -> "Updating SendWave… ${state.progress}%"
                            state.installing -> "Auto-Installing v${state.info?.versionName ?: ""}…"
                            state.needInstallPermission -> "Allow App Installs"
                            state.readyToInstall -> "Ready to Install"
                            state.error != null -> "Update Failed"
                            else -> "New version available"
                        },
                        style = MaterialTheme.typography.labelLarge,
                        fontWeight = FontWeight.Bold,
                        color = Color(0xFF1C1C1E),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                    Text(
                        text = when {
                            state.error != null -> state.error
                            state.downloading -> "Downloading verified package$sizeMbText"
                            state.installing -> "Preparing system package installer…"
                            state.needInstallPermission -> "Enable once in Settings to auto-install"
                            state.readyToInstall -> "Tap Install to apply update"
                            else -> "v${state.info?.appVersion ?: state.info?.versionName ?: "New"} is ready on Mac$sizeMbText"
                        },
                        style = MaterialTheme.typography.labelSmall,
                        color = if (state.error != null) Color(0xFFFF3B30) else Color(0xFF6E6E73),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                }

                when {
                    state.downloading || state.installing -> Unit
                    state.needInstallPermission -> Button(
                        onClick = onGrantPermission,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White),
                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 7.dp)
                    ) { Text("Allow", style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold) }
                    state.readyToInstall -> Button(
                        onClick = onInstall,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF34C759), contentColor = Color.White),
                        contentPadding = PaddingValues(horizontal = 15.dp, vertical = 7.dp)
                    ) { Text("Install", style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.Bold) }
                    state.error != null -> Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Button(
                            onClick = onDownload,
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White),
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 7.dp)
                        ) { Text("Retry", style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold) }
                        OutlinedButton(
                            onClick = onCheck,
                            shape = CircleShape,
                            border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                            colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFF007AFF)),
                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 7.dp)
                        ) { Text("Check", style = MaterialTheme.typography.labelMedium) }
                    }
                    else -> Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                        TextButton(onClick = onOpenLink) {
                            Text("Open link", style = MaterialTheme.typography.labelMedium)
                        }
                        Button(
                            onClick = onDownload,
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = Color(0xFF007AFF),
                                contentColor = Color.White
                            ),
                            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 7.dp)
                        ) {
                            Text("Update App", style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.Bold)
                        }
                    }
                }
            }

            if (state.downloading) {
                LinearProgressIndicator(
                    progress = { state.progress / 100f },
                    color = Color(0xFF007AFF),
                    trackColor = Color(0xFFE5E5EA),
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(4.dp)
                        .clip(CircleShape)
                )
            } else if (state.installing) {
                LinearProgressIndicator(
                    color = Color(0xFF34C759),
                    trackColor = Color(0xFFE5E5EA),
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(4.dp)
                        .clip(CircleShape)
                )
            }
        }
    }
}

/**
 * Path B ("Guaranteed Mode"): Paged MediaStore grid backed by a bounded LruCache so scrolling
 * thousands of photos never exhausts memory. Long-press drives the exact same AGSL / spring
 * portal experience cleanly via either the non-touchable window overlay or in-window fallback.
 */
@Composable
fun GalleryDragScreen(
    manager: PortalConnectionManager,
    modifier: Modifier = Modifier
) {
    val context = LocalContext.current
    val view = LocalView.current
    val densityPx = LocalDensity.current.density
    val scope = rememberCoroutineScope()

    val connectionState by manager.connectionState.collectAsState()
    val transferState by manager.transferState.collectAsState()
    val preferredEdge by manager.preferredEdge.collectAsState()

    var hasMediaPermission by remember { mutableStateOf(checkMediaPermission(context)) }
    var mediaItems by remember { mutableStateOf<List<GalleryMediaItem>>(emptyList()) }
    var hasMorePages by remember { mutableStateOf(true) }
    var loadingPage by remember { mutableStateOf(false) }
    var statusBanner by remember { mutableStateOf<String?>(null) }

    // Bounded bitmap & Base64 caches (replaces unbounded map; populated purely on Dispatchers.IO).
    val thumbnailCache = remember { LruCache<Long, Bitmap>(64) }
    val thumbBase64Cache = remember { LruCache<Long, String>(64) }
    var thumbnailEpoch by remember { mutableIntStateOf(0) }

    // Shared renderer + springs for in-window fallback when SYSTEM_ALERT_WINDOW isn't granted yet.
    val renderer = remember { PortalRingShaderRenderer() }
    val motionPolicy = remember { PortalMotionPolicy.read(context) }
    var usingWindowOverlay by remember { mutableStateOf(false) }
    var localDragging by remember { mutableStateOf(false) }
    var localGhost by remember { mutableStateOf<DragGhostItem?>(null) }
    var localPointerX by remember { mutableFloatStateOf(-1f) }
    var localPointerY by remember { mutableFloatStateOf(-1f) }
    var localProgress by remember { mutableFloatStateOf(0f) }
    var localAnchor by remember { mutableFloatStateOf(0.5f) }
    var localCrossedThreshold by remember { mutableStateOf(false) }
    var localPhaseStartMs by remember { mutableLongStateOf(0L) }
    var rootSizeW by remember { mutableFloatStateOf(1f) }
    var rootSizeH by remember { mutableFloatStateOf(1f) }
    var rootWinX by remember { mutableFloatStateOf(0f) }
    var rootWinY by remember { mutableFloatStateOf(0f) }
    var frameTick by remember { mutableLongStateOf(0L) }
    var localAnimating by remember { mutableStateOf(false) }

    val dimSpring = remember { PortalResponseSpring(response = 0.17f, dampingRatio = 0.96f) }
    val ringSpring = remember { PortalResponseSpring(response = PortalSpec.OPENING_RESPONSE, dampingRatio = PortalSpec.OPENING_DAMPING) }
    val glowSpring = remember { PortalResponseSpring(response = 0.24f, dampingRatio = 0.92f) }
    val anticipationSpring = remember { PortalResponseSpring(response = 0.14f, dampingRatio = 0.82f) }
    val cardScaleSpring = remember { PortalResponseSpring(response = 0.22f, dampingRatio = 0.68f, initialValue = 1f) }
    val ghostXSpring = remember { PortalResponseSpring(response = 0.08f, dampingRatio = 1.0f) }
    val ghostYSpring = remember { PortalResponseSpring(response = 0.08f, dampingRatio = 1.0f) }
    val commitSpring = remember { PortalResponseSpring(response = 0.30f, dampingRatio = 0.82f) }
    val flashSpring = remember { PortalResponseSpring(response = 0.14f, dampingRatio = 0.80f) }
    val checkSpring = remember { PortalResponseSpring(response = 0.24f, dampingRatio = 0.88f) }

    var localDim by remember { mutableFloatStateOf(0f) }
    var localRing by remember { mutableFloatStateOf(0f) }
    var localGlow by remember { mutableFloatStateOf(0f) }
    var localAnt by remember { mutableFloatStateOf(0f) }
    var localCardScale by remember { mutableFloatStateOf(1f) }
    var localGhostX by remember { mutableFloatStateOf(-1f) }
    var localGhostY by remember { mutableFloatStateOf(-1f) }
    var localCommit by remember { mutableFloatStateOf(0f) }
    var localFlash by remember { mutableFloatStateOf(0f) }
    var localCheck by remember { mutableFloatStateOf(0f) }

    val mediaPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        hasMediaPermission = checkMediaPermission(context)
    }

    val filePickerLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenMultipleDocuments()
    ) { uris ->
        if (uris.isNotEmpty()) {
            scope.launch {
                val primaryId = manager.currentConfig().deviceId
                val extra = manager.mesh.selectedTargetIds.value.filter { it != primaryId }
                if (extra.isNotEmpty()) {
                    manager.mesh.sendToTargets(uris, extra, preferredEdge)
                }
                val res = manager.sendFiles(context, uris)
                statusBanner = if (res.isSuccess) {
                    "Sent ${uris.size} file(s)!"
                } else {
                    res.exceptionOrNull()?.message ?: "Transfer failed"
                }
            }
        }
    }

    val onCameraSendTap = rememberCameraAutoSendLauncher(manager = manager) { statusBanner = it }

    fun loadNextPage(reset: Boolean = false) {
        if (loadingPage || (!reset && !hasMorePages)) return
        loadingPage = true
        scope.launch {
            val offset = if (reset) 0 else mediaItems.size
            val page = loadMediaPage(context, offset = offset, limit = 45)
            mediaItems = if (reset) page else (mediaItems + page).distinctBy { it.id }
            hasMorePages = page.size >= 45
            loadingPage = false
        }
    }

    LaunchedEffect(hasMediaPermission) {
        if (hasMediaPermission) {
            loadNextPage(reset = true)
        }
    }

    LaunchedEffect(localDragging, localAnimating) {
        while (localDragging || localAnimating) {
            val nowMs = SystemClock.uptimeMillis()
            localDim = dimSpring.step(nowMs)
            localRing = ringSpring.step(nowMs)
            localGlow = glowSpring.step(nowMs)
            localAnt = anticipationSpring.step(nowMs)
            localCardScale = cardScaleSpring.step(nowMs)
            localGhostX = ghostXSpring.step(nowMs)
            localGhostY = ghostYSpring.step(nowMs)
            localCommit = commitSpring.step(nowMs)
            localFlash = flashSpring.step(nowMs)
            localCheck = checkSpring.step(nowMs)
            frameTick = nowMs

            if (!localDragging && dimSpring.isSettled && dimSpring.target == 0f && localDim <= 0.004f && localRing <= 0.004f) {
                localGhost = null
                localAnimating = false
                break
            }
            kotlinx.coroutines.delay(16L)
        }
    }

    val overlaySession = DragPortalOverlayManager.activeInstance?.uiState?.collectAsState()?.value
    val isDragBackdropBlurred = motionPolicy.animate && !motionPolicy.batterySaver && (
        localDragging || localAnimating ||
            overlaySession?.phase == PortalPhase.DRAGGING ||
            overlaySession?.phase == PortalPhase.ANTICIPATION ||
            overlaySession?.phase == PortalPhase.COMMITTING
        )
    val backdropBlurRadius by animateDpAsState(
        targetValue = if (isDragBackdropBlurred && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) 18.dp else 0.dp,
        animationSpec = spring(dampingRatio = 0.92f, stiffness = 420f),
        label = "portalBackdropBlur"
    )

    Box(
        modifier = modifier
            .fillMaxSize()
            .onGloballyPositioned { coords ->
                rootSizeW = max(1f, coords.size.width.toFloat())
                rootSizeH = max(1f, coords.size.height.toFloat())
                val pos = coords.positionInWindow()
                rootWinX = pos.x
                rootWinY = pos.y
            }
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .then(if (backdropBlurRadius > 0.2.dp) Modifier.blur(backdropBlurRadius) else Modifier)
                .padding(horizontal = 16.dp, vertical = 6.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            // iOS Light AirDrop / Continuity header card
            Surface(
                shape = RoundedCornerShape(24.dp),
                color = Color.White,
                shadowElevation = 1.dp,
                modifier = Modifier
                    .fillMaxWidth()
                    .border(0.8.dp, Color(0xFFE5E5EA), RoundedCornerShape(24.dp))
            ) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier
                                .size(34.dp)
                                .clip(CircleShape)
                                .background(
                                    if (connectionState is ConnectionState.Connected) Color(0xFF34C759).copy(alpha = 0.14f)
                                    else Color(0xFFFF9500).copy(alpha = 0.14f)
                                )
                        ) {
                            Icon(
                                imageVector = Icons.Default.Computer,
                                contentDescription = null,
                                tint = if (connectionState is ConnectionState.Connected) Color(0xFF34C759) else Color(0xFFFF9500),
                                modifier = Modifier.size(18.dp)
                            )
                        }
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = "Long-press & glide toward ${preferredEdge.label.lowercase()}",
                                style = MaterialTheme.typography.labelLarge,
                                fontWeight = FontWeight.SemiBold,
                                color = Color(0xFF1C1C1E),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Text(
                                text = when (val st = connectionState) {
                                    is ConnectionState.Connected -> "MacBook Ready (${st.host})"
                                    is ConnectionState.Connecting -> "Connecting to Mac…"
                                    is ConnectionState.Unpaired -> "Pair in Connect tab first"
                                    else -> "Reconnecting to Mac…"
                                },
                                style = MaterialTheme.typography.labelSmall,
                                color = if (connectionState is ConnectionState.Connected) Color(0xFF28A745) else Color(0xFFE67E00)
                            )
                        }
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Button(
                            onClick = { onCameraSendTap() },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = Color(0xFF007AFF),
                                contentColor = Color.White
                            ),
                            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 9.dp),
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(
                                imageVector = Icons.Default.PhotoCamera,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp)
                            )
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(
                                "Camera & Send",
                                style = MaterialTheme.typography.labelMedium,
                                fontWeight = FontWeight.SemiBold,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        Button(
                            onClick = { filePickerLauncher.launch(arrayOf("*/*")) },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = Color(0xFFE9F2FF),
                                contentColor = Color(0xFF007AFF)
                            ),
                            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 9.dp)
                        ) {
                            Icon(
                                imageVector = Icons.Default.Add,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp)
                            )
                            Spacer(modifier = Modifier.width(4.dp))
                            Text(
                                "Files",
                                style = MaterialTheme.typography.labelMedium,
                                fontWeight = FontWeight.SemiBold
                            )
                        }
                    }

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(CircleShape)
                            .background(Color(0xFFE5E5EA))
                            .padding(3.dp),
                        horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        PortalEdge.entries.forEach { edge ->
                            val selected = preferredEdge == edge
                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(CircleShape)
                                    .background(if (selected) Color.White else Color.Transparent)
                                    .clickable { manager.setPreferredEdge(edge) }
                                    .padding(vertical = 7.dp)
                            ) {
                                Text(
                                    text = edge.label,
                                    style = MaterialTheme.typography.labelSmall,
                                    fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                                    color = if (selected) Color(0xFF1C1C1E) else Color(0xFF6E6E73)
                                )
                            }
                        }
                    }

                    GlassDevicePickerStrip(mesh = manager.mesh)
                }
            }

            if (transferState.active || transferState.error != null || statusBanner != null) {
                Surface(
                    shape = RoundedCornerShape(18.dp),
                    color = if (transferState.error != null) Color(0xFFFFEFEF) else Color.White,
                    modifier = Modifier
                        .fillMaxWidth()
                        .border(
                            0.8.dp,
                            if (transferState.error != null) Color(0xFFFF3B30).copy(alpha = 0.35f) else Color(0xFFE5E5EA),
                            RoundedCornerShape(18.dp)
                        )
                ) {
                    Column(modifier = Modifier.padding(12.dp)) {
                        Text(
                            text = transferState.error
                                ?: statusBanner
                                ?: "Sending ${transferState.fileName} (${transferState.percent}%)",
                            style = MaterialTheme.typography.bodySmall,
                            fontWeight = FontWeight.Medium,
                            color = if (transferState.error != null) Color(0xFFB3261E) else Color(0xFF1C1C1E),
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                        if (transferState.active) {
                            Spacer(modifier = Modifier.height(6.dp))
                            LinearProgressIndicator(
                                progress = { transferState.percent / 100f },
                                color = Color(0xFF007AFF),
                                trackColor = Color(0xFFE5E5EA),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .height(4.dp)
                                    .clip(CircleShape)
                            )
                        }
                    }
                }
            }

            if (!hasMediaPermission) {
                Surface(
                    shape = RoundedCornerShape(22.dp),
                    color = Color.White,
                    modifier = Modifier
                        .fillMaxWidth()
                        .border(0.8.dp, Color(0xFFE5E5EA), RoundedCornerShape(22.dp))
                ) {
                    Column(
                        modifier = Modifier.padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Text(
                            text = "Grant Photos & Video Access",
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = Color(0xFF1C1C1E)
                        )
                        Text(
                            text = "Or use 'Camera & Send' or 'Files' above to beam any photo, PDF, ZIP, or APK immediately.",
                            style = MaterialTheme.typography.bodySmall,
                            color = Color(0xFF6E6E73)
                        )
                        Button(
                            onClick = { mediaPermissionLauncher.launch(requiredMediaPermissions()) },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White)
                        ) {
                            Text("Allow Photos Access", fontWeight = FontWeight.SemiBold)
                        }
                    }
                }
            } else if (mediaItems.isEmpty() && !loadingPage) {
                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    Text("No recent photos or videos found", color = Color(0xFF6E6E73))
                }
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Fixed(3),
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                    contentPadding = PaddingValues(bottom = 20.dp),
                    modifier = Modifier.fillMaxSize()
                ) {
                    items(mediaItems, key = { it.id }) { item ->
                        LaunchedEffect(item.id) {
                            if (thumbnailCache.get(item.id) == null) {
                                val pair = withContext(Dispatchers.IO) {
                                    val bmp = loadMediaThumbnail(context, item.uri)
                                    val b64 = bmp?.let { PortalRingShaderRenderer.encodeBitmapBase64(it) }
                                    bmp to b64
                                }
                                pair.first?.let { thumbnailCache.put(item.id, it) }
                                pair.second?.let { thumbBase64Cache.put(item.id, it) }
                                if (pair.first != null) thumbnailEpoch++
                            }
                        }

                        var tileWindowX by remember { mutableFloatStateOf(0f) }
                        var tileWindowY by remember { mutableFloatStateOf(0f) }

                        Box(
                            modifier = Modifier
                                .aspectRatio(1f)
                                .clip(RoundedCornerShape(14.dp))
                                .background(Color(0xFFE5E5EA))
                                .border(0.75.dp, Color(0xFFD1D1D6), RoundedCornerShape(14.dp))
                                .onGloballyPositioned { coords ->
                                    val pos = coords.positionInWindow()
                                    tileWindowX = pos.x
                                    tileWindowY = pos.y
                                }
                                .pointerInput(item.id, preferredEdge) {
                                    val viewLoc = IntArray(2)
                                    detectDragGesturesAfterLongPress(
                                        onDragStart = { offset ->
                                            view.getLocationOnScreen(viewLoc)
                                            val rawX = viewLoc[0] + tileWindowX + offset.x
                                            val rawY = viewLoc[1] + tileWindowY + offset.y
                                            val dragId = UUID.randomUUID().toString()
                                            val bmp = thumbnailCache.get(item.id)
                                            val preEncodedThumb = thumbBase64Cache.get(item.id)
                                            val ghost = DragGhostItem(
                                                id = dragId,
                                                title = item.name,
                                                mime = item.mime,
                                                sizeBytes = item.sizeBytes,
                                                uris = listOf(item.uri),
                                                thumbnail = bmp,
                                                thumbnailBase64 = preEncodedThumb
                                            )

                                            val overlay = DragPortalOverlayManager.activeInstance
                                            if (overlay != null && overlay.isAttached) {
                                                usingWindowOverlay = true
                                                overlay.beginInAppDrag(ghost, rawX, rawY)
                                            } else {
                                                usingWindowOverlay = false
                                                localDragging = true
                                                localAnimating = true
                                                localGhost = ghost
                                                localCrossedThreshold = false
                                                localPhaseStartMs = SystemClock.uptimeMillis()
                                                localPointerX = (tileWindowX + offset.x) - rootWinX
                                                localPointerY = (tileWindowY + offset.y) - rootWinY
                                                ghostXSpring.snap(localPointerX)
                                                ghostYSpring.snap(localPointerY)
                                                val (p, anchor) = computeProximity(preferredEdge, localPointerX, localPointerY, rootSizeW, rootSizeH, densityPx)
                                                localProgress = p
                                                localAnchor = anchor
                                                dimSpring.retarget(PortalSpec.DIM_TARGET_ALPHA, 0.17f, 0.96f)
                                                cardScaleSpring.snap(0.94f)
                                                cardScaleSpring.retarget(PortalSpec.PICKUP_LIFT_SCALE, 0.22f, 0.62f)
                                                ringSpring.snap(PortalSpec.OPENING_START_SCALE)
                                                ringSpring.retarget(1f, PortalSpec.OPENING_RESPONSE, PortalSpec.OPENING_DAMPING)
                                                glowSpring.retarget(1f, 0.24f, 0.92f)
                                                PortalHaptics.perform(view, context, PortalHapticCue.PICKUP)

                                                manager.beginLiveDrag(
                                                    dragId = dragId,
                                                    name = item.name,
                                                    size = item.sizeBytes,
                                                    mime = item.mime,
                                                    thumbnailBase64 = preEncodedThumb,
                                                    edge = preferredEdge,
                                                    normalizedY = anchor.toDouble()
                                                )
                                            }
                                        },
                                        onDrag = { change, dragAmount ->
                                            change.consume()
                                            if (usingWindowOverlay) {
                                                val rawX = viewLoc[0] + tileWindowX + change.position.x
                                                val rawY = viewLoc[1] + tileWindowY + change.position.y
                                                DragPortalOverlayManager.activeInstance?.moveInAppDrag(rawX, rawY)
                                            } else if (localDragging) {
                                                localPointerX += dragAmount.x
                                                localPointerY += dragAmount.y
                                                ghostXSpring.retarget(localPointerX, 0.075f, 1.0f)
                                                ghostYSpring.retarget(localPointerY, 0.075f, 1.0f)
                                                val (p, anchor) = computeProximity(preferredEdge, localPointerX, localPointerY, rootSizeW, rootSizeH, densityPx)
                                                localProgress = p
                                                localAnchor = anchor
                                                if (!localCrossedThreshold && p >= 0.68f) {
                                                    localCrossedThreshold = true
                                                    PortalHaptics.perform(view, context, PortalHapticCue.THRESHOLD_TICK)
                                                } else if (localCrossedThreshold && p < 0.54f) {
                                                    localCrossedThreshold = false
                                                }
                                                localGhost?.id?.let { id ->
                                                    manager.sendLiveDragMove(id, p.toDouble(), anchor.toDouble())
                                                }
                                            }
                                        },
                                        onDragEnd = {
                                            if (usingWindowOverlay) {
                                                DragPortalOverlayManager.activeInstance?.endInAppDrag(dropped = true)
                                            } else if (localDragging) {
                                                val ghost = localGhost
                                                val accepted = (localProgress >= 0.58f || localCrossedThreshold) &&
                                                    ghost != null && ghost.uris.isNotEmpty()
                                                localDragging = false
                                                if (accepted) {
                                                    requireNotNull(ghost)
                                                    PortalHaptics.perform(view, context, PortalHapticCue.COMMIT_CLICK)
                                                    commitSpring.retarget(1f, 0.24f, 0.86f)
                                                    checkSpring.snap(0f)
                                                    checkSpring.retarget(1f, 0.22f, 0.88f)
                                                    flashSpring.snap(1f)
                                                    flashSpring.retarget(0f, 0.28f, 0.90f)
                                                    ringSpring.retarget(0f, 0.26f, 0.88f)
                                                    glowSpring.retarget(0f, 0.28f, 0.90f)
                                                    dimSpring.retarget(0f, 0.34f, 0.94f)
                                                    scope.launch {
                                                        val primaryId = manager.currentConfig().deviceId
                                                        val extra = manager.mesh.selectedTargetIds.value.filter { it != primaryId }
                                                        if (extra.isNotEmpty()) {
                                                            manager.mesh.sendToTargets(ghost.uris, extra, preferredEdge)
                                                        }
                                                        val res = manager.completeLiveDragDrop(context, ghost.id, ghost.uris)
                                                        statusBanner = res.exceptionOrNull()?.message ?: "Sent ${ghost.title}!"
                                                    }
                                                } else {
                                                    ghost?.id?.let { manager.cancelLiveDrag(it) }
                                                    ringSpring.retarget(0f, 0.30f, 0.88f)
                                                    glowSpring.retarget(0f, 0.28f, 0.92f)
                                                    dimSpring.retarget(0f, 0.48f, 0.94f)
                                                }
                                            }
                                        },
                                        onDragCancel = {
                                            if (usingWindowOverlay) {
                                                DragPortalOverlayManager.activeInstance?.endInAppDrag(dropped = false)
                                            } else if (localDragging) {
                                                localDragging = false
                                                localGhost?.id?.let { manager.cancelLiveDrag(it) }
                                                ringSpring.retarget(0f, 0.30f, 0.88f)
                                                glowSpring.retarget(0f, 0.28f, 0.92f)
                                                dimSpring.retarget(0f, 0.48f, 0.94f)
                                            }
                                        }
                                    )
                                }
                        ) {
                            @Suppress("UNUSED_EXPRESSION")
                            thumbnailEpoch
                            val bmp = thumbnailCache.get(item.id)
                            if (bmp != null) {
                                Image(
                                    bitmap = bmp.asImageBitmap(),
                                    contentDescription = item.name,
                                    contentScale = ContentScale.Crop,
                                    modifier = Modifier.fillMaxSize()
                                )
                            } else {
                                Text(
                                    text = if (item.isVideo) "VID" else "IMG",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = Color(0xFF6E6E73),
                                    modifier = Modifier.align(Alignment.Center)
                                )
                            }
                            if (item.isVideo) {
                                Surface(
                                    color = Color.Black.copy(alpha = 0.65f),
                                    shape = CircleShape,
                                    modifier = Modifier
                                        .align(Alignment.BottomEnd)
                                        .padding(4.dp)
                                ) {
                                    Text(
                                        text = "VIDEO",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = Color.White,
                                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp)
                                    )
                                }
                            }
                        }
                    }

                    if (hasMorePages) {
                        item(span = { GridItemSpan(3) }) {
                            LaunchedEffect(mediaItems.size) {
                                loadNextPage(reset = false)
                            }
                            OutlinedButton(
                                onClick = { loadNextPage(reset = false) },
                                shape = CircleShape,
                                border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                                colors = ButtonDefaults.outlinedButtonColors(
                                    containerColor = Color.White,
                                    contentColor = Color(0xFF007AFF)
                                ),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(vertical = 8.dp)
                            ) {
                                Text(if (loadingPage) "Loading media…" else "Load More Photos & Videos", fontWeight = FontWeight.SemiBold)
                            }
                        }
                    }
                }
            }
        }

        // In-window fallback canvas when overlay permission isn't granted yet
        if (!usingWindowOverlay && (localDragging || localAnimating)) {
            @Suppress("UNUSED_EXPRESSION")
            frameTick
            Canvas(modifier = Modifier.fillMaxSize()) {
                val elapsedSec = (SystemClock.uptimeMillis() - localPhaseStartMs) / 1000f
                val gradAngle = elapsedSec * ((2f * PI.toFloat()) / PortalSpec.ROTATION_PERIOD_SEC)
                renderer.drawActivePortal(
                    canvas = drawContext.canvas.nativeCanvas,
                    width = size.width,
                    height = size.height,
                    density = density,
                    edge = preferredEdge,
                    dimFraction = localDim,
                    ringScale = localRing,
                    glowAlpha = localGlow,
                    anticipationAmount = localAnt,
                    portalProgress = localProgress,
                    commitProgress = localCommit,
                    successFlash = localFlash,
                    checkmarkProgress = localCheck,
                    normalizedAnchor = localAnchor,
                    ghostX = localGhostX,
                    ghostY = localGhostY,
                    cardScale = localCardScale,
                    gradientAngleRad = gradAngle,
                    specularAngleRad = elapsedSec * 1.65f,
                    motionPolicy = motionPolicy,
                    ghostItem = localGhost,
                    inDropZone = localCrossedThreshold || localProgress >= 0.62f,
                    animMode = manager.mesh.effectiveMode.value,
                    fileCount = max(1, localGhost?.uris?.size ?: 1)
                )
            }
        }
    }
}

/**
 * Diagnostics & Stuck-State Recovery Screen: inspects last global DragEvent, MIME filters,
 * teardown/watchdog counters, app compatibility list, and lets you trigger stuck states safely
 * to verify the watchdog tears down any overlay automatically.
 */
@Composable
fun PortalDiagnosticsScreen() {
    val diag by PortalDiagnostics.ui.collectAsState()
    val overlayState = DragPortalOverlayManager.activeInstance?.uiState?.collectAsState()?.value
    val rendererBackend = remember {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) "API ${Build.VERSION.SDK_INT}: AGSL RuntimeShader (edge-only) + HWC Blur"
        else "API ${Build.VERSION.SDK_INT}: Canvas Fallback (preallocated gradients)"
    }
    val fmt = remember { SimpleDateFormat("HH:mm:ss", Locale.US) }

    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 6.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
        contentPadding = PaddingValues(bottom = 24.dp)
    ) {
        item {
            PortalAnimationStudioCard(manager = PortalConnectionManager.get(LocalContext.current))
        }

        item {
            Card(
                shape = RoundedCornerShape(22.dp),
                colors = CardDefaults.cardColors(containerColor = Color.White),
                border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
            ) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("Live Overlay & Drag Diagnostics", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = Color(0xFF1C1C1E))
                    Text("Renderer: $rendererBackend", style = MaterialTheme.typography.bodySmall, color = Color(0xFF007AFF))
                    Text("Overlay Phase: ${overlayState?.phase ?: diag.state} · Attached: ${DragPortalOverlayManager.activeInstance?.isAttached == true}", style = MaterialTheme.typography.bodySmall, color = Color(0xFF1C1C1E))
                    Text(
                        "Last DragEvent: ${diag.lastDragAction} (${if (diag.lastDragAtMs > 0) fmt.format(Date(diag.lastDragAtMs)) else "none"})",
                        style = MaterialTheme.typography.bodySmall,
                        color = Color(0xFF6E6E73)
                    )
                    Text("MIME Types: ${diag.lastMimeTypes.joinToString(", ").ifEmpty { "<none yet>" }}", style = MaterialTheme.typography.bodySmall, color = Color(0xFF6E6E73))
                    Text("Source Package: ${diag.lastSourceHint}", style = MaterialTheme.typography.bodySmall, color = Color(0xFF6E6E73))
                    diag.lastIgnoredReason?.let {
                        Text("Ignored Reason: $it", style = MaterialTheme.typography.bodySmall, color = Color(0xFFFF3B30))
                    }
                    Text(
                        "Teardowns: ${diag.teardownCount} (last: ${diag.lastTeardownReason}) · Watchdog Recoveries: ${diag.watchdogRecoveries}",
                        style = MaterialTheme.typography.bodySmall,
                        color = Color(0xFF28A745)
                    )
                }
            }
        }

        item {
            Card(
                shape = RoundedCornerShape(22.dp),
                colors = CardDefaults.cardColors(containerColor = Color.White),
                border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
            ) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Watchdog & Freeze Recovery Lab", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = Color(0xFF1C1C1E))
                    Text(
                        "Simulates stuck phases and proves the 1 Hz watchdog tears down the overlay without leaving touches blocked.",
                        style = MaterialTheme.typography.bodySmall,
                        color = Color(0xFF6E6E73)
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        OutlinedButton(
                            onClick = { DragPortalOverlayManager.activeInstance?.debugForceStuck(PortalPhase.DRAGGING, 7_600L) },
                            shape = CircleShape,
                            border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                            colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFF007AFF)),
                            modifier = Modifier.weight(1f)
                        ) { Text("Stuck Drag (8s)", style = MaterialTheme.typography.labelSmall) }
                        OutlinedButton(
                            onClick = { DragPortalOverlayManager.activeInstance?.debugForceStuck(PortalPhase.COMMITTING, 450L) },
                            shape = CircleShape,
                            border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                            colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFF007AFF)),
                            modifier = Modifier.weight(1f)
                        ) { Text("Stuck Commit", style = MaterialTheme.typography.labelSmall) }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        OutlinedButton(
                            onClick = { DragPortalOverlayManager.activeInstance?.debugForceStuck(PortalPhase.SUCCESS, 2_800L) },
                            shape = CircleShape,
                            border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                            colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFF007AFF)),
                            modifier = Modifier.weight(1f)
                        ) { Text("Stuck Success", style = MaterialTheme.typography.labelSmall) }
                        Button(
                            onClick = { DragPortalOverlayManager.activeInstance?.teardownPortal("manual_diagnostics_reset") },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = Color(0xFFFF3B30), contentColor = Color.White),
                            modifier = Modifier.weight(1f)
                        ) { Text("Reset Portal", style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold) }
                    }
                }
            }
        }

        item {
            Card(
                shape = RoundedCornerShape(22.dp),
                colors = CardDefaults.cardColors(containerColor = Color.White),
                border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
            ) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("App Global Drag Support (Honest Status)", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = Color(0xFF1C1C1E))
                    Text("• Files by Google / Samsung My Files / Chrome: Emit DRAG_FLAG_GLOBAL (Path A overlay works; background URI read still depends on source DRAG_FLAG_GLOBAL_URI_READ).", style = MaterialTheme.typography.bodySmall, color = Color(0xFF1C1C1E))
                    Text("• Google Photos: Does NOT emit global OS drag events from its main grid. Use Portal Gallery or Share → Send to Mac.", style = MaterialTheme.typography.bodySmall, color = Color(0xFFE67E00))
                    Text("• Samsung Gallery & Xiaomi/Oppo/Vivo OEM galleries: Most OEM galleries only emit global drag in split-screen/multi-window or block cross-app drops without AccessibilityService.", style = MaterialTheme.typography.bodySmall, color = Color(0xFFE67E00))
                }
            }
        }

        item {
            Text("Event Log (adb logcat -s SendWave)", style = MaterialTheme.typography.labelLarge, color = Color(0xFF007AFF))
        }

        items(diag.events.asReversed()) { ev ->
            Surface(
                color = Color.White,
                shape = RoundedCornerShape(12.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .border(0.75.dp, Color(0xFFE5E5EA), RoundedCornerShape(12.dp))
            ) {
                Text(
                    text = "${fmt.format(Date(ev.atMs))} [${ev.kind}] ${ev.detail}",
                    fontFamily = FontFamily.Monospace,
                    style = MaterialTheme.typography.labelSmall,
                    color = Color(0xFF1C1C1E),
                    modifier = Modifier.padding(9.dp)
                )
            }
        }
    }
}

/**
 * Launches the system camera, saves a JPEG into app cache via FileProvider, and immediately beams
 * the captured photo to the paired Mac before cleaning up the temporary file.
 */
@Composable
internal fun rememberCameraAutoSendLauncher(
    manager: PortalConnectionManager,
    onStatus: (String) -> Unit
): () -> Unit {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var pendingFile by remember { mutableStateOf<File?>(null) }
    var pendingUri by remember { mutableStateOf<Uri?>(null) }

    val takePictureLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.TakePicture()
    ) { saved ->
        val capturedUri = pendingUri
        val capturedFile = pendingFile
        if (saved && capturedUri != null) {
            onStatus("Photo captured — sending to Mac…")
            scope.launch {
                try {
                    val primaryId = manager.currentConfig().deviceId
                    val extra = manager.mesh.selectedTargetIds.value.filter { it != primaryId }
                    if (extra.isNotEmpty()) {
                        manager.mesh.sendToTargets(listOf(capturedUri), extra, manager.preferredEdge.value)
                    }
                    val res = manager.sendFiles(context, listOf(capturedUri))
                    onStatus(
                        if (res.isSuccess) "Camera photo sent!"
                        else res.exceptionOrNull()?.message ?: "Camera upload failed"
                    )
                } finally {
                    capturedFile?.delete()
                    pendingUri = null
                    pendingFile = null
                }
            }
        } else {
            capturedFile?.delete()
            pendingUri = null
            pendingFile = null
        }
    }

    fun launchCapture() {
        runCatching {
            val camDir = File(context.cacheDir, "camera").apply { mkdirs() }
            val outFile = File(camDir, "IMG_${System.currentTimeMillis()}.jpg")
            val photoUri = FileProvider.getUriForFile(
                context,
                "${context.packageName}.fileprovider",
                outFile
            )
            pendingFile = outFile
            pendingUri = photoUri
            takePictureLauncher.launch(photoUri)
        }.onFailure { err ->
            pendingFile?.delete()
            pendingUri = null
            pendingFile = null
            onStatus(err.message ?: "Unable to open camera")
        }
    }

    val cameraPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) launchCapture() else onStatus("Enable Camera permission to click & send photos.")
    }

    return {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            launchCapture()
        } else {
            cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
        }
    }
}

private fun computeProximity(
    edge: PortalEdge,
    px: Float,
    py: Float,
    w: Float,
    h: Float,
    density: Float
): Pair<Float, Float> {
    val band = max(180f * density, min(w, h) * 0.44f)
    val dist = when (edge) {
        PortalEdge.LEFT -> px.coerceAtLeast(0f)
        PortalEdge.RIGHT -> (w - px).coerceAtLeast(0f)
        PortalEdge.TOP -> py.coerceAtLeast(0f)
    }
    val progress = (1f - (dist / band)).coerceIn(0f, 1f)
    val anchor = when (edge) {
        PortalEdge.LEFT, PortalEdge.RIGHT -> (py / max(1f, h)).coerceIn(0.08f, 0.92f)
        PortalEdge.TOP -> (px / max(1f, w)).coerceIn(0.08f, 0.92f)
    }
    return progress to anchor
}

private fun requiredMediaPermissions(): Array<String> =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
    } else {
        arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
    }

fun checkMediaPermission(context: Context): Boolean =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        ContextCompat.checkSelfPermission(context, Manifest.permission.READ_MEDIA_IMAGES) ==
            PackageManager.PERMISSION_GRANTED
    } else {
        ContextCompat.checkSelfPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE) ==
            PackageManager.PERMISSION_GRANTED
    }

private suspend fun loadMediaPage(context: Context, offset: Int, limit: Int): List<GalleryMediaItem> = withContext(Dispatchers.IO) {
    val result = ArrayList<GalleryMediaItem>(limit)
    val collection = MediaStore.Files.getContentUri("external")
    val projection = arrayOf(
        MediaStore.Files.FileColumns._ID,
        MediaStore.Files.FileColumns.MEDIA_TYPE,
        MediaStore.Files.FileColumns.DISPLAY_NAME,
        MediaStore.Files.FileColumns.MIME_TYPE,
        MediaStore.Files.FileColumns.SIZE
    )
    val selection = "${MediaStore.Files.FileColumns.MEDIA_TYPE}=? OR ${MediaStore.Files.FileColumns.MEDIA_TYPE}=?"
    val selectionArgs = arrayOf(
        MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString(),
        MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString()
    )

    runCatching {
        val cursor = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val queryArgs = Bundle().apply {
                putString(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION, selection)
                putStringArray(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, selectionArgs)
                putStringArray(
                    android.content.ContentResolver.QUERY_ARG_SORT_COLUMNS,
                    arrayOf(MediaStore.Files.FileColumns.DATE_ADDED)
                )
                putInt(
                    android.content.ContentResolver.QUERY_ARG_SORT_DIRECTION,
                    android.content.ContentResolver.QUERY_SORT_DIRECTION_DESCENDING
                )
                putInt(android.content.ContentResolver.QUERY_ARG_LIMIT, limit)
                putInt(android.content.ContentResolver.QUERY_ARG_OFFSET, offset)
            }
            context.contentResolver.query(collection, projection, queryArgs, null)
        } else {
            val sortOrder = "${MediaStore.Files.FileColumns.DATE_ADDED} DESC"
            context.contentResolver.query(collection, projection, selection, selectionArgs, sortOrder)
        }
        cursor?.use { c ->
            val idIdx = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns._ID)
            val typeIdx = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns.MEDIA_TYPE)
            val nameIdx = c.getColumnIndex(MediaStore.Files.FileColumns.DISPLAY_NAME)
            val mimeIdx = c.getColumnIndex(MediaStore.Files.FileColumns.MIME_TYPE)
            val sizeIdx = c.getColumnIndex(MediaStore.Files.FileColumns.SIZE)

            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R && offset > 0) {
                if (!c.moveToPosition(offset - 1)) return@use
            }

            while (c.moveToNext() && result.size < limit) {
                val id = c.getLong(idIdx)
                val mediaType = c.getInt(typeIdx)
                val isVideo = mediaType == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
                val baseUri = if (isVideo) {
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                } else {
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                }
                val uri = ContentUris.withAppendedId(baseUri, id)
                val name = if (nameIdx >= 0) c.getString(nameIdx) ?: "media_$id" else "media_$id"
                val mime = if (mimeIdx >= 0) c.getString(mimeIdx) else null
                val resolvedMime = mime ?: if (isVideo) "video/mp4" else "image/jpeg"
                val size = if (sizeIdx >= 0) max(0L, c.getLong(sizeIdx)) else 0L
                result.add(GalleryMediaItem(id, uri, name, resolvedMime, size, isVideo))
            }
        }
    }
    result
}

private fun loadMediaThumbnail(context: Context, uri: Uri): Bitmap? = runCatching {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        context.contentResolver.loadThumbnail(uri, Size(240, 240), null)
    } else {
        @Suppress("DEPRECATION")
        val id = ContentUris.parseId(uri)
        val mime = context.contentResolver.getType(uri).orEmpty()
        @Suppress("DEPRECATION")
        if (mime.startsWith("video/")) {
            MediaStore.Video.Thumbnails.getThumbnail(
                context.contentResolver,
                id,
                MediaStore.Video.Thumbnails.MINI_KIND,
                null
            )
        } else {
            MediaStore.Images.Thumbnails.getThumbnail(
                context.contentResolver,
                id,
                MediaStore.Images.Thumbnails.MINI_KIND,
                null
            )
        }
    }
}.getOrNull()
