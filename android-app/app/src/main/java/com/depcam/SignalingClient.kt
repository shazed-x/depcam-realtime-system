package com.depcam

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.net.URI
import java.util.concurrent.TimeUnit
import kotlin.math.min

class SignalingClient(
    private val scope: CoroutineScope,
    private val url: String,
    private val onOpen: () -> Unit,
    private val onMessage: (JSONObject) -> Unit,
    private val onDisconnected: () -> Unit
) {
    private val client = OkHttpClient.Builder().pingInterval(15, TimeUnit.SECONDS).build()
    private var socket: WebSocket? = null
    private var retry: Job? = null
    private var stopped = false
    private var attempt = 0

    fun connect() {
        if (stopped) return
        socket = client.newWebSocket(Request.Builder().url(url).build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) { attempt = 0; onOpen() }
            override fun onMessage(webSocket: WebSocket, text: String) {
                try { onMessage(JSONObject(text)) } catch (_: Exception) { }
            }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = disconnected()
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) = disconnected()
        })
    }

    private fun disconnected() {
        if (stopped || retry?.isActive == true) return
        onDisconnected()
        retry = scope.launch {
            delay(min(30_000L, 1000L shl min(attempt++, 5)))
            connect()
        }
    }

    fun send(message: JSONObject) { socket?.send(message.toString()) }
    fun close() { stopped = true; retry?.cancel(); socket?.close(1000, "Stopped"); client.dispatcher.executorService.shutdown() }

    companion object {
        fun validUrl(value: String): Boolean = try {
            val uri = URI(value)
            if (uri.scheme == "wss" && !uri.host.isNullOrBlank()) true
            else if (uri.scheme != "ws" || uri.host.isNullOrBlank()) false
            else {
                val host = uri.host!!
                val ip = host.split('.').map { it.toIntOrNull() }
                host == "localhost" || (ip.size == 4 && ip.all { it != null && it in 0..255 } &&
                    (ip[0] == 10 || ip[0] == 192 && ip[1] == 168 || ip[0] == 127 || ip[0] == 172 && (ip[1] ?: -1) in 16..31))
            }
        } catch (_: Exception) { false }
    }
}
