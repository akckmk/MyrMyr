package app.myrmyr.sender

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.util.Base64
import org.json.JSONObject
import java.io.DataInputStream
import java.io.EOFException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.LinkedBlockingQueue
import javax.crypto.Mac
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager

/**
 * One connection from this phone to a computer: a Windows PC running MyrMyr Host, or a Mac
 * with "Let my phone control this Mac" turned on. Same protocol for both
 * (docs/DESKTOP-PROTOCOL.md): TLS, a password proof, the screen as JPEG pieces, input going back.
 */
class DesktopClient(private var computer: Computer, private val password: String, private val listener: Listener) {
    enum class State { CONNECTING, LIVE, RECONNECTING, FAILED, ENDED }

    interface Listener {
        fun onState(state: State, message: String?)
        fun onScreenSize(width: Int, height: Int)
        fun onFrame()
        fun onNote(note: String)
        /** Signed in: `computer` now carries what's needed to recognise and wake it next time. */
        fun onSignedIn(computer: Computer)
    }

    /** The computer's screen. Hold [lock] while drawing or reading it. */
    val lock = Any()
    var screen: Bitmap? = null
        private set

    @Volatile private var closed = false
    @Volatile private var socket: Socket? = null
    private val outgoing = LinkedBlockingQueue<ByteArray>()
    private var signedIn = false
    private var wrongIdentity = false

    fun start() {
        Thread({ run() }, "myrmyr-desktop").start()
    }

    fun stop() {
        if (closed) return
        send(BYE)
        closed = true
        Thread {
            Thread.sleep(150) // let the goodbye leave
            try { socket?.close() } catch (_: Exception) {}
        }.start()
        listener.onState(State.ENDED, null)
    }

    // ---- input ----

    fun mouseMove(x: Float, y: Float) = send(MOUSE_MOVE, ByteBuffer.allocate(8).putFloat(x).putFloat(y).array())

    /** button: 0 left, 1 right */
    fun mouseButton(button: Int, down: Boolean, x: Float, y: Float) =
        send(MOUSE_BUTTON, ByteBuffer.allocate(10).put(button.toByte()).put(if (down) 1 else 0).putFloat(x).putFloat(y).array())

    /** 120 = one notch of a mouse wheel. Positive dy scrolls up, positive dx scrolls right. */
    fun wheel(dx: Int, dy: Int) =
        send(MOUSE_WHEEL, ByteBuffer.allocate(4).putShort(dx.coerceIn(-32000, 32000).toShort()).putShort(dy.coerceIn(-32000, 32000).toShort()).array())

    /** scan: PC scan code; values of 0x100 and up are "extended" keys (arrows, Delete, Windows key…). */
    fun key(scan: Int, down: Boolean) {
        val flags = (if (down) 0 else 1) or (if (scan and 0x100 != 0) 2 else 0)
        send(KEY, ByteBuffer.allocate(3).putShort((scan and 0xFF).toShort()).put(flags.toByte()).array())
    }

    fun tap(scan: Int) { key(scan, true); key(scan, false) }
    fun text(text: String) = send(TEXT, text.toByteArray(Charsets.UTF_8))
    fun ctrlAltDel() = send(SECURE_ATTENTION)

    private fun send(type: Int, payload: ByteArray = ByteArray(0)) {
        if (closed) return
        val b = ByteBuffer.allocate(14 + payload.size)
        b.put(type.toByte()).put(0).putInt(payload.size).putLong(0).put(payload)
        outgoing.offer(b.array())
    }

    // ---- connection ----

    private fun run() {
        var retryUntil = 0L
        while (!closed) {
            var problem = ""
            try {
                connectOnce()
            } catch (e: Refused) {
                problem = " ${e.message}."
            } catch (_: Exception) {
            }
            try { socket?.close() } catch (_: Exception) {}
            if (closed) return
            if (wrongIdentity) {
                fail("This computer's identity changed since last time. If you reinstalled MyrMyr on it, remove it from the list and add it again; otherwise something may be pretending to be it.")
                return
            }
            if (signedIn) {
                // It was working: keep trying for a minute (the computer may be switching screens).
                signedIn = false
                retryUntil = System.currentTimeMillis() + 60_000
            }
            if (System.currentTimeMillis() < retryUntil) {
                listener.onState(State.RECONNECTING, null)
                Thread.sleep(3000)
            } else {
                fail("Couldn't reach ${computer.name} at ${computer.host}.$problem Is it on, with MyrMyr running, and is this phone on the same Wi-Fi or connected to your VPN?")
                return
            }
        }
    }

    private class Refused(message: String) : Exception(message)

    private fun fail(message: String) {
        if (closed) return
        closed = true
        listener.onState(State.FAILED, message)
    }

    private fun connectOnce() {
        outgoing.clear()
        var seen: ByteArray? = null
        val pinned = computer.fingerprint
        // The computer's certificate is self-signed, so trust means "same certificate as last time".
        @SuppressLint("CustomX509TrustManager")
        val trust = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = throw CertificateException("not a server")
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                val leaf = chain?.firstOrNull() ?: throw CertificateException("no certificate")
                val hash = MessageDigest.getInstance("SHA-256").digest(leaf.encoded)
                seen = hash
                if (pinned.isNotEmpty() && pinned != hex(hash)) {
                    wrongIdentity = true
                    throw CertificateException("identity changed")
                }
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val context = SSLContext.getInstance("TLS").apply { init(null, arrayOf(trust), null) }
        val plain = Socket()
        socket = plain
        plain.connect(InetSocketAddress(computer.host, computer.port), 8000)
        plain.tcpNoDelay = true
        val ssl = context.socketFactory.createSocket(plain, computer.host, computer.port, true) as SSLSocket
        socket = ssl
        ssl.soTimeout = 30_000
        ssl.startHandshake()
        val certHash = seen ?: throw CertificateException("no certificate")

        val input = DataInputStream(ssl.inputStream.buffered(1 shl 16))
        val out = ssl.outputStream
        val magic = ByteArray(5).also { input.readFully(it) }
        if (!magic.contentEquals(byteArrayOf('M'.code.toByte(), 'Y'.code.toByte(), 'R'.code.toByte(), 'D'.code.toByte(), 1))) {
            throw Refused("That address isn't a MyrMyr computer")
        }

        // Prove we know the password without sending it, tied to the certificate we just saw.
        val (type, payload) = read(input)
        if (type != AUTH_CHALLENGE) throw Refused("Unexpected greeting")
        val challenge = JSONObject(String(payload, Charsets.UTF_8))
        val salt = Base64.decode(challenge.getString("salt"), Base64.DEFAULT)
        val nonce = Base64.decode(challenge.getString("nonce"), Base64.DEFAULT)
        val iterations = challenge.getInt("iterations").coerceIn(1, 2_000_000)
        val key = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
            .generateSecret(PBEKeySpec(password.toCharArray(), salt, iterations, 256)).encoded
        val proof = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(key, "HmacSHA256")) }.doFinal(nonce + certHash)
        val answer = JSONObject().put("proof", Base64.encodeToString(proof, Base64.NO_WRAP))
            .put("client", "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}".trim())
        write(out, AUTH_RESPONSE, answer.toString().toByteArray(Charsets.UTF_8))

        val (resultType, resultPayload) = read(input)
        val result = JSONObject(String(resultPayload, Charsets.UTF_8))
        if (resultType != AUTH_RESULT || !result.optBoolean("ok")) {
            fail(result.optString("reason", "The computer refused the connection"))
            return
        }
        signedIn = true
        ssl.soTimeout = 0
        val macs = result.optJSONArray("macs")
        computer = computer.copy(
            name = result.optString("name", computer.name).ifEmpty { computer.name },
            fingerprint = hex(certHash),
            macs = if (macs != null && macs.length() > 0) (0 until macs.length()).map { macs.getString(it) } else computer.macs,
            broadcast = result.optString("broadcast", computer.broadcast),
            lastIp = result.optString("ip", computer.lastIp),
            os = result.optString("os", "windows"),
        )
        listener.onSignedIn(computer)
        listener.onState(State.LIVE, null)

        val writer = Thread({
            try {
                while (!closed && !ssl.isClosed) out.write(outgoing.take()).also { out.flush() }
            } catch (_: Exception) {
                try { ssl.close() } catch (_: Exception) {}
            }
        }, "myrmyr-desktop-out").apply { start() }

        try {
            var canvas: Canvas? = null
            while (!closed) {
                val (t, p) = read(input)
                when (t) {
                    SCREEN_INFO -> {
                        val info = JSONObject(String(p, Charsets.UTF_8))
                        val w = info.getInt("width").coerceIn(1, 8192)
                        val h = info.getInt("height").coerceIn(1, 8192)
                        synchronized(lock) {
                            val fresh = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                            screen = fresh
                            canvas = Canvas(fresh)
                        }
                        listener.onScreenSize(w, h)
                    }
                    TILE -> if (p.size > 8) {
                        val b = ByteBuffer.wrap(p)
                        val x = b.short.toInt() and 0xFFFF
                        val y = b.short.toInt() and 0xFFFF
                        val piece = BitmapFactory.decodeByteArray(p, 8, p.size - 8)
                        if (piece != null) {
                            synchronized(lock) { canvas?.drawBitmap(piece, x.toFloat(), y.toFloat(), null) }
                            piece.recycle()
                        }
                    }
                    FRAME_END -> {
                        listener.onFrame()
                        send(FRAME_ACK) // ready for the next one
                    }
                    STATUS -> listener.onNote(JSONObject(String(p, Charsets.UTF_8)).optString("note", ""))
                }
            }
        } finally {
            writer.interrupt()
        }
    }

    private fun read(input: DataInputStream): Pair<Int, ByteArray> {
        val type = input.readUnsignedByte()
        input.readUnsignedByte()
        val length = input.readInt()
        input.readLong()
        if (length < 0 || length > 32 * 1024 * 1024) throw EOFException("bad packet")
        return type to ByteArray(length).also { input.readFully(it) }
    }

    private fun write(out: OutputStream, type: Int, payload: ByteArray) {
        out.write(ByteBuffer.allocate(14 + payload.size).put(type.toByte()).put(0).putInt(payload.size).putLong(0).put(payload).array())
        out.flush()
    }

    companion object {
        const val DEFAULT_PORT = 7381
        const val DISCOVERY_PORT = 7382
        private const val SCREEN_INFO = 0x20
        private const val TILE = 0x21
        private const val FRAME_END = 0x22
        private const val STATUS = 0x23
        private const val MOUSE_MOVE = 0x30
        private const val MOUSE_BUTTON = 0x31
        private const val MOUSE_WHEEL = 0x32
        private const val KEY = 0x33
        private const val TEXT = 0x34
        private const val SECURE_ATTENTION = 0x35
        private const val FRAME_ACK = 0x36
        private const val BYE = 0x37
        private const val AUTH_CHALLENGE = 0x40
        private const val AUTH_RESPONSE = 0x41
        private const val AUTH_RESULT = 0x42

        fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }
    }
}
