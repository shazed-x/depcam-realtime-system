package com.depcam

import android.content.Context
import android.hardware.camera2.CameraManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import org.webrtc.*
import org.webrtc.audio.JavaAudioDeviceModule
import org.json.JSONObject

class WebRtcStreamer(private val context: Context, private val scope: CoroutineScope, private val signal: (JSONObject) -> Unit) {
    data class Metrics(val fps: Int = 0, val kbps: Int = 0, val encoder: String = "—", val loss: Int = 0)
    private val egl = EglBase.create()
    private val enumerator = Camera2Enumerator(context)
    private val audioModule = JavaAudioDeviceModule.builder(context)
        .setSampleRate(48000)
        .setUseHardwareAcousticEchoCanceler(false)
        .setUseHardwareNoiseSuppressor(false)
        .createAudioDeviceModule()
    private val factory: PeerConnectionFactory
    private val source: VideoSource
    private var capturer: CameraVideoCapturer? = null
    private var helper: SurfaceTextureHelper? = null
    private val videoTrack: VideoTrack
    private val audioTrack: AudioTrack
    private var peer: PeerConnection? = null
    private var width = 1280
    private var height = 720
    private var lastBytes = 0.0
    private var cameraName: String? = null
    private var torch = false

    init {
        PeerConnectionFactory.initialize(PeerConnectionFactory.InitializationOptions.builder(context).createInitializationOptions())
        factory = PeerConnectionFactory.builder()
            .setVideoEncoderFactory(SoftwareVideoEncoderFactory())
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(egl.eglBaseContext))
            .setAudioDeviceModule(audioModule).createPeerConnectionFactory()
        audioModule.release()
        source = factory.createVideoSource(false)
        videoTrack = factory.createVideoTrack("camera", source)
        audioTrack = factory.createAudioTrack("microphone", factory.createAudioSource(MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("googAutoGainControl", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("googNoiseSuppression", "false"))
        }))
    }

    fun start() {
        cameraName = enumerator.deviceNames.firstOrNull { enumerator.isFrontFacing(it) } ?: enumerator.deviceNames.firstOrNull()
        capturer = enumerator.createCapturer(cameraName, null) as? CameraVideoCapturer
        helper = SurfaceTextureHelper.create("CaptureThread", egl.eglBaseContext)
        capturer?.initialize(helper, context, source.capturerObserver)
        capturer?.startCapture(width, height, 30)
        createPeer()
    }

    private fun createPeer() {
        peer?.close()
        peer = factory.createPeerConnection(PeerConnection.RTCConfiguration(emptyList()).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
        }, object : PeerConnection.Observer {
            override fun onSignalingChange(state: PeerConnection.SignalingState) {}
            override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {}
            override fun onIceConnectionReceivingChange(receiving: Boolean) {}
            override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {}
            override fun onIceCandidate(candidate: IceCandidate) {
                signal(JSONObject().put("type", "ice").put("candidate", candidate.sdp).put("sdpMid", candidate.sdpMid).put("sdpMLineIndex", candidate.sdpMLineIndex))
            }
            override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) {}
            override fun onAddStream(stream: MediaStream) {}
            override fun onRemoveStream(stream: MediaStream) {}
            override fun onDataChannel(channel: DataChannel) {}
            override fun onRenegotiationNeeded() {}
            override fun onAddTrack(receiver: RtpReceiver, streams: Array<out MediaStream>) {}
        })
        peer?.addTrack(videoTrack, listOf("stream"))
        peer?.addTrack(audioTrack, listOf("stream"))
        peer?.transceivers?.forEach { it.direction = RtpTransceiver.RtpTransceiverDirection.SEND_ONLY }
    }

    fun offer(restart: Boolean = false) {
        if (restart) peer?.restartIce()
        val constraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveAudio", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveVideo", "false"))
            if (restart) mandatory.add(MediaConstraints.KeyValuePair("IceRestart", "true"))
        }
        peer?.createOffer(object : SdpObserver {
            override fun onCreateSuccess(desc: SessionDescription) {
                val preferred = prioritizeH264(desc.description)
                val local = SessionDescription(desc.type, preferred)
                peer?.setLocalDescription(object : SdpObserver {
                    override fun onCreateSuccess(desc: SessionDescription) {}
                    override fun onSetSuccess() { signal(JSONObject().put("type", "offer").put("sdp", preferred)) }
                    override fun onCreateFailure(error: String) {}
                    override fun onSetFailure(error: String) {}
                }, local)
            }
            override fun onSetSuccess() {}
            override fun onCreateFailure(error: String) {}
            override fun onSetFailure(error: String) {}
        }, constraints)
    }

    private fun prioritizeH264(sdp: String): String {
        val lines = sdp.split("\r\n").toMutableList()
        val payloads = lines.filter { it.startsWith("a=rtpmap:") && it.contains("H264/", true) }
            .map { it.substringAfter(':').substringBefore(' ') }
        val i = lines.indexOfFirst { it.startsWith("m=video ") }
        if (i >= 0 && payloads.isNotEmpty()) {
            val parts = lines[i].split(' ')
            lines[i] = (parts.take(3) + payloads + parts.drop(3).filterNot { it in payloads }).joinToString(" ")
        }
        return lines.joinToString("\r\n")
    }

    fun answer(sdp: String) { peer?.setRemoteDescription(SimpleSdpObserver(), SessionDescription(SessionDescription.Type.ANSWER, sdp)) }
    fun ice(candidate: String, mid: String?, index: Int) { peer?.addIceCandidate(IceCandidate(mid, index, candidate)) }
    fun attach(renderer: SurfaceViewRenderer) { renderer.init(egl.eglBaseContext, null); renderer.setMirror(enumerator.isFrontFacing(cameraName)); videoTrack.addSink(renderer) }
    fun detach(renderer: SurfaceViewRenderer) { videoTrack.removeSink(renderer); renderer.release() }
    fun flip() { capturer?.switchCamera(null); cameraName = enumerator.deviceNames.firstOrNull { it != cameraName } }
    fun resolution(high: Boolean) { width = if (high) 1280 else 640; height = if (high) 720 else 480; capturer?.changeCaptureFormat(width, height, 30) }
    fun mute(muted: Boolean) { audioTrack.setEnabled(!muted) }
    fun torch(enabled: Boolean): Boolean {
        val rear = cameraName?.takeIf { enumerator.isBackFacing(it) } ?: return false
        return try {
            (context.getSystemService(Context.CAMERA_SERVICE) as CameraManager).setTorchMode(rear, enabled)
            torch = enabled
            true
        } catch (_: Exception) { false }
    }

    val metrics: Flow<Metrics> = flow {
        while (true) {
            delay(1000)
            peer?.getStats { report ->
                val outbound = report.statsMap.values.firstOrNull { it.type == "outbound-rtp" && it.members["kind"] == "video" }
                if (outbound != null) {
                    val bytes = (outbound.members["bytesSent"] as? Number)?.toDouble() ?: 0.0
                    val fps = (outbound.members["framesPerSecond"] as? Number)?.toInt() ?: 0
                    val sent = (outbound.members["packetsSent"] as? Number)?.toDouble() ?: 0.0
                    val lost = (outbound.members["packetsLost"] as? Number)?.toDouble() ?: 0.0
                    latest = Metrics(fps, ((bytes - lastBytes) * 8 / 1000).toInt().coerceAtLeast(0), outbound.members["encoderImplementation"]?.toString() ?: "—", if (sent + lost > 0) (lost * 100 / (sent + lost)).toInt() else 0)
                    lastBytes = bytes
                }
            }
            emit(latest)
        }
    }
    @Volatile private var latest = Metrics()
    fun close() { capturer?.stopCapture(); capturer?.dispose(); helper?.dispose(); peer?.close(); audioTrack.dispose(); videoTrack.dispose(); source.dispose(); factory.dispose(); egl.release() }
    private class SimpleSdpObserver : SdpObserver {
        override fun onCreateSuccess(desc: SessionDescription) {}
        override fun onSetSuccess() {}
        override fun onCreateFailure(error: String) {}
        override fun onSetFailure(error: String) {}
    }
}
