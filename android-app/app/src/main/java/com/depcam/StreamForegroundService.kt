package com.depcam

import android.app.*
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Binder
import android.os.Build
import android.os.IBinder
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import org.webrtc.SurfaceViewRenderer

class StreamForegroundService : Service() {
    data class UiState(val state: String = "Stopped", val metrics: WebRtcStreamer.Metrics = WebRtcStreamer.Metrics(), val high: Boolean = true, val muted: Boolean = false, val torch: Boolean = false)
    private val mutableState = MutableStateFlow(UiState())
    val state = mutableState.asStateFlow()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var streamer: WebRtcStreamer? = null
    private var signaling: SignalingClient? = null
    private var statsJob: Job? = null
    private var renderer: SurfaceViewRenderer? = null
    inner class LocalBinder : Binder() { val service get() = this@StreamForegroundService }
    override fun onBind(intent: Intent?): IBinder = LocalBinder()

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> stopStream()
            ACTION_FLIP -> streamer?.flip()
            ACTION_MUTE -> { val muted = !state.value.muted; streamer?.mute(muted); mutableState.value = state.value.copy(muted = muted) }
            ACTION_RESOLUTION -> { val high = !state.value.high; streamer?.resolution(high); mutableState.value = state.value.copy(high = high) }
            ACTION_TORCH -> { val on = !state.value.torch; if (streamer?.torch(on) == true) mutableState.value = state.value.copy(torch = on) }
            else -> if (streamer == null) startStream(intent?.getStringExtra(EXTRA_URL) ?: DEFAULT_URL)
        }
        return START_NOT_STICKY
    }

    private fun startStream(url: String) {
        if (!SignalingClient.validUrl(url)) { mutableState.value = state.value.copy(state = "Invalid URL"); stopSelf(); return }
        val channel = "stream"
        getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel(channel, "Camera stream", NotificationManager.IMPORTANCE_LOW))
        val stop = PendingIntent.getService(this, 0, Intent(this, javaClass).setAction(ACTION_STOP), PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(this, channel).setContentTitle("DepCam streaming")
            .setContentText("Camera and microphone active").setSmallIcon(android.R.drawable.presence_video_online)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build()).build()
        if (Build.VERSION.SDK_INT >= 29) startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        else startForeground(1, notification)
        mutableState.value = state.value.copy(state = "Connecting")
        streamer = WebRtcStreamer(this, scope) { signaling?.send(it) }.also { it.start(); renderer?.let(it::attach) }
        signaling = SignalingClient(scope, url,
            onOpen = { mutableState.value = state.value.copy(state = "Streaming"); streamer?.offer(true) },
            onMessage = { json -> when (json.optString("type")) {
                "answer" -> streamer?.answer(json.optString("sdp"))
                "ice" -> streamer?.ice(json.optString("candidate"), json.optString("sdpMid"), json.optInt("sdpMLineIndex"))
            } },
            onDisconnected = { mutableState.value = state.value.copy(state = "Reconnecting") }
        ).also { it.connect() }
        statsJob = scope.launch { streamer?.metrics?.collect { mutableState.value = state.value.copy(metrics = it) } }
    }

    fun attachPreview(view: SurfaceViewRenderer) { if (renderer === view) return; renderer?.let { streamer?.detach(it) }; renderer = view; streamer?.attach(view) }
    fun detachPreview(view: SurfaceViewRenderer) { if (renderer === view) { streamer?.detach(view); renderer = null } }
    private fun stopStream() {
        statsJob?.cancel(); signaling?.close(); signaling = null; renderer?.let { streamer?.detach(it) }; renderer = null
        streamer?.close(); streamer = null; mutableState.value = UiState(); stopForeground(STOP_FOREGROUND_REMOVE); stopSelf()
    }
    override fun onDestroy() { if (streamer != null) stopStream(); scope.cancel(); super.onDestroy() }
    companion object {
        const val DEFAULT_URL = "ws://127.0.0.1:8080/ws"
        const val EXTRA_URL = "url"
        const val ACTION_STOP = "com.depcam.STOP"
        const val ACTION_FLIP = "com.depcam.FLIP"
        const val ACTION_MUTE = "com.depcam.MUTE"
        const val ACTION_RESOLUTION = "com.depcam.RESOLUTION"
        const val ACTION_TORCH = "com.depcam.TORCH"
    }
}
