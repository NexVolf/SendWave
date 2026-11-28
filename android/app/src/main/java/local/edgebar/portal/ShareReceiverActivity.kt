package local.edgebar.portal

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import kotlinx.coroutines.launch
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import kotlinx.coroutines.delay

class ShareReceiverActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.getInsetsController(window, window.decorView)?.apply {
            isAppearanceLightStatusBars = true
            isAppearanceLightNavigationBars = true
        }
        val uris = extractSharedUris(intent)
        val manager = PortalConnectionManager.get(this)
        PortalService.start(this)

        setContent {
            MaterialTheme(
                colorScheme = lightColorScheme(
                    primary = Color(0xFF007AFF),
                    onPrimary = Color.White,
                    background = Color(0xFFF2F2F7),
                    onBackground = Color(0xFF1C1C1E),
                    surface = Color.White,
                    onSurface = Color(0xFF1C1C1E),
                    onSurfaceVariant = Color(0xFF6E6E73)
                )
            ) {
                val transferState by manager.transferState.collectAsState()
                val selectedIds by manager.mesh.selectedTargetIds.collectAsState()
                val peers by manager.mesh.trustedPeers.collectAsState()
                var finishMessage by remember { mutableStateOf<String?>(null) }
                var startedSend by remember { mutableStateOf(false) }

                fun triggerSend() {
                    if (uris.isEmpty()) {
                        finishMessage = "No readable file URI in share intent."
                        return
                    }
                    startedSend = true
                    val primaryId = manager.currentConfig().deviceId
                    val chosen = selectedIds.toList().ifEmpty { listOfNotNull(primaryId.takeIf { it.isNotBlank() }) }
                    val extraTargets = chosen.filter { it != primaryId }
                    if (extraTargets.isNotEmpty()) {
                        manager.mesh.sendToTargets(uris, extraTargets, manager.preferredEdge.value)
                    }
                    if (chosen.contains(primaryId) || primaryId.isNotBlank()) {
                        kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Main).launch {
                            val res = manager.sendFiles(this@ShareReceiverActivity, uris)
                            finishMessage = res.fold(
                                onSuccess = { "Queued/sent ${uris.size} file(s) to ${maxOf(1, chosen.size)} device(s)!" },
                                onFailure = { it.message ?: "Failed to send" }
                            )
                        }
                    } else {
                        finishMessage = "Queued/sent ${uris.size} file(s) to ${chosen.size} device(s)!"
                    }
                }

                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(24.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Card(
                        shape = RoundedCornerShape(24.dp),
                        colors = CardDefaults.cardColors(containerColor = Color.White),
                        elevation = CardDefaults.cardElevation(defaultElevation = 10.dp),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column(
                            modifier = Modifier.padding(20.dp),
                            verticalArrangement = Arrangement.spacedBy(12.dp)
                        ) {
                            Text(
                                text = "Send via SendWave",
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.Bold,
                                color = Color(0xFF1C1C1E)
                            )
                            if (peers.isNotEmpty()) {
                                GlassDevicePickerStrip(mesh = manager.mesh)
                            }
                            Text(
                                text = finishMessage ?: when {
                                    transferState.active -> "Sending ${transferState.fileName} (${transferState.fileIndex}/${transferState.totalFiles})…"
                                    startedSend -> "Streaming to selected devices…"
                                    else -> "Ready to share ${uris.size} file(s). Pick devices above or send now."
                                },
                                style = MaterialTheme.typography.bodyMedium,
                                color = Color(0xFF6E6E73)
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
                            } else if (finishMessage == null && !startedSend) {
                                Button(
                                    onClick = { triggerSend() },
                                    enabled = uris.isNotEmpty(),
                                    shape = CircleShape,
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = Color(0xFF007AFF),
                                        contentColor = Color.White
                                    ),
                                    modifier = Modifier.align(Alignment.End)
                                ) {
                                    Text("Send to ${maxOf(1, selectedIds.size)} Device(s)", fontWeight = FontWeight.SemiBold)
                                }
                            } else {
                                Button(
                                    onClick = { finish() },
                                    shape = CircleShape,
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = Color(0xFF007AFF),
                                        contentColor = Color.White
                                    ),
                                    modifier = Modifier.align(Alignment.End)
                                ) {
                                    Text("Done", fontWeight = FontWeight.SemiBold)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun extractSharedUris(intent: Intent?): List<Uri> {
        if (intent == null) return emptyList()
        val result = linkedSetOf<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> {
                val single = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
                if (single != null) result.add(single)
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                }
                if (list != null) result.addAll(list)
            }
        }
        val clip = intent.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i).uri?.let { result.add(it) }
            }
        }
        return result.toList()
    }
}

