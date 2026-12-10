package app.myrmyr.sender

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketTimeoutException
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** A Mac or PC this phone can control. */
data class Computer(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val host: String,
    val port: Int = DesktopClient.DEFAULT_PORT,
    /** SHA-256 of the computer's certificate, remembered the first time we sign in. */
    val fingerprint: String = "",
    val macs: List<String> = emptyList(),
    val broadcast: String = "",
    val lastIp: String = "",
    /** "windows" or "mac" */
    val os: String = "",
    /** The password, encrypted with a key that never leaves this phone's secure hardware. */
    val secret: String = "",
) {
    val isMac get() = os == "mac"
    val canWake get() = macs.isNotEmpty()
}

/** The saved computers (in the app's private storage). */
class ComputerStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("computers", Context.MODE_PRIVATE)

    fun all(): List<Computer> {
        val array = JSONArray(prefs.getString("list", "[]"))
        return (0 until array.length()).map { i ->
            val o = array.getJSONObject(i)
            val macs = o.optJSONArray("macs") ?: JSONArray()
            Computer(
                id = o.getString("id"), name = o.getString("name"), host = o.getString("host"),
                port = o.optInt("port", DesktopClient.DEFAULT_PORT), fingerprint = o.optString("fingerprint"),
                macs = (0 until macs.length()).map { macs.getString(it) }, broadcast = o.optString("broadcast"),
                lastIp = o.optString("lastIp"), os = o.optString("os"), secret = o.optString("secret"),
            )
        }
    }

    fun find(id: String) = all().firstOrNull { it.id == id }

    fun save(computer: Computer) {
        val list = all().toMutableList()
        val i = list.indexOfFirst { it.id == computer.id }
        if (i >= 0) list[i] = computer else list += computer
        write(list)
    }

    fun remove(id: String) = write(all().filter { it.id != id })

    private fun write(list: List<Computer>) {
        val array = JSONArray()
        for (c in list) {
            array.put(JSONObject().put("id", c.id).put("name", c.name).put("host", c.host).put("port", c.port)
                .put("fingerprint", c.fingerprint).put("macs", JSONArray(c.macs)).put("broadcast", c.broadcast)
                .put("lastIp", c.lastIp).put("os", c.os).put("secret", c.secret))
        }
        prefs.edit().putString("list", array.toString()).apply()
    }

    // ---- passwords: AES-GCM with a key held in the Android Keystore ----

    fun encrypt(password: String): String = try {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key()) }
        Base64.encodeToString(cipher.iv + cipher.doFinal(password.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
    } catch (_: Exception) { "" }

    fun decrypt(secret: String): String? = try {
        val raw = Base64.decode(secret, Base64.DEFAULT)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, raw, 0, 12))
        }
        String(cipher.doFinal(raw, 12, raw.size - 12), Charsets.UTF_8)
    } catch (_: Exception) { null }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
        }.generateKey()
    }

    private companion object { const val KEY_ALIAS = "myrmyr-computers" }
}

/** Finding computers on this Wi-Fi, and switching on ones that are off. Blocking: call off the main thread. */
object ComputerNetwork {
    /** Shouts "who's there?" on the Wi-Fi and collects the computers that answer. */
    fun discover(millis: Int = 1500): List<Computer> {
        val found = LinkedHashMap<String, Computer>()
        try {
            DatagramSocket().use { socket ->
                socket.broadcast = true
                socket.soTimeout = 250
                val probe = "MYRMYR-DISCOVER 1".toByteArray()
                socket.send(DatagramPacket(probe, probe.size, InetAddress.getByName("255.255.255.255"), DesktopClient.DISCOVERY_PORT))
                val deadline = System.currentTimeMillis() + millis
                val buffer = ByteArray(4096)
                while (System.currentTimeMillis() < deadline) {
                    val packet = DatagramPacket(buffer, buffer.size)
                    try { socket.receive(packet) } catch (_: SocketTimeoutException) { continue }
                    try {
                        val o = JSONObject(String(packet.data, 0, packet.length, Charsets.UTF_8))
                        if (o.optString("myrmyr") != "host") continue
                        val host = packet.address.hostAddress ?: continue
                        val macs = o.optJSONArray("macs") ?: JSONArray()
                        found[host] = Computer(
                            name = o.optString("name", host), host = host, port = o.optInt("port", DesktopClient.DEFAULT_PORT),
                            macs = (0 until macs.length()).map { macs.getString(it) }, broadcast = o.optString("broadcast"),
                            lastIp = host, os = o.optString("os", "windows"),
                        )
                    } catch (_: Exception) {}
                }
            }
        } catch (_: Exception) {}
        return found.values.toList()
    }

    /** Wake-on-LAN: the "magic packet" that switches on a sleeping or shut-down PC. */
    fun wake(computer: Computer): Boolean {
        var sent = false
        val targets = listOf(computer.broadcast, "255.255.255.255", computer.lastIp, computer.host).filter { it.isNotEmpty() }.distinct()
        for (mac in computer.macs) {
            val bytes = mac.split(":", "-").mapNotNull { it.toIntOrNull(16)?.toByte() }
            if (bytes.size != 6) continue
            val packet = ByteArray(6) { 0xFF.toByte() } + (1..16).flatMap { bytes }.toByteArray()
            for (target in targets) for (port in listOf(9, 7)) {
                try {
                    DatagramSocket().use { s ->
                        s.broadcast = true
                        s.send(DatagramPacket(packet, packet.size, InetAddress.getByName(target), port))
                    }
                    sent = true
                } catch (_: Exception) {}
            }
        }
        return sent
    }
}
