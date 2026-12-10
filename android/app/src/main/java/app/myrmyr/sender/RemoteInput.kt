package app.myrmyr.sender

import android.content.res.Resources
import android.graphics.Path
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.hypot

/**
 * Turns the Mac's input packets into gestures and keys via [ControlService].
 * Coordinates arrive as fractions of the screen; [screen] gives the current
 * size in pixels (it changes when the phone rotates). Main thread only.
 */
class RemoteInput(private val screen: () -> Pair<Int, Int>) {
    private val points = ArrayList<FloatArray>()
    private var downTime = 0L
    private val slop = 8f * Resources.getSystem().displayMetrics.density

    fun handle(packet: Packet) {
        val service = ControlService.instance ?: return
        val buf = ByteBuffer.wrap(packet.payload).order(ByteOrder.BIG_ENDIAN)
        try {
            when (packet.type) {
                Protocol.INPUT_POINTER -> pointer(service, buf.get().toInt(), buf.float, buf.float, packet.pts)
                Protocol.INPUT_SCROLL -> scroll(service, buf.float, buf.float, buf.float, buf.float, buf.short.toInt() and 0xFFFF)
                Protocol.INPUT_KEY -> service.key(buf.get().toInt() and 0xFF)
                Protocol.INPUT_TEXT -> service.typeText(String(packet.payload, Charsets.UTF_8))
            }
        } catch (_: java.nio.BufferUnderflowException) {
            // Malformed packet from a newer/older Mac: ignore it.
        }
    }

    private fun pointer(service: ControlService, action: Int, fx: Float, fy: Float, timeMicros: Long) {
        val (w, h) = screen()
        val x = (fx * w).coerceIn(0f, w - 1f)
        val y = (fy * h).coerceIn(0f, h - 1f)
        when (action) {
            DOWN -> {
                points.clear()
                points += floatArrayOf(x, y)
                downTime = timeMicros
            }
            MOVE -> {
                val last = points.lastOrNull() ?: return
                if (points.size < MAX_POINTS && hypot(x - last[0], y - last[1]) >= 2f) points += floatArrayOf(x, y)
            }
            UP -> {
                if (points.isEmpty()) return
                points += floatArrayOf(x, y)
                val heldMs = ((timeMicros - downTime) / 1000).coerceAtLeast(0)
                val first = points[0]
                val moved = points.any { hypot(it[0] - first[0], it[1] - first[1]) > slop }
                val path = Path().apply { moveTo(first[0], first[1]) }
                if (!moved) {
                    path.lineTo(first[0], first[1])
                    // Short = tap, held = long press.
                    service.gesture(path, if (heldMs < LONG_PRESS_MS) TAP_MS else heldMs.coerceAtLeast(LONG_PRESS_MS + 100))
                } else {
                    for (i in 1 until points.size) path.lineTo(points[i][0], points[i][1])
                    service.gesture(path, heldMs.coerceAtLeast(MIN_SWIPE_MS))
                }
                points.clear()
            }
        }
    }

    /** A scroll is a short swipe; start away from the edges so Android's edge gestures don't trigger. */
    private fun scroll(service: ControlService, fx: Float, fy: Float, fdx: Float, fdy: Float, durationMs: Int) {
        val (w, h) = screen()
        val dx = (fdx * w).coerceIn(-0.6f * w, 0.6f * w)
        val dy = (fdy * h).coerceIn(-0.6f * h, 0.6f * h)
        if (abs(dx) < 1f && abs(dy) < 1f) return
        val mx = 0.08f * w
        val my = 0.08f * h
        val sx = (fx * w).coerceIn(mx + maxOf(0f, -dx), w - mx - maxOf(0f, dx))
        val sy = (fy * h).coerceIn(my + maxOf(0f, -dy), h - my - maxOf(0f, dy))
        val path = Path().apply { moveTo(sx, sy); lineTo(sx + dx, sy + dy) }
        service.gesture(path, durationMs.toLong().coerceIn(60, 400))
    }

    companion object {
        private const val DOWN = 0
        private const val MOVE = 1
        private const val UP = 2
        private const val TAP_MS = 40L
        private const val LONG_PRESS_MS = 450L
        private const val MIN_SWIPE_MS = 20L
        private const val MAX_POINTS = 400
    }
}
