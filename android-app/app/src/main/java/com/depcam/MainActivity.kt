package com.depcam

import android.Manifest
import android.content.*
import android.content.pm.PackageManager
import android.os.Bundle
import android.os.IBinder
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import org.webrtc.SurfaceViewRenderer

class MainActivity : ComponentActivity() {
    private var service by mutableStateOf<StreamForegroundService?>(null)
    private val permissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
        if (granted.values.all { it }) startStream()
    }
    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, binder: IBinder) { service = (binder as StreamForegroundService.LocalBinder).service }
        override fun onServiceDisconnected(name: ComponentName) { service = null }
    }
    private var bound = false
    private var url by mutableStateOf(StreamForegroundService.DEFAULT_URL)
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        url = getPreferences(MODE_PRIVATE).getString("url", StreamForegroundService.DEFAULT_URL) ?: StreamForegroundService.DEFAULT_URL
        setContent {
            val svc = service
            val state by (svc?.state ?: remember { kotlinx.coroutines.flow.MutableStateFlow(StreamForegroundService.UiState()) }).collectAsState()
            val background = Color(0xFF050505)
            MaterialTheme(colorScheme = darkColorScheme(background = background, surface = Color(0xFF151515), primary = Color(0xFF7FFFD4))) {
                Column(Modifier.fillMaxSize().background(background).padding(20.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                    Text("DEPCAM", style = MaterialTheme.typography.headlineMedium, color = Color.White)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Pill("${state.state}"); Pill("${state.metrics.fps} FPS"); Pill("${state.metrics.kbps} kbps")
                    }
                    Pill("Encoder: ${state.metrics.encoder}  •  Loss: ${state.metrics.loss}%")
                    key(svc) {
                        AndroidView(factory = { context -> SurfaceViewRenderer(context).also { if (svc != null) svc.attachPreview(it) } }, modifier = Modifier.fillMaxWidth().weight(1f))
                    }
                    OutlinedTextField(value = url, onValueChange = { url = it; getPreferences(MODE_PRIVATE).edit().putString("url", it).apply() }, label = { Text("WebSocket URL") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = { sendAction(StreamForegroundService.ACTION_RESOLUTION) }) { Text(if (state.high) "720p" else "480p") }
                        Button(onClick = { sendAction(StreamForegroundService.ACTION_TORCH) }) { Text(if (state.torch) "Torch on" else "Torch") }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = { if (state.state == "Stopped") requestStart() else sendAction(StreamForegroundService.ACTION_STOP) }) { Text(if (state.state == "Stopped") "Start" else "Stop") }
                        Button(onClick = { sendAction(StreamForegroundService.ACTION_FLIP) }) { Text("Flip Camera") }
                        Button(onClick = { sendAction(StreamForegroundService.ACTION_MUTE) }) { Text(if (state.muted) "Unmute" else "Mute Mic") }
                    }
                }
            }
        }
    }
    private fun requestStart() {
        val needed = arrayOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO).filter { ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED }
        if (needed.isEmpty()) startStream() else permissions.launch(needed.toTypedArray())
    }
    private fun startStream() { ContextCompat.startForegroundService(this, Intent(this, StreamForegroundService::class.java).putExtra(StreamForegroundService.EXTRA_URL, url)); if (!bound) bound = bindService(Intent(this, StreamForegroundService::class.java), connection, 0) }
    private fun sendAction(action: String) { startService(Intent(this, StreamForegroundService::class.java).setAction(action)) }
    override fun onStart() { super.onStart(); if (!bound) bound = bindService(Intent(this, StreamForegroundService::class.java), connection, 0) }
    override fun onStop() { service = null; if (bound) { unbindService(connection); bound = false }; super.onStop() }
}

@Composable private fun Pill(label: String) {
    Surface(color = Color(0xFF202020), shape = RoundedCornerShape(18.dp)) { Text(label, color = Color.White, modifier = Modifier.padding(horizontal = 12.dp, vertical = 7.dp)) }
}
