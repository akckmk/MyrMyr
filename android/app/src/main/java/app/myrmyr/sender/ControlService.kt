package app.myrmyr.sender

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Intent
import android.media.AudioManager
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.util.concurrent.CopyOnWriteArraySet

/**
 * Performs the taps, swipes, keys and typing sent from the Mac. Android only lets
 * an accessibility service inject input without ADB, so the user switches this on
 * once in Settings → Accessibility. It does nothing unless a mirroring session
 * forwards input to it.
 */
class ControlService : AccessibilityService() {

    // Password fields don't expose their text, so remember what we typed into the last one.
    private var passwordNode: AccessibilityNodeInfo? = null
    private var passwordShadow = ""

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        notifyListeners()
    }

    override fun onUnbind(intent: Intent?): Boolean {
        if (instance === this) instance = null
        notifyListeners()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        notifyListeners()
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() {}

    // ---- gestures ----

    fun gesture(path: Path, durationMs: Long): Boolean {
        val duration = durationMs.coerceIn(1, GestureDescription.getMaxGestureDuration())
        val stroke = GestureDescription.StrokeDescription(path, 0, duration)
        return dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), null, null)
    }

    // ---- keys ----

    fun key(code: Int) {
        when (code) {
            KEY_BACK -> performGlobalAction(GLOBAL_ACTION_BACK)
            KEY_HOME -> performGlobalAction(GLOBAL_ACTION_HOME)
            KEY_RECENTS -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            KEY_NOTIFICATIONS -> performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
            KEY_QUICK_SETTINGS -> performGlobalAction(GLOBAL_ACTION_QUICK_SETTINGS)
            KEY_POWER_MENU -> performGlobalAction(GLOBAL_ACTION_POWER_DIALOG)
            KEY_LOCK -> if (Build.VERSION.SDK_INT >= 28) performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN)
            KEY_VOLUME_UP, KEY_VOLUME_DOWN -> getSystemService(AudioManager::class.java)?.adjustSuggestedStreamVolume(
                if (code == KEY_VOLUME_UP) AudioManager.ADJUST_RAISE else AudioManager.ADJUST_LOWER,
                AudioManager.USE_DEFAULT_STREAM_TYPE,
                AudioManager.FLAG_SHOW_UI,
            )
            KEY_BACKSPACE -> edit { text, start, end ->
                when {
                    start != end -> text.removeRange(start, end) to start
                    start > 0 -> {
                        // Delete a whole character, even if it's an emoji made of two UTF-16 units.
                        val from = text.offsetByCodePoints(start, -1)
                        text.removeRange(from, start) to from
                    }
                    else -> null
                }
            }
            KEY_ENTER -> enter()
        }
    }

    private fun enter() {
        val node = focusedField() ?: return
        if (Build.VERSION.SDK_INT >= 30 &&
            node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        ) return
        if (node.isMultiLine) typeText("\n")
    }

    // ---- typing ----

    fun typeText(insert: String) {
        edit { text, start, end -> text.replaceRange(start, end, insert) to start + insert.length }
    }

    /** Applies [change] (text, selection start, end) -> (new text, new cursor) to the focused field. */
    private fun edit(change: (String, Int, Int) -> Pair<String, Int>?) {
        val node = focusedField() ?: return
        val password = node.isPassword
        var text = currentText(node)
        if (password) {
            // Use our copy if this is the same field and nothing else changed its length.
            text = if (node == passwordNode && text.length == passwordShadow.length) passwordShadow else ""
        }
        var start = node.textSelectionStart
        var end = node.textSelectionEnd
        if (password || start !in 0..text.length || end !in 0..text.length) {
            start = text.length; end = text.length
        }
        if (start > end) start = end.also { end = start }
        val (newText, cursor) = change(text, start, end) ?: return

        val setText = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, newText)
        }
        if (!node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, setText)) return
        val select = Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, cursor)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, cursor)
        }
        node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, select)
        if (password) {
            passwordNode = node
            passwordShadow = newText
        }
    }

    private fun focusedField(): AccessibilityNodeInfo? =
        findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.takeIf { it.isEditable }

    private fun currentText(node: AccessibilityNodeInfo): String {
        if (node.isShowingHintText) return ""
        return node.text?.toString() ?: ""
    }

    companion object {
        const val KEY_BACK = 1
        const val KEY_HOME = 2
        const val KEY_RECENTS = 3
        const val KEY_NOTIFICATIONS = 4
        const val KEY_QUICK_SETTINGS = 5
        const val KEY_POWER_MENU = 6
        const val KEY_LOCK = 7
        const val KEY_VOLUME_UP = 8
        const val KEY_VOLUME_DOWN = 9
        const val KEY_BACKSPACE = 16
        const val KEY_ENTER = 17

        /** The running service, or null when the user hasn't switched it on. */
        @Volatile var instance: ControlService? = null
            private set

        val isOn: Boolean get() = instance != null

        private val listeners = CopyOnWriteArraySet<() -> Unit>()
        fun addListener(listener: () -> Unit) { listeners.add(listener) }
        fun removeListener(listener: () -> Unit) { listeners.remove(listener) }
        private fun notifyListeners() = listeners.forEach { it() }
    }
}
