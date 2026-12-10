package app.myrmyr.sender

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.text.InputType
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min

/**
 * The computer's screen on the phone, plus the gestures that drive it.
 *
 * Both modes: pinch to zoom, two-finger drag to scroll, two-finger tap or long-press to
 * right-click, long-press then drag to drag things.
 *  - Trackpad mode: slide a finger to move the pointer, tap to click where the pointer is.
 *  - Touch mode: tap exactly where you want to click; slide a finger to move around a zoomed screen.
 */
class RemoteView(context: Context) : View(context) {
    var client: DesktopClient? = null
    var trackpad = true
        set(value) { field = value; invalidate() }
    /** Typed text and special keys go to the activity, which adds any Ctrl/Alt/… that's switched on. */
    var onText: (String) -> Unit = {}
    var onKey: (Int) -> Unit = {}

    private var imageW = 0
    private var imageH = 0
    private var zoom = 1f
    private var offsetX = 0f
    private var offsetY = 0f
    private var pointerX = 0.5f // where the computer's pointer is, 0…1 across its screen
    private var pointerY = 0.5f

    private val matrix = Matrix()
    private val bitmapPaint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val arrowFill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; style = Paint.Style.FILL }
    private val arrowEdge = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.BLACK; style = Paint.Style.STROKE; strokeJoin = Paint.Join.ROUND }
    private val arrow = Path()
    private val density = resources.displayMetrics.density
    private val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()

    init {
        isFocusable = true
        isFocusableInTouchMode = true
        setBackgroundColor(Color.BLACK)
        arrowEdge.strokeWidth = 1.5f * density
        val s = density
        arrow.apply { // a classic pointer arrow, tip at 0,0
            moveTo(0f, 0f); lineTo(0f, 20f * s); lineTo(5f * s, 15.5f * s); lineTo(8.5f * s, 23f * s)
            lineTo(11.5f * s, 21.5f * s); lineTo(8f * s, 14.5f * s); lineTo(14.5f * s, 14.5f * s); close()
        }
    }

    fun setScreenSize(w: Int, h: Int) {
        imageW = w; imageH = h
        zoom = 1f
        clampOffsets()
        invalidate()
    }

    // ---- drawing ----

    private fun fitScale() = if (imageW == 0 || width == 0) 1f else min(width.toFloat() / imageW, height.toFloat() / imageH)
    private fun scale() = fitScale() * zoom

    /** Keeps the picture centred when it's smaller than the view, and edge-to-edge when bigger. */
    private fun clampOffsets() {
        val w = imageW * scale(); val h = imageH * scale()
        offsetX = if (w <= width) (width - w) / 2 else offsetX.coerceIn(width - w, 0f)
        offsetY = if (h <= height) (height - h) / 2 else offsetY.coerceIn(height - h, 0f)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        clampOffsets()
        if (trackpad) keepPointerVisible()
    }

    override fun onDraw(canvas: Canvas) {
        val c = client ?: return
        synchronized(c.lock) {
            val bitmap = c.screen ?: return
            matrix.setScale(scale(), scale())
            matrix.postTranslate(offsetX, offsetY)
            canvas.drawBitmap(bitmap, matrix, bitmapPaint)
        }
        if (trackpad) {
            canvas.save()
            canvas.translate(offsetX + pointerX * imageW * scale(), offsetY + pointerY * imageH * scale())
            canvas.drawPath(arrow, arrowFill)
            canvas.drawPath(arrow, arrowEdge)
            canvas.restore()
        }
    }

    private fun keepPointerVisible() {
        if (imageW == 0) return
        val margin = 28 * density
        val x = offsetX + pointerX * imageW * scale(); val y = offsetY + pointerY * imageH * scale()
        if (x < margin) offsetX += margin - x else if (x > width - margin) offsetX -= x - (width - margin)
        if (y < margin) offsetY += margin - y else if (y > height - margin) offsetY -= y - (height - margin)
        clampOffsets()
    }

    // ---- gestures ----

    private var downX = 0f; private var downY = 0f; private var downTime = 0L
    private var lastX = 0f; private var lastY = 0f
    private var moved = false
    private var longPressed = false
    private var dragging = false
    private var tapThenDown = false
    private var lastTapTime = 0L; private var lastTapX = 0f; private var lastTapY = 0f

    private var multi = false
    private var twoMode = 0 // 0 undecided, 1 zoom, 2 scroll
    private var startSpan = 0f; private var lastSpan = 0f
    private var startMidX = 0f; private var startMidY = 0f; private var lastMidX = 0f; private var lastMidY = 0f
    private var wheelX = 0f; private var wheelY = 0f

    private val longPress = Runnable {
        if (!moved && !multi) {
            longPressed = true
            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        }
    }

    private fun fracX(viewX: Float) = ((viewX - offsetX) / (imageW * scale())).coerceIn(0f, 1f)
    private fun fracY(viewY: Float) = ((viewY - offsetY) / (imageH * scale())).coerceIn(0f, 1f)

    private fun click(button: Int) {
        client?.mouseButton(button, true, pointerX, pointerY)
        client?.mouseButton(button, false, pointerX, pointerY)
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        val c = client ?: return true
        if (imageW == 0) return true
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                requestFocus()
                downX = e.x; downY = e.y; lastX = e.x; lastY = e.y; downTime = e.eventTime
                moved = false; longPressed = false; dragging = false; multi = false; twoMode = 0
                tapThenDown = e.eventTime - lastTapTime < 300
                postDelayed(longPress, 450)
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                removeCallbacks(longPress)
                if (dragging) { c.mouseButton(0, false, pointerX, pointerY); dragging = false }
                multi = true
                twoMode = 0
                startSpan = span(e); lastSpan = startSpan
                startMidX = midX(e); startMidY = midY(e); lastMidX = startMidX; lastMidY = startMidY
                wheelX = 0f; wheelY = 0f
            }
            MotionEvent.ACTION_MOVE -> if (e.pointerCount >= 2) twoFingerMove(e, c) else if (!multi) oneFingerMove(e, c)
            MotionEvent.ACTION_UP -> {
                removeCallbacks(longPress)
                when {
                    multi -> if (twoMode == 0 && e.eventTime - downTime < 350) { // two-finger tap
                        if (!trackpad) { pointerX = fracX(startMidX); pointerY = fracY(startMidY); c.mouseMove(pointerX, pointerY) }
                        click(1)
                    }
                    dragging -> c.mouseButton(0, false, pointerX, pointerY)
                    longPressed -> {
                        if (!trackpad) { pointerX = fracX(downX); pointerY = fracY(downY); c.mouseMove(pointerX, pointerY) }
                        click(1)
                    }
                    !moved -> {
                        if (!trackpad) {
                            // A second tap close to the first lands on the same spot, so it counts as a double-click.
                            val again = e.eventTime - lastTapTime < 350 && hypot(downX - lastTapX, downY - lastTapY) < 32 * density
                            if (!again) { pointerX = fracX(downX); pointerY = fracY(downY) }
                            c.mouseMove(pointerX, pointerY)
                        }
                        click(0)
                        lastTapTime = e.eventTime; lastTapX = downX; lastTapY = downY
                    }
                }
                dragging = false
            }
            MotionEvent.ACTION_CANCEL -> {
                removeCallbacks(longPress)
                if (dragging) c.mouseButton(0, false, pointerX, pointerY)
                dragging = false
            }
        }
        return true
    }

    private fun oneFingerMove(e: MotionEvent, c: DesktopClient) {
        val dx = e.x - lastX; val dy = e.y - lastY
        lastX = e.x; lastY = e.y
        if (!moved) {
            if (hypot(e.x - downX, e.y - downY) < slop) return
            moved = true
            if (!longPressed) removeCallbacks(longPress)
            // Long-press then move, or (trackpad) tap then press-and-move: drag with the button held.
            if (longPressed || (trackpad && tapThenDown)) {
                if (!trackpad) { pointerX = fracX(downX); pointerY = fracY(downY); c.mouseMove(pointerX, pointerY) }
                c.mouseButton(0, true, pointerX, pointerY)
                dragging = true
            }
        }
        if (trackpad) {
            // The pointer moves a little faster than the finger so the whole screen is in reach.
            val speed = 1.3f / max(1f, zoom * 0.6f)
            pointerX = (pointerX + dx * speed / (imageW * fitScale())).coerceIn(0f, 1f)
            pointerY = (pointerY + dy * speed / (imageH * fitScale())).coerceIn(0f, 1f)
            c.mouseMove(pointerX, pointerY)
            keepPointerVisible()
        } else if (dragging) {
            pointerX = fracX(e.x); pointerY = fracY(e.y)
            c.mouseMove(pointerX, pointerY)
        } else {
            offsetX += dx; offsetY += dy
            clampOffsets()
        }
        invalidate()
    }

    private fun twoFingerMove(e: MotionEvent, c: DesktopClient) {
        val s = span(e); val mx = midX(e); val my = midY(e)
        if (twoMode == 0) {
            if (abs(s - startSpan) > 24 * density) twoMode = 1
            else if (hypot(mx - startMidX, my - startMidY) > slop * 1.5f) twoMode = 2
        }
        if (twoMode == 1 && lastSpan > 0) {
            // Zoom around the point between the fingers, and follow them as they move.
            val before = scale()
            zoom = (zoom * s / lastSpan).coerceIn(1f, 8f)
            val ratio = scale() / before
            offsetX = mx - (lastMidX - offsetX) * ratio
            offsetY = my - (lastMidY - offsetY) * ratio
            clampOffsets()
            invalidate()
        } else if (twoMode == 2) {
            // Like a touch screen: the page follows the fingers. 120 units = one mouse-wheel notch.
            wheelX -= (mx - lastMidX) / density * 3f
            wheelY += (my - lastMidY) / density * 3f
            val wx = wheelX.toInt(); val wy = wheelY.toInt()
            if (abs(wx) >= 10 || abs(wy) >= 10) {
                c.wheel(wx, wy)
                wheelX -= wx; wheelY -= wy
            }
        }
        lastSpan = s; lastMidX = mx; lastMidY = my
    }

    private fun span(e: MotionEvent) = hypot(e.getX(0) - e.getX(1), e.getY(0) - e.getY(1))
    private fun midX(e: MotionEvent) = (e.getX(0) + e.getX(1)) / 2
    private fun midY(e: MotionEvent) = (e.getY(0) + e.getY(1)) / 2

    // ---- keyboard ----

    fun toggleKeyboard() {
        requestFocus()
        val imm = context.getSystemService(InputMethodManager::class.java)
        if (rootWindowInsets?.isVisible(android.view.WindowInsets.Type.ime()) == true) imm.hideSoftInputFromWindow(windowToken, 0)
        else imm.showSoftInput(this, 0)
    }

    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        // "Visible password" stops the keyboard guessing words, so each letter arrives as it's typed.
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_ACTION_NONE
        return object : BaseInputConnection(this, false) {
            private var composing = ""

            /** Sends only what changed between the word being composed and its new form. */
            private fun replaceComposing(text: String) {
                val keep = composing.commonPrefixWith(text).length
                repeat(composing.length - keep) { onKey(Keys.BACKSPACE) }
                if (text.length > keep) onText(text.substring(keep))
                composing = text
            }

            override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean { replaceComposing(text.toString()); return true }
            override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean { replaceComposing(text.toString()); composing = ""; return true }
            override fun finishComposingText(): Boolean { composing = ""; return true }
            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
                repeat(beforeLength) { onKey(Keys.BACKSPACE) }
                repeat(afterLength) { onKey(Keys.DELETE) }
                return true
            }
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        val scan = when (keyCode) {
            KeyEvent.KEYCODE_DEL -> Keys.BACKSPACE
            KeyEvent.KEYCODE_FORWARD_DEL -> Keys.DELETE
            KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> Keys.ENTER
            KeyEvent.KEYCODE_TAB -> Keys.TAB
            KeyEvent.KEYCODE_ESCAPE -> Keys.ESC
            KeyEvent.KEYCODE_DPAD_LEFT -> Keys.LEFT
            KeyEvent.KEYCODE_DPAD_RIGHT -> Keys.RIGHT
            KeyEvent.KEYCODE_DPAD_UP -> Keys.UP
            KeyEvent.KEYCODE_DPAD_DOWN -> Keys.DOWN
            else -> 0
        }
        if (scan != 0) { onKey(scan); return true }
        val ch = event.unicodeChar
        if (ch != 0 && !event.isSystem) { onText(String(Character.toChars(ch))); return true }
        return super.onKeyDown(keyCode, event)
    }
}

/** PC keyboard scan codes (0x100 and up are "extended" keys). The Mac understands the same codes. */
object Keys {
    const val ESC = 0x01; const val BACKSPACE = 0x0E; const val TAB = 0x0F; const val ENTER = 0x1C
    const val CTRL = 0x1D; const val SHIFT = 0x2A; const val ALT = 0x38; const val SPACE = 0x39
    const val WIN = 0x15B // Windows key on a PC, Command on a Mac
    const val UP = 0x148; const val LEFT = 0x14B; const val RIGHT = 0x14D; const val DOWN = 0x150
    const val DELETE = 0x153; const val HOME = 0x147; const val END = 0x14F; const val PAGE_UP = 0x149; const val PAGE_DOWN = 0x151
    const val F1 = 0x3B

    private const val ROWS = "1234567890-=" // 0x02…
    private val plain = HashMap<Char, Int>().apply {
        ROWS.forEachIndexed { i, c -> put(c, 0x02 + i) }
        "qwertyuiop[]".forEachIndexed { i, c -> put(c, 0x10 + i) }
        "asdfghjkl;'`".forEachIndexed { i, c -> put(c, 0x1E + i) }
        "\\zxcvbnm,./".forEachIndexed { i, c -> put(c, 0x2B + i) }
        put(' ', SPACE)
    }

    /** The key that types this character on a US keyboard, and whether Shift is needed; null if none. */
    fun forChar(c: Char): Pair<Int, Boolean>? {
        plain[c]?.let { return it to false }
        if (c in 'A'..'Z') return plain[c.lowercaseChar()]!! to true
        return null
    }
}
