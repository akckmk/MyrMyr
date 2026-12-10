package app.myrmyr.sender

import android.content.Context
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

data class StreamOptions(
    val host: String,
    val port: Int,
    val pin: String,
    val audio: Boolean,
    val maxSize: Int,
    val bitrate: Int,
    val fps: Int = 60,
    /** Let the Mac tap and type on this phone (needs [ControlService] switched on). */
    val control: Boolean = true,
)

/**
 * One mirroring connection: TCP socket to the Mac, screen encoder, optional audio.
 * Everything is torn down by [stop], which is safe to call more than once.
 */
class StreamSession(
    private val context: Context,
    private val projection: MediaProjection,
    private val options: StreamOptions,
    private val onEnded: () -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private val displayManager = context.getSystemService(DisplayManager::class.java)!!
    private val ended = AtomicBoolean(false)

    private var socket: Socket? = null
    private var output: DataOutputStream? = null
    private val queue = LinkedBlockingQueue<Packet>(QUEUE_CAPACITY)
    @Volatile private var droppingVideo = false

    // Touched only on the main thread.
    private var virtualDisplay: VirtualDisplay? = null
    @Volatile private var encoder: VideoEncoder? = null
    private var audio: AudioCapture? = null
    private var screenSize = 0 to 0
    private val remoteInput = RemoteInput { realMetrics().let { it.widthPixels to it.heightPixels } }
    private val controlListener: () -> Unit = { sendControlStatus() }

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            // The user tapped "Stop sharing" in the system UI.
            stop(null)
        }
    }

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {}
        override fun onDisplayRemoved(displayId: Int) {}
        override fun onDisplayChanged(displayId: Int) {
            if (displayId == Display.DEFAULT_DISPLAY) onScreenMaybeRotated()
        }
    }

    fun start() {
        projection.registerCallback(projectionCallback, main)
        Thread({ connect() }, "myrmyr-connect").start()
    }

    private fun connect() {
        try {
            MirrorState.update(MirrorState.Status.CONNECTING, "Connecting to ${options.host}…")
            val s = Socket()
            socket = s
            s.tcpNoDelay = true
            s.sendBufferSize = 512 * 1024
            s.connect(InetSocketAddress(options.host, options.port), CONNECT_TIMEOUT_MS)
            s.soTimeout = CONNECT_TIMEOUT_MS
            val out = DataOutputStream(BufferedOutputStream(s.getOutputStream(), 64 * 1024))
            val input = DataInputStream(BufferedInputStream(s.getInputStream()))
            output = out

            out.write(Protocol.MAGIC)
            out.writeByte(Protocol.VERSION)
            Protocol.write(out, Packet(Protocol.HELLO, 0, 0, helloJson().toByteArray()))
            out.flush()

            val ack = Protocol.read(input)
            if (ack.type != Protocol.HELLO_ACK) throw IOException("Unexpected reply from receiver")
            val json = JSONObject(String(ack.payload))
            if (!json.optBoolean("ok", false)) {
                stop(json.optString("reason", "The Mac declined the connection"))
                return
            }
            val receiverName = json.optString("name", options.host)
            s.soTimeout = 0

            Thread({ writeLoop(out) }, "myrmyr-writer").start()
            Thread({ readLoop(input) }, "myrmyr-reader").start()
            if (options.control) ControlService.addListener(controlListener)
            sendControlStatus()
            main.post { startCapture() }
            MirrorState.update(MirrorState.Status.MIRRORING, "Mirroring to $receiverName")
        } catch (e: Exception) {
            Log.w(TAG, "Connect failed", e)
            stop(friendlyError(e))
        }
    }

    private fun helloJson(): String {
        val deviceName = Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)
            ?: Build.MODEL
        return JSONObject().apply {
            put("protocol", Protocol.VERSION)
            put("name", deviceName)
            put("model", Build.MODEL)
            put("manufacturer", Build.MANUFACTURER)
            put("android", Build.VERSION.RELEASE)
            put("pin", options.pin)
            put("audio", options.audio)
        }.toString()
    }

    private fun sendControlStatus() {
        val json = JSONObject().put("available", options.control && ControlService.isOn).toString()
        enqueue(Packet(Protocol.CONTROL_STATUS, 0, 0, json.toByteArray()))
    }

    // ---- capture (main thread) ----

    private fun startCapture() {
        if (ended.get()) return
        try {
            val metrics = realMetrics()
            screenSize = metrics.widthPixels to metrics.heightPixels
            val enc = createEncoder(metrics.widthPixels, metrics.heightPixels)
            encoder = enc
            virtualDisplay = projection.createVirtualDisplay(
                "MyrMyr", enc.width, enc.height, metrics.densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, enc.inputSurface, null, null,
            )
            displayManager.registerDisplayListener(displayListener, main)
        } catch (e: Exception) {
            Log.e(TAG, "Screen capture failed", e)
            stop("Couldn't start screen capture: ${e.message}")
            return
        }
        if (options.audio) {
            try {
                val capture = AudioCapture(projection) { data, pts ->
                    enqueue(Packet(Protocol.AUDIO_DATA, 0, pts, data))
                }
                val config = JSONObject().apply {
                    put("sampleRate", AudioCapture.SAMPLE_RATE)
                    put("channels", AudioCapture.CHANNELS)
                    put("encoding", "pcm16")
                }.toString().toByteArray()
                enqueue(Packet(Protocol.AUDIO_CONFIG, 0, 0, config))
                capture.start()
                audio = capture
            } catch (e: Exception) {
                // Mirroring still works without sound.
                Log.w(TAG, "Audio capture unavailable", e)
            }
        }
    }

    /** Tries the requested size first, then smaller ones for phones whose encoder refuses it. */
    private fun createEncoder(screenW: Int, screenH: Int): VideoEncoder {
        var lastError: Exception? = null
        for (max in listOf(options.maxSize, 1600, 1280, 960)) {
            if (max > options.maxSize) continue
            val (w, h) = VideoEncoder.fitSize(screenW, screenH, max)
            try {
                return VideoEncoder(w, h, options.bitrate, options.fps) { type, flags, pts, data ->
                    enqueue(Packet(type, flags, pts, data))
                }
            } catch (e: Exception) {
                Log.w(TAG, "Encoder refused ${w}x$h", e)
                lastError = e
            }
        }
        throw lastError ?: IllegalStateException("No encoder")
    }

    private fun onScreenMaybeRotated() {
        if (ended.get()) return
        val display = virtualDisplay ?: return
        val metrics = realMetrics()
        val newSize = metrics.widthPixels to metrics.heightPixels
        if (newSize == screenSize) return
        screenSize = newSize
        val old = encoder
        try {
            val enc = createEncoder(newSize.first, newSize.second)
            encoder = enc
            display.resize(enc.width, enc.height, metrics.densityDpi)
            display.surface = enc.inputSurface
        } catch (e: Exception) {
            Log.e(TAG, "Rotation handling failed", e)
        }
        if (old != null && old !== encoder) Thread { old.release() }.start()
    }

    @Suppress("DEPRECATION")
    private fun realMetrics(): DisplayMetrics {
        val metrics = DisplayMetrics()
        displayManager.getDisplay(Display.DEFAULT_DISPLAY).getRealMetrics(metrics)
        return metrics
    }

    // ---- networking ----

    private fun enqueue(packet: Packet) {
        if (ended.get()) return
        when (packet.type) {
            Protocol.VIDEO_CONFIG -> {
                // A new config must arrive; make room by dropping the backlog.
                if (!queue.offer(packet)) {
                    queue.clear()
                    queue.offer(packet)
                    droppingVideo = true
                    encoder?.requestKeyFrame()
                }
            }
            Protocol.VIDEO_FRAME -> {
                if (droppingVideo) {
                    if (!packet.isKeyFrame) return
                    droppingVideo = false
                }
                if (!queue.offer(packet)) {
                    // Network can't keep up (slow Wi-Fi or VPN): skip ahead to the next key frame.
                    droppingVideo = true
                    encoder?.requestKeyFrame()
                }
            }
            else -> queue.offer(packet) // audio: dropping a chunk is fine
        }
    }

    private fun writeLoop(out: DataOutputStream) {
        try {
            while (true) {
                val packet = queue.poll(500, TimeUnit.MILLISECONDS)
                if (packet == null) {
                    if (ended.get()) break
                    continue
                }
                if (packet === POISON) { out.flush(); break }
                Protocol.write(out, packet)
                if (queue.isEmpty()) out.flush()
            }
        } catch (e: IOException) {
            stop("Lost connection to the Mac")
        } catch (_: InterruptedException) {
        }
    }

    private fun readLoop(input: DataInputStream) {
        try {
            while (!ended.get()) {
                val packet = Protocol.read(input)
                when (packet.type) {
                    Protocol.REQUEST_KEYFRAME -> encoder?.requestKeyFrame()
                    Protocol.BYE -> { stop("The Mac ended mirroring"); return }
                    Protocol.INPUT_POINTER, Protocol.INPUT_SCROLL, Protocol.INPUT_KEY, Protocol.INPUT_TEXT ->
                        if (options.control) main.post { if (!ended.get()) remoteInput.handle(packet) }
                }
            }
        } catch (e: IOException) {
            stop(if (ended.get()) null else "Lost connection to the Mac")
        }
    }

    /** Ends the session. [error] null means a normal stop. */
    fun stop(error: String?) {
        if (!ended.compareAndSet(false, true)) return
        ControlService.removeListener(controlListener)
        MirrorState.update(
            if (error == null) MirrorState.Status.IDLE else MirrorState.Status.ERROR,
            error,
        )
        // Say goodbye, then close the socket once the writer has had a moment.
        queue.clear()
        queue.offer(Packet(Protocol.BYE, 0, 0, ByteArray(0)))
        queue.offer(POISON)
        Thread {
            try { Thread.sleep(300) } catch (_: InterruptedException) {}
            try { socket?.close() } catch (_: Exception) {}
        }.start()
        main.post {
            try { displayManager.unregisterDisplayListener(displayListener) } catch (_: Exception) {}
            audio?.release(); audio = null
            virtualDisplay?.release(); virtualDisplay = null
            val enc = encoder
            encoder = null
            if (enc != null) Thread { enc.release() }.start()
            try { projection.unregisterCallback(projectionCallback) } catch (_: Exception) {}
            try { projection.stop() } catch (_: Exception) {}
            onEnded()
        }
    }

    private fun friendlyError(e: Exception): String = when (e) {
        is java.net.SocketTimeoutException -> "The Mac didn't answer. Is MyrMyr open on it?"
        is java.net.ConnectException -> "Couldn't reach ${options.host}:${options.port}. Check the address and that MyrMyr is open on the Mac."
        is java.net.UnknownHostException -> "Unknown address: ${options.host}"
        else -> e.message ?: "Connection failed"
    }

    companion object {
        private const val TAG = "MyrMyr"
        private const val CONNECT_TIMEOUT_MS = 8000
        private const val QUEUE_CAPACITY = 90
        private val POISON = Packet(-1, 0, 0, ByteArray(0))
    }
}
