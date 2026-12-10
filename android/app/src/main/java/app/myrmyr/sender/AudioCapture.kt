package app.myrmyr.sender

import android.annotation.SuppressLint
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection

/**
 * Captures what the phone is playing (videos, games, music) as 48 kHz stereo PCM.
 * Apps that opt out of capture (some streaming apps) stay silent; that is an
 * Android rule, not a bug.
 */
@SuppressLint("MissingPermission") // RECORD_AUDIO is checked by MainActivity before starting
class AudioCapture(
    projection: MediaProjection,
    private val sink: (data: ByteArray, pts: Long) -> Unit,
) {
    private val record: AudioRecord
    @Volatile private var running = false
    private var thread: Thread? = null

    init {
        val config = AudioPlaybackCaptureConfiguration.Builder(projection)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .build()
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
            .build()
        val minBuffer = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        record = AudioRecord.Builder()
            .setAudioFormat(format)
            .setBufferSizeInBytes(maxOf(minBuffer * 2, CHUNK_BYTES * 4))
            .setAudioPlaybackCaptureConfig(config)
            .build()
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            throw IllegalStateException("Audio capture could not start")
        }
    }

    fun start() {
        running = true
        record.startRecording()
        thread = Thread({ loop() }, "myrmyr-audio").apply { start() }
    }

    private fun loop() {
        val buffer = ByteArray(CHUNK_BYTES)
        while (running) {
            val n = record.read(buffer, 0, buffer.size)
            if (n <= 0) {
                if (n < 0) break
                continue
            }
            val frames = n / BYTES_PER_FRAME
            val pts = System.nanoTime() / 1000 - frames * 1_000_000L / SAMPLE_RATE
            sink(buffer.copyOf(n), pts)
        }
    }

    fun release() {
        running = false
        try { record.stop() } catch (_: Exception) {}
        try { thread?.join(500) } catch (_: InterruptedException) {}
        record.release()
    }

    companion object {
        const val SAMPLE_RATE = 48_000
        const val CHANNELS = 2
        private const val BYTES_PER_FRAME = 4
        private const val CHUNK_BYTES = 960 * BYTES_PER_FRAME // 20 ms
    }
}
