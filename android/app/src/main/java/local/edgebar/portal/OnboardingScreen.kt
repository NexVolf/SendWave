package local.edgebar.portal

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BatteryChargingFull
import androidx.compose.material.icons.filled.CameraAlt
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material.icons.filled.QrCodeScanner
import androidx.compose.material.icons.filled.UploadFile
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.common.InputImage
import kotlinx.coroutines.launch
import java.util.concurrent.Executors

@Composable
fun OnboardingScreen(manager: PortalConnectionManager) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val scope = rememberCoroutineScope()

    val connectionState by manager.connectionState.collectAsState()
    val transferState by manager.transferState.collectAsState()
    val preferredEdge by manager.preferredEdge.collectAsState()

    var permissionEpoch by remember { mutableIntStateOf(0) }
    var showScanner by remember { mutableStateOf(false) }
    var showManualDialog by remember { mutableStateOf(false) }
    var statusMessage by remember { mutableStateOf<String?>(null) }

    // Refresh permission statuses whenever user returns from Android Settings.
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                permissionEpoch++
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val cameraLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        permissionEpoch++
        if (granted) showScanner = true
    }

    val notificationLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) {
        permissionEpoch++
    }

    val filePickerLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenMultipleDocuments()
    ) { uris ->
        if (uris.isNotEmpty()) {
            scope.launch {
                val res = manager.sendFiles(context, uris)
                statusMessage = res.fold(
                    onSuccess = { "Sent ${uris.size} file(s) to Mac!" },
                    onFailure = { it.message ?: "Send failed" }
                )
            }
        }
    }

    val hasCamera = remember(permissionEpoch) {
        ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
    }
    val hasOverlay = remember(permissionEpoch) { Settings.canDrawOverlays(context) }
    val hasNotifications = remember(permissionEpoch) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        } else true
    }
    val hasBatteryExemption = remember(permissionEpoch) {
        val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        pm?.isIgnoringBatteryOptimizations(context.packageName) ?: false
    }

    val onCameraSendTap = rememberCameraAutoSendLauncher(manager = manager) { statusMessage = it }

    Scaffold(containerColor = Color.Transparent) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(horizontal = 16.dp, vertical = 6.dp)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            ConnectionCard(
                state = connectionState,
                pairedConfig = manager.currentConfig(),
                preferredEdge = preferredEdge,
                onSelectEdge = { manager.setPreferredEdge(it) },
                onScanQr = {
                    if (hasCamera) {
                        showScanner = !showScanner
                    } else {
                        cameraLauncher.launch(Manifest.permission.CAMERA)
                    }
                },
                onManualPair = { showManualDialog = true },
                onCameraSend = onCameraSendTap,
                onSendFiles = { filePickerLauncher.launch(arrayOf("*/*")) },
                onUnpair = { manager.unpair() }
            )

            if (showScanner && hasCamera) {
                QrScannerCard(
                    onQrDetected = { raw ->
                        val parsed = PortalProtocol.parsePairingQr(raw)
                        if (parsed != null) {
                            showScanner = false
                            statusMessage = "Connecting to ${parsed.host}:${parsed.wsPort} — approve on Mac…"
                            scope.launch {
                                val res = manager.pairWithQr(parsed)
                                statusMessage = res.fold(
                                    onSuccess = { "Paired with Mac (${it.host})!" },
                                    onFailure = { it.message ?: "Pairing failed" }
                                )
                            }
                        } else {
                            statusMessage = "Point at SendWave's \"Pair Phone\" QR (not the APK download QR)"
                        }
                    },
                    onCancel = { showScanner = false }
                )
            }

            if (transferState.active || transferState.done || transferState.error != null) {
                Surface(
                    shape = RoundedCornerShape(22.dp),
                    color = if (transferState.error != null) Color(0xFFFFEFEF) else Color.White,
                    modifier = Modifier
                        .fillMaxWidth()
                        .border(
                            0.8.dp,
                            if (transferState.error != null) Color(0xFFFF3B30).copy(alpha = 0.35f) else Color(0xFFE5E5EA),
                            RoundedCornerShape(22.dp)
                        )
                ) {
                    Column(
                        modifier = Modifier.padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text(
                            text = when {
                                transferState.error != null -> "Transfer Error: ${transferState.error}"
                                transferState.done -> "Sent ${transferState.fileName}!"
                                else -> "Sending ${transferState.fileName} (${transferState.fileIndex}/${transferState.totalFiles})…"
                            },
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = FontWeight.SemiBold,
                            color = if (transferState.error != null) Color(0xFFB3261E) else Color(0xFF1C1C1E)
                        )
                        if (transferState.active) {
                            LinearProgressIndicator(
                                progress = { transferState.percent / 100f },
                                color = Color(0xFF007AFF),
                                trackColor = Color(0xFFE5E5EA),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(CircleShape)
                            )
                        }
                    }
                }
            }

            statusMessage?.let { msg ->
                Surface(
                    shape = RoundedCornerShape(18.dp),
                    color = Color(0xFFE9F2FF),
                    modifier = Modifier
                        .fillMaxWidth()
                        .border(0.8.dp, Color(0xFF007AFF).copy(alpha = 0.25f), RoundedCornerShape(18.dp))
                ) {
                    Text(
                        text = msg,
                        style = MaterialTheme.typography.bodySmall,
                        color = Color(0xFF0051B3),
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)
                    )
                }
            }

            PermissionsCard(
                hasOverlay = hasOverlay,
                hasNotifications = hasNotifications,
                hasBatteryExemption = hasBatteryExemption,
                hasCamera = hasCamera,
                onRequestOverlay = {
                    val intent = Intent(
                        Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:${context.packageName}")
                    )
                    context.startActivity(intent)
                },
                onRequestNotifications = {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        notificationLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                    }
                },
                onRequestBattery = {
                    val intent = Intent(
                        Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:${context.packageName}")
                    )
                    context.startActivity(intent)
                },
                onRequestCamera = {
                    cameraLauncher.launch(Manifest.permission.CAMERA)
                }
            )
            Spacer(Modifier.height(14.dp))
        }
    }

    if (showManualDialog) {
        ManualPairDialog(
            onDismiss = { showManualDialog = false },
            onPair = { payload ->
                showManualDialog = false
                statusMessage = "Connecting to ${payload.host}:${payload.wsPort} — approve on Mac…"
                scope.launch {
                    val res = manager.pairWithQr(payload)
                    statusMessage = res.fold(
                        onSuccess = { "Paired with Mac (${it.host})!" },
                        onFailure = { it.message ?: "Pairing failed" }
                    )
                }
            }
        )
    }
}

@Composable
private fun ConnectionCard(
    state: ConnectionState,
    pairedConfig: PairedMacConfig,
    preferredEdge: PortalEdge,
    onSelectEdge: (PortalEdge) -> Unit,
    onScanQr: () -> Unit,
    onManualPair: () -> Unit,
    onCameraSend: () -> Unit,
    onSendFiles: () -> Unit,
    onUnpair: () -> Unit
) {
    val isConnected = state is ConnectionState.Connected
    Surface(
        shape = RoundedCornerShape(24.dp),
        color = Color.White,
        shadowElevation = 1.dp,
        modifier = Modifier
            .fillMaxWidth()
            .border(0.8.dp, Color(0xFFE5E5EA), RoundedCornerShape(24.dp))
    ) {
        Column(
            modifier = Modifier.padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(42.dp)
                        .clip(CircleShape)
                        .background(
                            if (isConnected) Color(0xFF34C759).copy(alpha = 0.14f)
                            else Color(0xFF007AFF).copy(alpha = 0.12f)
                        )
                ) {
                    Icon(
                        imageVector = Icons.Default.Computer,
                        contentDescription = null,
                        tint = if (isConnected) Color(0xFF34C759) else Color(0xFF007AFF),
                        modifier = Modifier.size(21.dp)
                    )
                }
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = when (state) {
                            is ConnectionState.Connected -> "MacBook Connected"
                            is ConnectionState.Connecting -> "Connecting to Mac…"
                            is ConnectionState.WaitingMacApproval -> "Approve on Mac…"
                            is ConnectionState.Disconnected -> "Reconnecting to Mac…"
                            is ConnectionState.Unpaired -> "Pair Your Mac"
                            is ConnectionState.Error -> "Connection Error"
                        },
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.Bold,
                        color = Color(0xFF1C1C1E)
                    )
                    Text(
                        text = when (state) {
                            is ConnectionState.Connected -> "${state.host}:${state.port} · Ready to beam"
                            is ConnectionState.Disconnected -> pairedConfig.host
                            is ConnectionState.Error -> state.message
                            is ConnectionState.Unpaired -> "Scan QR in Mac SendWave → Portal"
                            else -> "Encrypted LAN Continuity"
                        },
                        style = MaterialTheme.typography.labelSmall,
                        color = if (isConnected) Color(0xFF28A745) else Color(0xFF6E6E73)
                    )
                }
            }

            // iOS segmented capsule track for edge selection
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
                            .clickable { onSelectEdge(edge) }
                            .padding(vertical = 8.dp)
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

            if (pairedConfig.isPaired) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        onClick = onCameraSend,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = Color(0xFF007AFF),
                            contentColor = Color.White
                        ),
                        modifier = Modifier.weight(1f)
                    ) {
                        Icon(Icons.Default.PhotoCamera, contentDescription = null, modifier = Modifier.size(17.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Camera", fontWeight = FontWeight.SemiBold)
                    }
                    Button(
                        onClick = onSendFiles,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = Color(0xFFE9F2FF),
                            contentColor = Color(0xFF007AFF)
                        ),
                        modifier = Modifier.weight(1f)
                    ) {
                        Icon(Icons.Default.UploadFile, contentDescription = null, modifier = Modifier.size(17.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Files", fontWeight = FontWeight.SemiBold)
                    }
                    OutlinedButton(
                        onClick = onUnpair,
                        shape = CircleShape,
                        border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFFFF3B30))
                    ) {
                        Text("Unpair")
                    }
                }
                Text(
                    text = "Tip: Long-press any photo in Photos tab, tap Camera to click & send, or Share → Send to Mac.",
                    style = MaterialTheme.typography.bodySmall,
                    color = Color(0xFF6E6E73)
                )
            } else {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        onClick = onScanQr,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = Color(0xFF007AFF),
                            contentColor = Color.White
                        ),
                        modifier = Modifier.weight(1f)
                    ) {
                        Icon(Icons.Default.QrCodeScanner, contentDescription = null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Scan Pairing QR", fontWeight = FontWeight.SemiBold)
                    }
                    OutlinedButton(
                        onClick = onManualPair,
                        shape = CircleShape,
                        border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFF007AFF))
                    ) {
                        Text("Manual")
                    }
                }
            }
        }
    }
}

@Composable
private fun QrScannerCard(
    onQrDetected: (String) -> Unit,
    onCancel: () -> Unit
) {
    val lifecycleOwner = LocalLifecycleOwner.current
    val scanner = remember { BarcodeScanning.getClient() }
    val executor = remember { Executors.newSingleThreadExecutor() }
    var handled by remember { mutableStateOf(false) }

    DisposableEffect(Unit) {
        onDispose {
            scanner.close()
            executor.shutdown()
        }
    }

    Surface(
        shape = RoundedCornerShape(24.dp),
        color = Color.White,
        modifier = Modifier
            .fillMaxWidth()
            .border(0.8.dp, Color(0xFFE5E5EA), RoundedCornerShape(24.dp))
    ) {
        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(
                "Point camera at SendWave Pair QR",
                style = MaterialTheme.typography.labelLarge,
                fontWeight = FontWeight.SemiBold,
                color = Color(0xFF1C1C1E)
            )
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(240.dp)
                    .clip(RoundedCornerShape(16.dp))
            ) {
                AndroidView(
                    modifier = Modifier.fillMaxSize(),
                    factory = { ctx ->
                        val previewView = PreviewView(ctx)
                        val future = ProcessCameraProvider.getInstance(ctx)
                        future.addListener({
                            val provider = future.get()
                            val preview = Preview.Builder().build().also {
                                it.surfaceProvider = previewView.surfaceProvider
                            }
                            val analysis = ImageAnalysis.Builder()
                                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                                .build()
                            analysis.setAnalyzer(executor) { imageProxy ->
                                processBarcodeFrame(imageProxy, scanner) { raw ->
                                    if (!handled) {
                                        handled = true
                                        onQrDetected(raw)
                                    }
                                }
                            }
                            runCatching {
                                provider.unbindAll()
                                provider.bindToLifecycle(
                                    lifecycleOwner,
                                    CameraSelector.DEFAULT_BACK_CAMERA,
                                    preview,
                                    analysis
                                )
                            }
                        }, ContextCompat.getMainExecutor(ctx))
                        previewView
                    }
                )
            }
            OutlinedButton(
                onClick = onCancel,
                shape = CircleShape,
                border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFF007AFF)),
                modifier = Modifier.align(Alignment.End)
            ) {
                Text("Close Scanner")
            }
        }
    }
}

@androidx.annotation.OptIn(androidx.camera.core.ExperimentalGetImage::class)
private fun processBarcodeFrame(
    imageProxy: ImageProxy,
    scanner: com.google.mlkit.vision.barcode.BarcodeScanner,
    onFound: (String) -> Unit
) {
    val mediaImage = imageProxy.image
    if (mediaImage == null) {
        imageProxy.close()
        return
    }
    val input = InputImage.fromMediaImage(mediaImage, imageProxy.imageInfo.rotationDegrees)
    scanner.process(input)
        .addOnSuccessListener { barcodes ->
            val raw = barcodes.firstOrNull()?.rawValue
            if (!raw.isNullOrBlank() && (raw.contains("sendwave") || raw.contains("edgeportal"))) {
                onFound(raw)
            }
        }
        .addOnCompleteListener {
            imageProxy.close()
        }
}

@Composable
private fun PermissionsCard(
    hasOverlay: Boolean,
    hasNotifications: Boolean,
    hasBatteryExemption: Boolean,
    hasCamera: Boolean,
    onRequestOverlay: () -> Unit,
    onRequestNotifications: () -> Unit,
    onRequestBattery: () -> Unit,
    onRequestCamera: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(24.dp),
        color = Color.White,
        modifier = Modifier
            .fillMaxWidth()
            .border(0.8.dp, Color(0xFFE5E5EA), RoundedCornerShape(24.dp))
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Text(
                text = "Permissions",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold,
                color = Color(0xFF1C1C1E),
                modifier = Modifier.padding(bottom = 10.dp)
            )

            PermissionRow("Camera (QR & Photo Send)", Icons.Default.CameraAlt, hasCamera, onRequestCamera)
            HorizontalDivider(color = Color(0xFFE5E5EA), thickness = 0.6.dp)
            PermissionRow("Notifications", Icons.Default.Notifications, hasNotifications, onRequestNotifications)
            HorizontalDivider(color = Color(0xFFE5E5EA), thickness = 0.6.dp)
            PermissionRow("Display Over Apps", Icons.Default.Layers, hasOverlay, onRequestOverlay)
            HorizontalDivider(color = Color(0xFFE5E5EA), thickness = 0.6.dp)
            PermissionRow("Unrestricted Battery", Icons.Default.BatteryChargingFull, hasBatteryExemption, onRequestBattery)
        }
    }
}

@Composable
private fun PermissionRow(title: String, icon: ImageVector, granted: Boolean, onAction: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            modifier = Modifier.weight(1f)
        ) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(32.dp)
                    .clip(CircleShape)
                    .background(if (granted) Color(0xFF34C759).copy(alpha = 0.14f) else Color(0xFFF2F2F7))
            ) {
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = if (granted) Color(0xFF34C759) else Color(0xFF6E6E73),
                    modifier = Modifier.size(16.dp)
                )
            }
            Text(title, style = MaterialTheme.typography.bodyMedium, color = Color(0xFF1C1C1E))
        }
        if (granted) {
            Icon(
                imageVector = Icons.Default.CheckCircle,
                contentDescription = "Enabled",
                tint = Color(0xFF34C759),
                modifier = Modifier.size(22.dp)
            )
        } else {
            Surface(
                shape = CircleShape,
                color = Color(0xFFE9F2FF),
                modifier = Modifier
                    .clip(CircleShape)
                    .clickable(onClick = onAction)
            ) {
                Text(
                    text = "Enable",
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = Color(0xFF007AFF),
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 6.dp)
                )
            }
        }
    }
}

@Composable
private fun ManualPairDialog(
    onDismiss: () -> Unit,
    onPair: (PairingQrPayload) -> Unit
) {
    var uriOrIp by remember { mutableStateOf("") }
    var wsPort by remember { mutableStateOf("") }
    var httpPort by remember { mutableStateOf("") }
    var secret by remember { mutableStateOf("") }
    var fingerprint by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = Color.White,
        titleContentColor = Color(0xFF1C1C1E),
        textContentColor = Color(0xFF1C1C1E),
        title = { Text("Pair with Mac", fontWeight = FontWeight.Bold) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = uriOrIp,
                    onValueChange = { value ->
                        uriOrIp = value
                        PortalProtocol.parsePairingQr(value)?.let { parsed ->
                            uriOrIp = parsed.host
                            wsPort = parsed.wsPort.toString()
                            httpPort = parsed.httpPort.toString()
                            secret = parsed.secret
                            fingerprint = parsed.fingerprint
                        }
                    },
                    label = { Text("Paste sendwave:// URI or Mac IP") },
                    singleLine = true
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(
                        value = wsPort,
                        onValueChange = { wsPort = it },
                        label = { Text("WS Port") },
                        modifier = Modifier.weight(1f),
                        singleLine = true
                    )
                    OutlinedTextField(
                        value = httpPort,
                        onValueChange = { httpPort = it },
                        label = { Text("HTTPS Port") },
                        modifier = Modifier.weight(1f),
                        singleLine = true
                    )
                }
                OutlinedTextField(
                    value = secret,
                    onValueChange = { secret = it },
                    label = { Text("Secret or 6-digit PIN") },
                    singleLine = true
                )
                OutlinedTextField(
                    value = fingerprint,
                    onValueChange = { fingerprint = it },
                    label = { Text("SHA-256 Fingerprint") },
                    singleLine = true
                )
            }
        },
        confirmButton = {
            Button(
                onClick = {
                    val direct = PortalProtocol.parsePairingQr(uriOrIp)
                    val payload = direct ?: PairingQrPayload(
                        host = uriOrIp.trim(),
                        wsPort = wsPort.toIntOrNull() ?: 0,
                        httpPort = httpPort.toIntOrNull() ?: 0,
                        secret = secret.trim(),
                        fingerprint = fingerprint.trim().lowercase()
                    )
                    if (payload.host.isNotBlank() && payload.wsPort > 0 && payload.secret.isNotBlank()) {
                        onPair(payload)
                    }
                },
                shape = CircleShape,
                colors = ButtonDefaults.buttonColors(
                    containerColor = Color(0xFF007AFF),
                    contentColor = Color.White
                )
            ) {
                Text("Pair", fontWeight = FontWeight.SemiBold)
            }
        },
        dismissButton = {
            OutlinedButton(
                onClick = onDismiss,
                shape = CircleShape,
                border = BorderStroke(1.dp, Color(0xFFD1D1D6)),
                colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFF6E6E73))
            ) {
                Text("Cancel")
            }
        }
    )
}
