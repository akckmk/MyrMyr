package app.myrmyr.sender

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.net.Inet4Address

/** Finds Macs running MyrMyr on the same Wi-Fi via Bonjour (DNS-SD). */
class ReceiverDiscovery(context: Context, private val onChange: (List<Receiver>) -> Unit) {
    data class Receiver(val name: String, val host: String, val port: Int)

    private val nsd = context.getSystemService(NsdManager::class.java)!!
    private val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val found = LinkedHashMap<String, Receiver>()
    private val pending = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var listener: NsdManager.DiscoveryListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null

    fun start() {
        if (listener != null) return
        multicastLock = wifi?.createMulticastLock("myrmyr")?.apply {
            setReferenceCounted(false)
            acquire()
        }
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                Log.w(TAG, "Discovery failed: $errorCode")
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) {
                main.post { pending.addLast(info); resolveNext() }
            }
            override fun onServiceLost(info: NsdServiceInfo) {
                main.post {
                    if (found.remove(info.serviceName) != null) publish()
                }
            }
        }
        listener = l
        try {
            nsd.discoverServices(Protocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l)
        } catch (e: Exception) {
            Log.w(TAG, "Discovery unavailable", e)
            listener = null
        }
    }

    fun stop() {
        listener?.let { try { nsd.stopServiceDiscovery(it) } catch (_: Exception) {} }
        listener = null
        multicastLock?.release()
        multicastLock = null
        pending.clear()
    }

    // Older Android versions can only resolve one service at a time, so resolve in turn.
    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving || listener == null) return
        val next = pending.removeFirstOrNull() ?: return
        resolving = true
        nsd.resolveService(next, object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                main.post { resolving = false; resolveNext() }
            }
            override fun onServiceResolved(info: NsdServiceInfo) {
                val address = info.host
                val host = when (address) {
                    is Inet4Address -> address.hostAddress
                    null -> null
                    else -> address.hostAddress?.substringBefore('%')
                }
                main.post {
                    resolving = false
                    if (host != null) {
                        found[info.serviceName] = Receiver(info.serviceName, host, info.port)
                        publish()
                    }
                    resolveNext()
                }
            }
        })
    }

    private fun publish() = onChange(found.values.toList())

    companion object { private const val TAG = "MyrMyr" }
}
