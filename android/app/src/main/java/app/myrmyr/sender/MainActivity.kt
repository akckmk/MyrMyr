package app.myrmyr.sender

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.InputType
import android.util.TypedValue
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

/**
 * The phone screen: pick a Mac (found automatically, or typed in for VPN use),
 * then tap Start. The UI is built in code to keep the app dependency-free.
 */
class MainActivity : Activity() {
    private lateinit var statusText: TextView
    private lateinit var receiverList: LinearLayout
    private lateinit var emptyText: TextView
    private lateinit var hostField: EditText
    private lateinit var portField: EditText
    private lateinit var pinField: EditText
    private lateinit var audioBox: CheckBox
    private lateinit var hdBox: CheckBox
    private lateinit var controlBox: CheckBox
    private lateinit var controlStatus: TextView
    private lateinit var controlButton: Button
    private lateinit var restrictedHelp: TextView
    private lateinit var actionButton: Button
    private lateinit var discovery: ReceiverDiscovery

    private val prefs by lazy { getSharedPreferences("myrmyr", MODE_PRIVATE) }
    private val stateListener: () -> Unit = { render() }
    private val controlListener: () -> Unit = { runOnUiThread { renderControl() } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(buildUi())
        discovery = ReceiverDiscovery(this) { showReceivers(it) }
        hostField.setText(prefs.getString("host", ""))
        portField.setText(prefs.getInt("port", Protocol.DEFAULT_PORT).toString())
        pinField.setText(prefs.getString("pin", ""))
        audioBox.isChecked = prefs.getBoolean("audio", true)
        hdBox.isChecked = prefs.getBoolean("hd", true)
        controlBox.isChecked = prefs.getBoolean("control", true)
    }

    override fun onStart() {
        super.onStart()
        MirrorState.addListener(stateListener)
        ControlService.addListener(controlListener)
        discovery.start()
        render()
        renderControl()
    }

    override fun onStop() {
        MirrorState.removeListener(stateListener)
        ControlService.removeListener(controlListener)
        discovery.stop()
        super.onStop()
    }

    // ---- starting and stopping ----

    private fun onActionTapped() {
        if (MirrorState.isActive) {
            MirrorService.stop(this)
            return
        }
        val host = hostField.text.toString().trim()
        if (host.isEmpty()) {
            MirrorState.update(MirrorState.Status.ERROR, "Pick a Mac above or type its address.")
            return
        }
        savePrefs()
        val wanted = mutableListOf<String>()
        if (audioBox.isChecked && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            wanted += Manifest.permission.RECORD_AUDIO
        }
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            wanted += Manifest.permission.POST_NOTIFICATIONS
        }
        if (wanted.isNotEmpty()) requestPermissions(wanted.toTypedArray(), REQUEST_PERMISSIONS)
        else askForScreenCapture()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_PERMISSIONS) return
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            audioBox.isChecked = false // mirror without sound rather than not at all
        }
        askForScreenCapture()
    }

    private fun askForScreenCapture() {
        val manager = getSystemService(MediaProjectionManager::class.java)!!
        @Suppress("DEPRECATION")
        startActivityForResult(manager.createScreenCaptureIntent(), REQUEST_CAPTURE)
    }

    @Deprecated("Activity result API from android.app.Activity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_CAPTURE) return
        if (resultCode != RESULT_OK || data == null) {
            MirrorState.update(MirrorState.Status.IDLE, "Screen sharing was cancelled.")
            return
        }
        val hd = hdBox.isChecked
        val intent = Intent(this, MirrorService::class.java)
            .setAction(MirrorService.ACTION_START)
            .putExtra(MirrorService.EXTRA_RESULT_CODE, resultCode)
            .putExtra(MirrorService.EXTRA_RESULT_DATA, data)
            .putExtra(MirrorService.EXTRA_HOST, hostField.text.toString().trim())
            .putExtra(MirrorService.EXTRA_PORT, portField.text.toString().toIntOrNull() ?: Protocol.DEFAULT_PORT)
            .putExtra(MirrorService.EXTRA_PIN, pinField.text.toString().trim())
            .putExtra(MirrorService.EXTRA_AUDIO, audioBox.isChecked)
            .putExtra(MirrorService.EXTRA_MAX_SIZE, if (hd) 1920 else 1280)
            .putExtra(MirrorService.EXTRA_BITRATE, if (hd) 8_000_000 else 4_000_000)
            .putExtra(MirrorService.EXTRA_CONTROL, controlBox.isChecked)
        startForegroundService(intent)
    }

    private fun savePrefs() {
        prefs.edit()
            .putString("host", hostField.text.toString().trim())
            .putInt("port", portField.text.toString().toIntOrNull() ?: Protocol.DEFAULT_PORT)
            .putString("pin", pinField.text.toString().trim())
            .putBoolean("audio", audioBox.isChecked)
            .putBoolean("hd", hdBox.isChecked)
            .putBoolean("control", controlBox.isChecked)
            .apply()
    }

    // ---- rendering ----

    private fun render() {
        val active = MirrorState.isActive
        statusText.text = MirrorState.message ?: when (MirrorState.status) {
            MirrorState.Status.IDLE -> "Not mirroring"
            MirrorState.Status.CONNECTING -> "Connecting…"
            MirrorState.Status.MIRRORING -> "Mirroring"
            MirrorState.Status.ERROR -> "Something went wrong"
        }
        statusText.setTextColor(
            when (MirrorState.status) {
                MirrorState.Status.MIRRORING -> ACCENT_GREEN
                MirrorState.Status.ERROR -> ACCENT_RED
                else -> TEXT_DIM
            }
        )
        actionButton.text = if (active) "Stop mirroring" else "Start mirroring"
        actionButton.background = pill(if (active) ACCENT_RED else ACCENT)
        listOf(hostField, portField, pinField, audioBox, hdBox, controlBox).forEach { it.isEnabled = !active }
        for (i in 0 until receiverList.childCount) receiverList.getChildAt(i).isEnabled = !active
    }

    private fun renderControl() {
        val on = ControlService.isOn
        controlStatus.text = if (on) "Remote control is on. Click and type on the phone's window on the Mac."
            else "Remote control is off. To click and type on this phone from the Mac, turn on MyrMyr in Accessibility settings (under Installed apps or Downloaded apps)."
        controlStatus.setTextColor(if (on) ACCENT_GREEN else TEXT_DIM)
        controlButton.text = if (on) "Accessibility settings" else "Turn on remote control"
        restrictedHelp.visibility = if (on || Build.VERSION.SDK_INT < 33) View.GONE else View.VISIBLE
    }

    private fun openAccessibilitySettings() {
        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
    }

    private fun openAppInfo() {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
    }

    private fun showReceivers(receivers: List<ReceiverDiscovery.Receiver>) {
        receiverList.removeAllViews()
        emptyText.visibility = if (receivers.isEmpty()) View.VISIBLE else View.GONE
        for (r in receivers) {
            val row = TextView(this).apply {
                text = "${r.name}\n${r.host}:${r.port}"
                setTextColor(TEXT)
                textSize = 16f
                setPadding(dp(16), dp(12), dp(16), dp(12))
                background = card()
                isClickable = true
                setOnClickListener {
                    hostField.setText(r.host)
                    portField.setText(r.port.toString())
                    pinField.requestFocus()
                }
            }
            receiverList.addView(row, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = dp(8)
            })
        }
        render()
    }

    private fun buildUi(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(24), dp(20), dp(32))
        }
        column.addView(TextView(this).apply {
            text = "MyrMyr"
            textSize = 30f
            setTypeface(typeface, Typeface.BOLD)
            setTextColor(TEXT)
        })
        column.addView(label("Show this phone on your Mac, or control your Mac or PC from this phone."), wrap(top = 4))
        column.addView(secondaryButton("Control a computer  →") {
            startActivity(Intent(this, ComputersActivity::class.java))
        }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(52)).apply { topMargin = dp(16) })
        statusText = TextView(this).apply { textSize = 15f; setTextColor(TEXT_DIM) }
        column.addView(statusText, wrap(top = 16))

        column.addView(heading("Macs on this Wi-Fi"), wrap(top = 28))
        emptyText = label("Looking… Open MyrMyr on your Mac. If you're on a VPN, type the Mac's address below.")
        column.addView(emptyText, wrap(top = 8))
        receiverList = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        column.addView(receiverList, wrap(top = 8))

        column.addView(heading("Connect by address"), wrap(top = 24))
        column.addView(label("Use this for VPNs like Tailscale or WireGuard. The Mac shows its addresses in its window."), wrap(top = 4))
        hostField = field("Mac address, e.g. 100.101.102.103", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI)
        column.addView(hostField, wrap(top = 8))
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        portField = field("Port", InputType.TYPE_CLASS_NUMBER)
        pinField = field("PIN from the Mac", InputType.TYPE_CLASS_NUMBER)
        row.addView(portField, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { marginEnd = dp(8) })
        row.addView(pinField, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.4f))
        column.addView(row, wrap(top = 8))

        column.addView(heading("Options"), wrap(top = 24))
        audioBox = checkbox("Send phone audio")
        hdBox = checkbox("High quality (1080p, best on Wi-Fi)")
        controlBox = checkbox("Let the Mac control this phone")
        column.addView(audioBox, wrap(top = 4))
        column.addView(hdBox, wrap())
        column.addView(controlBox, wrap())

        column.addView(heading("Remote control"), wrap(top = 24))
        controlStatus = label("")
        column.addView(controlStatus, wrap(top = 4))
        restrictedHelp = label("Greyed out or \"Restricted setting\"? Android blocks this for apps installed from a file until you allow it: tap App info, then the ⋮ menu (top right), then Allow restricted settings. Then try again.").apply {
            textSize = 13f
            isClickable = true
            setOnClickListener { openAppInfo() }
        }
        column.addView(restrictedHelp, wrap(top = 6))
        val controlRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        controlButton = secondaryButton("Turn on remote control") { openAccessibilitySettings() }
        controlRow.addView(controlButton, LinearLayout.LayoutParams(0, dp(48), 1.4f).apply { marginEnd = dp(8) })
        controlRow.addView(secondaryButton("App info") { openAppInfo() }, LinearLayout.LayoutParams(0, dp(48), 1f))
        column.addView(controlRow, wrap(top = 10))

        actionButton = Button(this).apply {
            textSize = 17f
            setTextColor(Color.WHITE)
            isAllCaps = false
            stateListAnimator = null
            setOnClickListener { onActionTapped() }
        }
        column.addView(actionButton, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(56)).apply { topMargin = dp(28) })

        val scroll = ScrollView(this).apply {
            setBackgroundColor(BACKGROUND)
            addView(column)
        }
        if (Build.VERSION.SDK_INT >= 30) {
            // Android 15 draws apps edge to edge; keep content clear of the status bar and keyboard.
            scroll.setOnApplyWindowInsetsListener { v, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
        } else {
            scroll.fitsSystemWindows = true
        }
        return scroll
    }

    private fun heading(text: String) = TextView(this).apply {
        this.text = text
        textSize = 13f
        isAllCaps = true
        letterSpacing = 0.08f
        setTypeface(typeface, Typeface.BOLD)
        setTextColor(TEXT_DIM)
    }

    private fun label(text: String) = TextView(this).apply {
        this.text = text
        textSize = 15f
        setTextColor(TEXT_DIM)
    }

    private fun field(hint: String, type: Int) = EditText(this).apply {
        this.hint = hint
        inputType = type
        isSingleLine = true
        textSize = 16f
        setTextColor(TEXT)
        setHintTextColor(0xFF6B7280.toInt())
        setPadding(dp(14), dp(12), dp(14), dp(12))
        background = card()
    }

    private fun checkbox(text: String) = CheckBox(this).apply {
        this.text = text
        textSize = 16f
        setTextColor(TEXT)
    }

    private fun secondaryButton(text: String, onClick: () -> Unit) = Button(this).apply {
        this.text = text
        textSize = 15f
        setTextColor(TEXT)
        isAllCaps = false
        stateListAnimator = null
        background = card()
        setOnClickListener { onClick() }
    }

    private fun wrap(top: Int = 0) =
        LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            topMargin = dp(top)
        }

    private fun card() = GradientDrawable().apply {
        setColor(SURFACE)
        cornerRadius = dp(12).toFloat()
    }

    private fun pill(color: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(28).toFloat()
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    companion object {
        private const val REQUEST_PERMISSIONS = 10
        private const val REQUEST_CAPTURE = 11
        private const val BACKGROUND = 0xFF0E1116.toInt()
        private const val SURFACE = 0xFF1A1F27.toInt()
        private const val TEXT = 0xFFF3F4F6.toInt()
        private const val TEXT_DIM = 0xFF9CA3AF.toInt()
        private const val ACCENT = 0xFF1E5BFF.toInt()
        private const val ACCENT_GREEN = 0xFF34D399.toInt()
        private const val ACCENT_RED = 0xFFEF4444.toInt()
    }
}
