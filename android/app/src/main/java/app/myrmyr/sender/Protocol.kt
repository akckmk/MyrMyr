package app.myrmyr.sender

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException

/** Wire format shared with the Mac receiver. See docs/PROTOCOL.md. */
object Protocol {
    const val DEFAULT_PORT = 7380
    const val SERVICE_TYPE = "_myrmyr._tcp."
    const val VERSION = 1
    val MAGIC = byteArrayOf('M'.code.toByte(), 'Y'.code.toByte(), 'R'.code.toByte(), 'M'.code.toByte())

    // Phone -> Mac
    const val HELLO = 0x01
    const val VIDEO_CONFIG = 0x02
    const val VIDEO_FRAME = 0x03
    const val AUDIO_CONFIG = 0x04
    const val AUDIO_DATA = 0x05
    const val CONTROL_STATUS = 0x06
    const val BYE = 0x07

    // Mac -> phone
    const val HELLO_ACK = 0x10
    const val REQUEST_KEYFRAME = 0x11
    const val INPUT_POINTER = 0x12
    const val INPUT_SCROLL = 0x13
    const val INPUT_KEY = 0x14
    const val INPUT_TEXT = 0x15

    const val FLAG_KEYFRAME = 0x01

    /** Largest payload we accept from the Mac. Its messages are tiny. */
    private const val MAX_INCOMING = 64 * 1024

    fun write(out: DataOutputStream, packet: Packet) {
        out.writeByte(packet.type)
        out.writeByte(packet.flags)
        out.writeInt(packet.payload.size)
        out.writeLong(packet.pts)
        out.write(packet.payload)
    }

    fun read(input: DataInputStream): Packet {
        val type = input.readUnsignedByte()
        val flags = input.readUnsignedByte()
        val length = input.readInt()
        val pts = input.readLong()
        if (length < 0 || length > MAX_INCOMING) throw IOException("Bad packet length $length")
        val payload = ByteArray(length)
        input.readFully(payload)
        return Packet(type, flags, pts, payload)
    }
}

class Packet(val type: Int, val flags: Int, val pts: Long, val payload: ByteArray) {
    val isKeyFrame: Boolean get() = flags and Protocol.FLAG_KEYFRAME != 0
}
