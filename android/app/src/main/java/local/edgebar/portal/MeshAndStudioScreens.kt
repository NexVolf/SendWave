package local.edgebar.portal

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.Devices
import androidx.compose.material.icons.filled.PhoneAndroid
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Compact multi-select Glass Device Picker Strip rendered at share time or above the Photos grid.
 */
@Composable
fun GlassDevicePickerStrip(
    mesh: PortalMeshCoordinator,
    modifier: Modifier = Modifier
) {
    val peers by mesh.trustedPeers.collectAsState()
    val selectedIds by mesh.selectedTargetIds.collectAsState()
    if (peers.isEmpty()) return

    val onlineCount = peers.count { it.status != PortalPeerStatus.OFFLINE }
    Row(
        modifier = modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Surface(
            shape = CircleShape,
            color = Color(0xFFE9F2FF),
            border = BorderStroke(0.8.dp, Color(0xFF007AFF).copy(alpha = 0.28f)),
            modifier = Modifier.clickable { mesh.selectAllOnline() }
        ) {
            Text(
                text = "Online ($onlineCount)",
                style = MaterialTheme.typography.labelSmall,
                fontWeight = FontWeight.SemiBold,
                color = Color(0xFF007AFF),
                modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp)
            )
        }

        peers.forEach { peer ->
            val selected = selectedIds.contains(peer.deviceId)
            val statusColor = when (peer.status) {
                PortalPeerStatus.ONLINE -> Color(0xFF34C759)
                PortalPeerStatus.BUSY -> Color(0xFFFF9500)
                PortalPeerStatus.OFFLINE -> Color(0xFF8E8E93)
            }
            Surface(
                shape = CircleShape,
                color = if (selected) Color(0xFF007AFF) else Color.White,
                border = BorderStroke(0.8.dp, if (selected) Color(0xFF007AFF) else Color(0xFFD1D1D6)),
                modifier = Modifier.clickable { mesh.toggleTargetSelection(peer.deviceId) }
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(if (selected) Color.White else statusColor)
                    )
                    Text(
                        text = peer.name + (peer.batteryPct?.let { " · $it%" } ?: ""),
                        style = MaterialTheme.typography.labelSmall,
                        fontWeight = FontWeight.SemiBold,
                        color = if (selected) Color.White else Color(0xFF1C1C1E),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }
        }
    }
}

/**
 * Mesh Devices, Multi-Target Share Fan-Out, Arrangement, Trust Groups, & Replicated LWW History Screen.
 */
@Composable
fun MeshDevicesAndHistoryScreen(manager: PortalConnectionManager) {
    val context = LocalContext.current
    val mesh = manager.mesh
    val peers by mesh.trustedPeers.collectAsState()
    val selectedIds by mesh.selectedTargetIds.collectAsState()
    val batches by mesh.activeBatches.collectAsState()
    val history by mesh.historyEvents.collectAsState()
    val trustIntros by mesh.pendingTrustIntros.collectAsState()
    val incomingOffer by mesh.pendingIncomingOffer.collectAsState()
    val offlineQueue by mesh.offlineQueue.collectAsState()
    val queueOffline by mesh.queueOfflineEnabled.collectAsState()
    val clipboardEnabled by mesh.clipboardShareEnabled.collectAsState()
    val requestedMode by mesh.requestedMode.collectAsState()
    val effectiveMode by mesh.effectiveMode.collectAsState()
    val lastSas by mesh.lastSasDigits.collectAsState()

    var deviceNameDraft by remember { mutableStateOf(mesh.localIdentity.name) }
    var renamingPeerId by remember { mutableStateOf<String?>(null) }
    var renamingDraft by remember { mutableStateOf("") }
    var clipboardSnippet by remember { mutableStateOf("") }
    val fmt = remember { SimpleDateFormat("HH:mm:ss", Locale.US) }

    val multiFilePicker = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenMultipleDocuments()
    ) { uris ->
        if (uris.isNotEmpty()) {
            val clip = if (clipboardEnabled && clipboardSnippet.isNotBlank()) clipboardSnippet else null
            mesh.sendToTargets(uris = uris, clipboardText = clip)
        }
    }

    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 6.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
        contentPadding = PaddingValues(bottom = 28.dp)
    ) {
        incomingOffer?.let { offerUi ->
            item {
                Card(
                    shape = RoundedCornerShape(22.dp),
                    colors = CardDefaults.cardColors(containerColor = Color(0xFFEAF6FF)),
                    border = BorderStroke(1.dp, Color(0xFF007AFF).copy(alpha = 0.4f))
                ) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            text = "Incoming Share from ${offerUi.senderName}",
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.Bold,
                            color = Color(0xFF1C1C1E)
                        )
                        val totalMb = offerUi.offer.files.sumOf { it.size } / (1024f * 1024f)
                        Text(
                            text = "${offerUi.offer.files.size} file(s) · ${"%.2f".format(totalMb)} MB",
                            style = MaterialTheme.typography.bodySmall,
                            color = Color(0xFF6E6E73)
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(
                                onClick = { mesh.resolvePendingIncomingOffer(offerUi.offer.transferId, true) },
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White)
                            ) { Text("Accept") }
                            OutlinedButton(
                                onClick = { mesh.resolvePendingIncomingOffer(offerUi.offer.transferId, false) },
                                shape = CircleShape
                            ) { Text("Decline") }
                        }
                    }
                }
            }
        }

        if (trustIntros.isNotEmpty()) {
            item {
                val item = trustIntros.first()
                Card(
                    shape = RoundedCornerShape(22.dp),
                    colors = CardDefaults.cardColors(containerColor = Color(0xFFF6EEFF)),
                    border = BorderStroke(1.dp, Color(0xFFAF52DE).copy(alpha = 0.45f))
                ) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            text = "Trust Introduction: ${item.intro.candidateName}",
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.Bold,
                            color = Color(0xFF1C1C1E)
                        )
                        Text(
                            text = "Introduced by ${item.intro.introducedByName} · Verify mutual SAS: ${item.sasDigits}",
                            style = MaterialTheme.typography.bodySmall,
                            color = Color(0xFF6E6E73)
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(
                                onClick = { mesh.resolveTrustIntro(item.intro.candidateId, true) },
                                shape = CircleShape,
                                colors = ButtonDefaults.buttonColors(containerColor = Color(0xFFAF52DE), contentColor = Color.White)
                            ) { Text("Trust Device") }
                            OutlinedButton(
                                onClick = { mesh.resolveTrustIntro(item.intro.candidateId, false) },
                                shape = CircleShape
                            ) { Text("Ignore") }
                        }
                    }
                }
            }
        }

        // Identity + Share-time Fan-out actions
        item {
            Card(
                shape = RoundedCornerShape(22.dp),
                colors = CardDefaults.cardColors(containerColor = Color.White),
                border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
            ) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text("This Device & Portal Mode", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = Color(0xFF1C1C1E))
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(
                            value = deviceNameDraft,
                            onValueChange = { deviceNameDraft = it },
                            label = { Text("Device Name") },
                            singleLine = true,
                            modifier = Modifier.weight(1f)
                        )
                        Button(
                            onClick = { mesh.updateDeviceName(deviceNameDraft) },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White)
                        ) { Text("Save") }
                    }
                    lastSas?.let { sas ->
                        Text("Last SAS Verified: $sas", style = MaterialTheme.typography.labelSmall, fontFamily = FontFamily.Monospace, color = Color(0xFF007AFF))
                    }
                    Text(
                        text = "NSD Listen TLS :${mesh.peerServer.listeningPort.takeIf { it > 0 } ?: "starting…"} · Mode: ${effectiveMode.label}",
                        style = MaterialTheme.typography.labelSmall,
                        color = Color(0xFF6E6E73)
                    )

                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
                        PortalAnimMode.entries.forEach { mode ->
                            val selected = requestedMode == mode
                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(CircleShape)
                                    .background(if (selected) Color(0xFF007AFF) else Color(0xFFF2F2F7))
                                    .clickable { mesh.setRequestedMode(mode) }
                                    .padding(vertical = 8.dp, horizontal = 4.dp)
                            ) {
                                Text(
                                    text = mode.label,
                                    style = MaterialTheme.typography.labelSmall,
                                    fontWeight = FontWeight.SemiBold,
                                    color = if (selected) Color.White else Color(0xFF1C1C1E),
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis
                                )
                            }
                        }
                    }

                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Queue offline targets", style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
                        Switch(checked = queueOffline, onCheckedChange = { mesh.setQueueOfflineEnabled(it) })
                    }
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Share clipboard text (off by default)", style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
                        Switch(checked = clipboardEnabled, onCheckedChange = { mesh.setClipboardShareEnabled(it) })
                    }
                    if (clipboardEnabled) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedTextField(
                                value = clipboardSnippet,
                                onValueChange = { clipboardSnippet = it },
                                label = { Text("Note or leave blank for clipboard") },
                                singleLine = true,
                                modifier = Modifier.weight(1f)
                            )
                            Button(
                                onClick = {
                                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                    val text = clipboardSnippet.ifBlank { cm?.primaryClip?.getItemAt(0)?.text?.toString().orEmpty() }
                                    if (text.isNotBlank()) mesh.sendToTargets(emptyList(), clipboardText = text)
                                },
                                enabled = selectedIds.isNotEmpty(),
                                shape = CircleShape
                            ) { Text("Note") }
                        }
                    }

                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            onClick = { multiFilePicker.launch(arrayOf("*/*")) },
                            enabled = selectedIds.isNotEmpty(),
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White),
                            modifier = Modifier.weight(1f)
                        ) {
                            Icon(Icons.AutoMirrored.Filled.Send, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Send to ${selectedIds.size} Selected", fontWeight = FontWeight.SemiBold, maxLines = 1)
                        }
                        OutlinedButton(onClick = { mesh.selectAllOnline() }, shape = CircleShape) { Text("All Online") }
                    }
                }
            }
        }

        // Trusted Mesh Device Cards
        item {
            Card(
                shape = RoundedCornerShape(22.dp),
                colors = CardDefaults.cardColors(containerColor = Color.White),
                border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
            ) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        Text("Trusted Devices (${peers.size})", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
                        if (offlineQueue.isNotEmpty()) {
                            Text("${offlineQueue.size} queued", style = MaterialTheme.typography.labelSmall, color = Color(0xFFFF9500))
                        }
                    }
                    if (peers.isEmpty()) {
                        Text("No trusted peers yet. Pair via QR in the Connect tab.", style = MaterialTheme.typography.bodySmall, color = Color(0xFF6E6E73))
                    } else {
                        peers.forEach { peer ->
                            val selected = selectedIds.contains(peer.deviceId)
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(16.dp))
                                    .background(if (selected) Color(0xFFE9F2FF) else Color(0xFFF8F8FA))
                                    .border(0.8.dp, if (selected) Color(0xFF007AFF) else Color(0xFFE5E5EA), RoundedCornerShape(16.dp))
                                    .clickable { mesh.toggleTargetSelection(peer.deviceId) }
                                    .padding(10.dp),
                                verticalArrangement = Arrangement.spacedBy(6.dp)
                            ) {
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Icon(
                                        imageVector = when (peer.platform) {
                                            PortalPlatform.ANDROID -> Icons.Default.PhoneAndroid
                                            PortalPlatform.WINDOWS -> Icons.Default.Devices
                                            PortalPlatform.MAC -> Icons.Default.Computer
                                        },
                                        contentDescription = null,
                                        tint = Color(0xFF007AFF),
                                        modifier = Modifier.size(18.dp)
                                    )
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(peer.name, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold)
                                        Text(
                                            "${peer.platform.wireValue.uppercase()} · ${peer.status.wireValue} · Edge ${peer.arrangement.edge.label} #${peer.arrangement.slotOrder + 1}" +
                                                (peer.batteryPct?.let { " · $it%" } ?: ""),
                                            style = MaterialTheme.typography.labelSmall,
                                            color = Color(0xFF6E6E73)
                                        )
                                    }
                                }

                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    Text("Auto-accept", style = MaterialTheme.typography.labelSmall, modifier = Modifier.weight(1f))
                                    Switch(checked = peer.autoAccept, onCheckedChange = { mesh.setPeerAutoAccept(peer.deviceId, it) })
                                }

                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    PortalEdge.entries.forEach { e ->
                                        val isE = peer.arrangement.edge == e
                                        OutlinedButton(
                                            onClick = { mesh.setPeerArrangement(peer.deviceId, e, peer.arrangement.slotOrder) },
                                            shape = CircleShape,
                                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                                            colors = if (isE) ButtonDefaults.outlinedButtonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White) else ButtonDefaults.outlinedButtonColors()
                                        ) { Text(e.label, style = MaterialTheme.typography.labelSmall) }
                                    }
                                    Spacer(Modifier.weight(1f))
                                    if (renamingPeerId == peer.deviceId) {
                                        OutlinedButton(onClick = { mesh.renamePeer(peer.deviceId, renamingDraft); renamingPeerId = null }, shape = CircleShape) {
                                            Text("Save", style = MaterialTheme.typography.labelSmall)
                                        }
                                    } else {
                                        OutlinedButton(onClick = { renamingPeerId = peer.deviceId; renamingDraft = peer.name }, shape = CircleShape) {
                                            Text("Rename", style = MaterialTheme.typography.labelSmall)
                                        }
                                    }
                                    OutlinedButton(onClick = { mesh.revokePeer(peer.deviceId) }, shape = CircleShape) {
                                        Text("Revoke", style = MaterialTheme.typography.labelSmall, color = Color(0xFFFF3B30))
                                    }
                                }
                                if (renamingPeerId == peer.deviceId) {
                                    OutlinedTextField(
                                        value = renamingDraft,
                                        onValueChange = { renamingDraft = it },
                                        label = { Text("New name") },
                                        singleLine = true,
                                        modifier = Modifier.fillMaxWidth()
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        // Fan-out active batches
        if (batches.isNotEmpty()) {
            item {
                Card(
                    shape = RoundedCornerShape(22.dp),
                    colors = CardDefaults.cardColors(containerColor = Color.White),
                    border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
                ) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text("Multi-Target Fan-Out", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold)
                        batches.take(4).forEach { batch ->
                            Text("${batch.fileSummary} (${batch.overallPercent}%)", style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold)
                            LinearProgressIndicator(progress = { batch.overallPercent / 100f }, modifier = Modifier.fillMaxWidth())
                            batch.targets.forEach { tp ->
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Text(tp.targetName, style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
                                    Text(tp.error ?: tp.state, style = MaterialTheme.typography.labelSmall, color = if (tp.state == "failed") Color(0xFFFF3B30) else Color(0xFF6E6E73))
                                    Text("${tp.percent}%", style = MaterialTheme.typography.labelSmall, fontFamily = FontFamily.Monospace)
                                    if (tp.state == "failed" && tp.retryable) {
                                        OutlinedButton(onClick = { mesh.retryBatchTarget(batch.id, tp.targetId) }, shape = CircleShape) {
                                            Text("Retry", style = MaterialTheme.typography.labelSmall)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Synced History Ledger
        item {
            Card(
                shape = RoundedCornerShape(22.dp),
                colors = CardDefaults.cardColors(containerColor = Color.White),
                border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
            ) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Synced Transfer History (${history.size})", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold)
                    if (history.isEmpty()) {
                        Text("No transfers recorded yet.", style = MaterialTheme.typography.bodySmall, color = Color(0xFF6E6E73))
                    } else {
                        history.take(20).forEach { ev ->
                            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(ev.fileSummary, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
                                    Text("${ev.direction.uppercase()} · ${ev.senderName} · ${fmt.format(Date(ev.wallTimeMs))}", style = MaterialTheme.typography.labelSmall, color = Color(0xFF6E6E73))
                                }
                                Text(ev.status, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, color = if (ev.status == "done") Color(0xFF34C759) else Color(0xFFFF9500))
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * Interactive Animation Studio controls inside Android Diagnostics tab:
 * mode switcher, capability honesty card, simulate >8 ms budget overrun toggle, progress/Y sliders, state preview buttons.
 */
@Composable
fun PortalAnimationStudioCard(manager: PortalConnectionManager) {
    val context = LocalContext.current
    val mesh = manager.mesh
    val requestedMode by mesh.requestedMode.collectAsState()
    val effectiveMode by mesh.effectiveMode.collectAsState()
    val simOverBudget by mesh.simulateOverBudget.collectAsState()
    val report = remember { PortalCapabilityInspector.inspect(context) }

    var previewProgress by remember { mutableFloatStateOf(0.55f) }
    var previewY by remember { mutableFloatStateOf(0.50f) }
    var previewActive by remember { mutableStateOf(false) }

    Card(
        shape = RoundedCornerShape(22.dp),
        colors = CardDefaults.cardColors(containerColor = Color.White),
        border = BorderStroke(0.8.dp, Color(0xFFE5E5EA))
    ) {
        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("Animation Studio & Capability Probe", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold, color = Color(0xFF1C1C1E))
            Text(
                text = "API ${report.apiLevel} · ${report.refreshRateHz.toInt()} Hz · AGSL=${report.supportsAgsl} · CrossWindowBlur=${report.supportsCrossWindowBlur} · BatterySaver=${report.batterySaver}",
                style = MaterialTheme.typography.labelSmall,
                color = Color(0xFF6E6E73)
            )
            if (!report.supportsCrossWindowBlur) {
                Text(
                    text = "Cross-window blur unavailable/disabled on this device; translucent pearlescent mist fallback active.",
                    style = MaterialTheme.typography.labelSmall,
                    color = Color(0xFFE67E00)
                )
            }
            Text(
                text = "Requested: ${requestedMode.label} → Effective: ${effectiveMode.label} (last frame: ${"%.2f".format(mesh.frameBudgetMonitor.lastFrameDurationMs)} ms)",
                style = MaterialTheme.typography.labelSmall,
                color = Color(0xFF007AFF)
            )

            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
                PortalAnimMode.entries.forEach { mode ->
                    val selected = requestedMode == mode
                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier
                            .weight(1f)
                            .clip(CircleShape)
                            .background(if (selected) Color(0xFF007AFF) else Color(0xFFF2F2F7))
                            .clickable { mesh.setRequestedMode(mode) }
                            .padding(vertical = 8.dp, horizontal = 4.dp)
                    ) {
                        Text(
                            text = mode.label,
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = if (selected) Color.White else Color(0xFF1C1C1E),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                }
            }

            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                Text("Simulate >8 ms budget overrun (fallback Aurora)", style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
                Switch(checked = simOverBudget, onCheckedChange = { mesh.setSimulateOverBudget(it) })
            }

            Text("Progress: ${(previewProgress * 100).toInt()}%", style = MaterialTheme.typography.labelSmall)
            Slider(
                value = previewProgress,
                onValueChange = {
                    previewProgress = it
                    if (previewActive) {
                        DragPortalOverlayManager.activeInstance?.showRemoteReceivePortal(true, manager.preferredEdge.value, previewY, previewProgress, effectiveMode, "Studio Preview", 2)
                    }
                },
                valueRange = 0f..1f
            )
            Text("Edge Anchor Y: ${(previewY * 100).toInt()}%", style = MaterialTheme.typography.labelSmall)
            Slider(
                value = previewY,
                onValueChange = {
                    previewY = it
                    if (previewActive) {
                        DragPortalOverlayManager.activeInstance?.showRemoteReceivePortal(true, manager.preferredEdge.value, previewY, previewProgress, effectiveMode, "Studio Preview", 2)
                    }
                },
                valueRange = 0.08f..0.92f
            )

            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(
                    onClick = {
                        previewActive = true
                        DragPortalOverlayManager.activeInstance?.showRemoteReceivePortal(true, manager.preferredEdge.value, previewY, previewProgress, effectiveMode, "Studio Preview", 2)
                    },
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF), contentColor = Color.White),
                    modifier = Modifier.weight(1f)
                ) { Text("Open Preview") }
                OutlinedButton(
                    onClick = {
                        previewActive = false
                        DragPortalOverlayManager.activeInstance?.teardownPortal("studio_close")
                    },
                    shape = CircleShape,
                    modifier = Modifier.weight(1f)
                ) { Text("Close") }
            }
        }
    }
}

