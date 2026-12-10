package app.myrmyr.sender

import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.text.InputType
import android.util.TypedValue
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast

/** The list of Macs and PCs this phone can control: saved ones, plus any found on this Wi-Fi. */
class ComputersActivity : Activity() {
    private lateinit var store: ComputerStore
    private lateinit var savedList: LinearLayout
    private lateinit var foundList: LinearLayout
    private lateinit var foundEmpty: TextView
    private lateinit var savedEmpty: TextView
    private var found: List<Computer> = emptyList()
    @Volatile private var visible = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        store = ComputerStore(this)
        setContentView(buildUi())
    }

    override fun onStart() {
        super.onStart()
        visible = true
        render()
        Thread {
            // Keep looking while this screen is open.
            while (visible) {
                val result = ComputerNetwork.discover()
                runOnUiThread { found = result; render() }
                Thread.sleep(2500)
            }
        }.start()
    }

    override fun onStop() {
        visible = false
        super.onStop()
    }

    // ---- actions ----

    private fun connect(computer: Computer) {
        val password = if (computer.secret.isEmpty()) null else store.decrypt(computer.secret)
        if (password == null) { edit(computer, connectAfter = true); return }
        startActivity(Intent(this, RemoteActivity::class.java)
            .putExtra(RemoteActivity.EXTRA_ID, computer.id)
            .putExtra(RemoteActivity.EXTRA_PASSWORD, password))
    }

    private fun wake(computer: Computer) {
        Thread {
            val sent = ComputerNetwork.wake(computer)
            runOnUiThread {
                Toast.makeText(this, if (sent) "Wake signal sent to ${computer.name}. Give it a minute, then connect." else "Couldn't send the wake signal.", Toast.LENGTH_LONG).show()
            }
        }.start()
    }

    private fun more(computer: Computer) {
        val items = mutableListOf("Edit")
        if (computer.canWake) items += "Wake (switch on)"
        items += "Remove"
        AlertDialog.Builder(this).setTitle(computer.name).setItems(items.toTypedArray()) { _, which ->
            when (items[which]) {
                "Edit" -> edit(computer, connectAfter = false)
                "Remove" -> AlertDialog.Builder(this)
                    .setMessage("Remove ${computer.name} from this phone?")
                    .setPositiveButton("Remove") { _, _ -> store.remove(computer.id); render() }
                    .setNegativeButton("Cancel", null).show()
                else -> wake(computer)
            }
        }.show()
    }

    /** Add or edit a computer. `existing` may be an unsaved one found on the Wi-Fi. */
    private fun edit(existing: Computer?, connectAfter: Boolean) {
        val name = field("Name, e.g. Office PC", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_WORDS)
        val host = field("Address, e.g. 192.168.1.20", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI)
        val port = field("Port (usually 7381)", InputType.TYPE_CLASS_NUMBER)
        val password = field("Password set on that computer", InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD)
        name.setText(existing?.name ?: "")
        host.setText(existing?.host ?: "")
        port.setText((existing?.port ?: DesktopClient.DEFAULT_PORT).toString())
        val isSaved = existing != null && store.find(existing.id) != null
        if (isSaved && existing!!.secret.isNotEmpty()) password.hint = "Password (leave empty to keep)"
        val form = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(8), dp(20), 0)
            for (f in listOf(name, host, port, password)) addView(f, wrap(top = 8))
        }
        AlertDialog.Builder(this)
            .setTitle(if (isSaved) "Edit computer" else "Add a computer")
            .setView(form)
            .setPositiveButton(if (connectAfter) "Connect" else "Save") { _, _ ->
                val address = host.text.toString().trim()
                if (address.isEmpty()) { Toast.makeText(this, "Type the computer's address.", Toast.LENGTH_SHORT).show(); return@setPositiveButton }
                val typed = password.text.toString()
                val base = existing ?: Computer(name = "", host = "")
                // A different address may be a different computer: don't carry over the old identity.
                val sameHost = base.host == address
                val saved = base.copy(
                    name = name.text.toString().trim().ifEmpty { address },
                    host = address,
                    port = port.text.toString().toIntOrNull()?.coerceIn(1, 65535) ?: DesktopClient.DEFAULT_PORT,
                    fingerprint = if (sameHost) base.fingerprint else "",
                    secret = if (typed.isEmpty()) base.secret else store.encrypt(typed),
                )
                store.save(saved)
                render()
                if (connectAfter && saved.secret.isNotEmpty()) connect(saved)
            }
            .setNegativeButton("Cancel", null)
            .show()
    }

    // ---- rendering ----

    private fun render() {
        val saved = store.all()
        savedList.removeAllViews()
        savedEmpty.visibility = if (saved.isEmpty()) View.VISIBLE else View.GONE
        for (c in saved) {
            val online = found.any { it.host == c.host || (it.macs.isNotEmpty() && it.macs.any { m -> m in c.macs }) }
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; background = card() }
            row.addView(TextView(this).apply {
                text = "${c.name}\n${c.host}${if (online) "  ·  on" else ""}"
                setTextColor(TEXT); textSize = 16f
                setPadding(dp(16), dp(12), dp(8), dp(12))
                isClickable = true
                setOnClickListener { connect(c) }
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            row.addView(TextView(this).apply {
                text = "⋯"; textSize = 22f; setTextColor(TEXT_DIM)
                setPadding(dp(16), dp(12), dp(16), dp(12))
                isClickable = true
                setOnClickListener { more(c) }
            })
            savedList.addView(row, wrap(top = 8))
        }

        val fresh = found.filter { f -> saved.none { it.host == f.host } }
        foundList.removeAllViews()
        foundEmpty.visibility = if (fresh.isEmpty()) View.VISIBLE else View.GONE
        for (c in fresh) {
            foundList.addView(TextView(this).apply {
                text = "${c.name}  (${if (c.isMac) "Mac" else "PC"})\n${c.host} · tap to add"
                setTextColor(TEXT); textSize = 16f
                setPadding(dp(16), dp(12), dp(16), dp(12))
                background = card()
                isClickable = true
                setOnClickListener { edit(c, connectAfter = true) }
            }, wrap(top = 8))
        }
    }

    private fun buildUi(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(24), dp(20), dp(32))
        }
        column.addView(TextView(this).apply {
            text = "Control a computer"; textSize = 26f
            setTypeface(typeface, Typeface.BOLD); setTextColor(TEXT)
        })
        column.addView(label("Use this phone as the screen, mouse and keyboard of your Mac or PC."), wrap(top = 4))

        column.addView(heading("Your computers"), wrap(top = 24))
        savedEmpty = label("None yet. Add one below.")
        column.addView(savedEmpty, wrap(top = 8))
        savedList = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        column.addView(savedList)

        column.addView(heading("Found on this Wi-Fi"), wrap(top = 24))
        foundEmpty = label("Looking…")
        column.addView(foundEmpty, wrap(top = 8))
        foundList = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        column.addView(foundList)

        column.addView(Button(this).apply {
            text = "Add by address"; textSize = 16f; setTextColor(Color.WHITE); isAllCaps = false
            stateListAnimator = null
            background = GradientDrawable().apply { setColor(ACCENT); cornerRadius = dp(28).toFloat() }
            setOnClickListener { edit(null, connectAfter = true) }
        }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(52)).apply { topMargin = dp(24) })

        column.addView(heading("Setting up"), wrap(top = 28))
        column.addView(label(
            "Windows PC: run MyrMyr Host on the PC once and set a password.\n\n" +
            "Mac: open MyrMyr on the Mac, go to MyrMyr > Settings, set a password under \"Control this Mac from your phone\" and allow the two permissions it asks for.\n\n" +
            "Away from home: connect this phone to your home VPN first, then use the computer's address."
        ), wrap(top = 6))

        val scroll = ScrollView(this).apply { setBackgroundColor(BACKGROUND); addView(column) }
        if (Build.VERSION.SDK_INT >= 30) {
            scroll.setOnApplyWindowInsetsListener { v, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
        } else scroll.fitsSystemWindows = true
        return scroll
    }

    private fun heading(text: String) = TextView(this).apply {
        this.text = text; textSize = 13f; isAllCaps = true; letterSpacing = 0.08f
        setTypeface(typeface, Typeface.BOLD); setTextColor(TEXT_DIM)
    }

    private fun label(text: String) = TextView(this).apply { this.text = text; textSize = 15f; setTextColor(TEXT_DIM) }

    private fun field(hint: String, type: Int) = EditText(this).apply {
        this.hint = hint; inputType = type; isSingleLine = true; textSize = 16f
    }

    private fun wrap(top: Int = 0) =
        LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(top) }

    private fun card() = GradientDrawable().apply { setColor(SURFACE); cornerRadius = dp(12).toFloat() }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    private companion object {
        const val BACKGROUND = 0xFF0E1116.toInt()
        const val SURFACE = 0xFF1A1F27.toInt()
        const val TEXT = 0xFFF3F4F6.toInt()
        const val TEXT_DIM = 0xFF9CA3AF.toInt()
        const val ACCENT = 0xFF1E5BFF.toInt()
    }
}
