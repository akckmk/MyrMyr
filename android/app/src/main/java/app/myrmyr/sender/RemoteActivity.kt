package app.myrmyr.sender

import android.app.Activity
import android.app.AlertDialog
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.TextView

/** Full-screen control of one Mac or PC: its screen, with a strip of keys along the bottom. */
class RemoteActivity : Activity(), DesktopClient.Listener {
    private lateinit var store: ComputerStore
    private lateinit var computer: Computer
    private lateinit var password: String
    private lateinit var view: RemoteView
    private lateinit var statusText: TextView
    private lateinit var noteText: TextView
    private lateinit var keys: LinearLayout
    private var client: DesktopClient? = null
    private var failed = false

    /** Ctrl / Alt / Win-or-Cmd / Shift that are switched on for the next key. */
    private val held = LinkedHashSet<Int>()
    private val modifierButtons = HashMap<Int, TextView>()
    private var modeButton: TextView? = null
    private var cadButton: View? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        store = ComputerStore(this)
        val found = store.find(intent.getStringExtra(EXTRA_ID) ?: "")
        val pw = intent.getStringExtra(EXTRA_PASSWORD)
        if (found == null || pw == null) { finish(); return }
        computer = found
        password = pw
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContentView(buildUi())
        view.trackpad = getSharedPreferences("myrmyr", MODE_PRIVATE).getBoolean("trackpad", true)
        renderKeys()
    }

    override fun onStart() {
        super.onStart()
        if (!::computer.isInitialized || failed) return
        showStatus("Connecting to ${computer.name}…")
        client = DesktopClient(computer, password, this).also {
            view.client = it
            it.start()
        }
    }

    override fun onStop() {
        client?.stop()
        client = null
        super.onStop()
    }

    // ---- from the connection (background threads) ----

    override fun onState(state: DesktopClient.State, message: String?) = runOnUiThread {
        when (state) {
            DesktopClient.State.CONNECTING -> showStatus("Connecting to ${computer.name}…")
            DesktopClient.State.RECONNECTING -> showStatus("Reconnecting…")
            DesktopClient.State.LIVE -> showStatus(null)
            DesktopClient.State.ENDED -> {}
            DesktopClient.State.FAILED -> {
                failed = true
                showStatus(null)
                val wrongPassword = message == "Wrong password"
                if (wrongPassword) store.find(computer.id)?.let { store.save(it.copy(secret = "")) } // ask again next time
                if (!isFinishing) AlertDialog.Builder(this)
                    .setTitle(if (wrongPassword) "Wrong password" else "Couldn't connect")
                    .setMessage(if (wrongPassword) "That isn't the password set on ${computer.name}. Tap it again in the list to retype it." else message)
                    .setPositiveButton("OK") { _, _ -> finish() }
                    .setOnCancelListener { finish() }
                    .show()
            }
        }
    }

    override fun onScreenSize(width: Int, height: Int) = runOnUiThread { view.setScreenSize(width, height) }
    override fun onFrame() = view.postInvalidate()

    override fun onNote(note: String) = runOnUiThread {
        noteText.text = note
        noteText.visibility = if (note.isEmpty()) View.GONE else View.VISIBLE
    }

    override fun onSignedIn(computer: Computer) = runOnUiThread {
        // Keep the saved password; remember the certificate and how to wake it.
        val saved = store.find(computer.id) ?: return@runOnUiThread
        this.computer = computer.copy(secret = saved.secret)
        store.save(this.computer)
        renderKeys()
    }

    // ---- keys ----

    private fun sendKey(scan: Int) {
        val c = client ?: return
        held.forEach { c.key(it, true) }
        c.tap(scan)
        held.reversed().forEach { c.key(it, false) }
        clearHeld()
    }

    private fun sendText(text: String) {
        val c = client ?: return
        for (part in text.split("\n").withIndex()) {
            if (part.index > 0) sendKey(Keys.ENTER)
            if (part.value.isEmpty()) continue
            if (held.isEmpty()) { c.text(part.value); continue }
            // With Ctrl/Alt/… on, press real keys (Ctrl+C is a key press, not the letter "c").
            for (ch in part.value) {
                val key = Keys.forChar(ch)
                if (key == null) { c.text(ch.toString()); continue }
                held.forEach { c.key(it, true) }
                if (key.second) c.key(Keys.SHIFT, true)
                c.tap(key.first)
                if (key.second) c.key(Keys.SHIFT, false)
                held.reversed().forEach { c.key(it, false) }
            }
            clearHeld()
        }
    }

    private fun toggleModifier(scan: Int) {
        if (held.remove(scan)) {
            // Tapped twice with no other key: press it on its own (the Windows key opens the Start menu).
            client?.tap(scan)
        } else held += scan
        renderModifiers()
    }

    private fun clearHeld() {
        if (held.isEmpty()) return
        held.clear()
        renderModifiers()
    }

    private fun renderModifiers() {
        for ((scan, button) in modifierButtons) button.background = chip(if (scan in held) ACCENT else SURFACE)
    }

    private fun renderKeys() {
        modifierButtons[Keys.ALT]?.text = if (computer.isMac) "Opt" else "Alt"
        modifierButtons[Keys.WIN]?.text = if (computer.isMac) "Cmd" else "Win"
        cadButton?.visibility = if (computer.isMac) View.GONE else View.VISIBLE
        modeButton?.text = if (view.trackpad) "Trackpad" else "Touch"
    }

    // ---- layout ----

    private fun showStatus(text: String?) {
        statusText.text = text ?: ""
        statusText.visibility = if (text == null) View.GONE else View.VISIBLE
    }

    private fun buildUi(): View {
        view = RemoteView(this).apply {
            onText = { sendText(it) }
            onKey = { sendKey(it) }
        }
        statusText = TextView(this).apply {
            setTextColor(Color.WHITE); textSize = 16f; gravity = Gravity.CENTER
            setPadding(dp(24), dp(24), dp(24), dp(24))
        }
        noteText = TextView(this).apply {
            setTextColor(Color.WHITE); textSize = 13f; visibility = View.GONE
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setBackgroundColor(0xCC92400E.toInt())
        }
        val stage = FrameLayout(this).apply {
            addView(view, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            addView(statusText, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
            addView(noteText, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP))
        }

        keys = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(dp(6), dp(6), dp(6), dp(6))
        }
        keyButton("⌨") { view.toggleKeyboard() }
        modeButton = keyButton("Trackpad") {
            view.trackpad = !view.trackpad
            getSharedPreferences("myrmyr", MODE_PRIVATE).edit().putBoolean("trackpad", view.trackpad).apply()
            renderKeys()
        }
        keyButton("Esc") { sendKey(Keys.ESC) }
        keyButton("Tab") { sendKey(Keys.TAB) }
        for ((label, scan) in listOf("Ctrl" to Keys.CTRL, "Alt" to Keys.ALT, "Win" to Keys.WIN, "Shift" to Keys.SHIFT)) {
            modifierButtons[scan] = keyButton(label) { toggleModifier(scan) }
        }
        keyButton("←") { sendKey(Keys.LEFT) }
        keyButton("↑") { sendKey(Keys.UP) }
        keyButton("↓") { sendKey(Keys.DOWN) }
        keyButton("→") { sendKey(Keys.RIGHT) }
        keyButton("Enter") { sendKey(Keys.ENTER) }
        keyButton("Del") { sendKey(Keys.DELETE) }
        keyButton("Home") { sendKey(Keys.HOME) }
        keyButton("End") { sendKey(Keys.END) }
        keyButton("PgUp") { sendKey(Keys.PAGE_UP) }
        keyButton("PgDn") { sendKey(Keys.PAGE_DOWN) }
        for (n in 1..10) keyButton("F$n") { sendKey(Keys.F1 + n - 1) }
        cadButton = keyButton("Ctrl+Alt+Del") { client?.ctrlAltDel() }
        keyButton("Disconnect") { finish() }

        val strip = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            setBackgroundColor(0xFF0E1116.toInt())
            addView(keys)
        }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.BLACK)
            addView(stage, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
            addView(strip, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        }
        if (Build.VERSION.SDK_INT >= 30) {
            // Stay clear of the status bar, and move the key strip up when the keyboard opens.
            root.setOnApplyWindowInsetsListener { v, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime() or WindowInsets.Type.displayCutout())
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
        } else {
            root.fitsSystemWindows = true
        }
        return root
    }

    private fun keyButton(label: String, onTap: () -> Unit): TextView {
        val button = TextView(this).apply {
            text = label
            textSize = 14f
            setTextColor(0xFFF3F4F6.toInt())
            gravity = Gravity.CENTER
            minWidth = dp(46)
            setPadding(dp(12), 0, dp(12), 0)
            background = chip(SURFACE)
            isClickable = true
            setOnClickListener { onTap() }
        }
        keys.addView(button, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(42)).apply { marginEnd = dp(6) })
        return button
    }

    private fun chip(color: Int) = GradientDrawable().apply { setColor(color); cornerRadius = dp(10).toFloat() }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    companion object {
        const val EXTRA_ID = "computer"
        const val EXTRA_PASSWORD = "password"
        private const val SURFACE = 0xFF1A1F27.toInt()
        private const val ACCENT = 0xFF1E5BFF.toInt()
    }
}
