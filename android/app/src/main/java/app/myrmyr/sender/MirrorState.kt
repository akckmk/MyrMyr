package app.myrmyr.sender

import android.os.Handler
import android.os.Looper
import java.util.concurrent.CopyOnWriteArraySet

/** App-wide mirroring status, so the screen and the notification agree. */
object MirrorState {
    enum class Status { IDLE, CONNECTING, MIRRORING, ERROR }

    @Volatile var status: Status = Status.IDLE
        private set
    @Volatile var message: String? = null
        private set

    private val listeners = CopyOnWriteArraySet<() -> Unit>()
    private val main = Handler(Looper.getMainLooper())

    fun update(status: Status, message: String?) {
        this.status = status
        this.message = message
        main.post { listeners.forEach { it() } }
    }

    fun addListener(listener: () -> Unit) { listeners.add(listener) }
    fun removeListener(listener: () -> Unit) { listeners.remove(listener) }

    val isActive: Boolean get() = status == Status.CONNECTING || status == Status.MIRRORING
}
