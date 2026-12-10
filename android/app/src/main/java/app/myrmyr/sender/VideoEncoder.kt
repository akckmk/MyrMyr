package app.myrmyr.sender

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Bundle
import android.util.Log
import android.view.Surface

/**
 * Hardware H.264 encoder fed by a Surface. The screen is drawn into [inputSurface]
 * by a VirtualDisplay and each encoded chunk is handed to [sink].
 */
class VideoEncoder(
    val width: Int,
    val height: Int,
    bitrate: Int,
    fps: Int,
    private val sink: (type: Int, flags: Int, pts: Long, data: ByteArray) -> Unit,
) {
    private val codec: MediaCodec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    val inputSurface: Surface
    @Volatile private var running = true
    private val thread: Thread

    init {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            // Keep sending frames when the screen is still, so the Mac never looks frozen.
            setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000L)
            setInteger(MediaFormat.KEY_PRIORITY, 0) // real-time
        }
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            inputSurface = codec.createInputSurface()
            codec.start()
        } catch (e: Exception) {
            codec.release()
            throw e
        }
        thread = Thread({ drain() }, "myrmyr-video").apply { start() }
    }

    private fun drain() {
        val info = MediaCodec.BufferInfo()
        while (running) {
            val index = try {
                codec.dequeueOutputBuffer(info, 100_000)
            } catch (e: IllegalStateException) {
                break
            }
            if (index < 0) continue
            try {
                val buffer = codec.getOutputBuffer(index)
                if (buffer != null && info.size > 0) {
                    val data = ByteArray(info.size)
                    buffer.position(info.offset)
                    buffer.limit(info.offset + info.size)
                    buffer.get(data)
                    if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                        sink(Protocol.VIDEO_CONFIG, 0, 0L, data)
                    } else {
                        val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                        sink(Protocol.VIDEO_FRAME, if (key) Protocol.FLAG_KEYFRAME else 0, info.presentationTimeUs, data)
                    }
                }
                codec.releaseOutputBuffer(index, false)
            } catch (e: IllegalStateException) {
                break
            }
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
        }
    }

    fun requestKeyFrame() {
        try {
            codec.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })
        } catch (e: Exception) {
            Log.w(TAG, "Key frame request failed", e)
        }
    }

    fun release() {
        running = false
        try { thread.join(1000) } catch (_: InterruptedException) {}
        try { codec.stop() } catch (_: Exception) {}
        codec.release()
        inputSurface.release()
    }

    companion object {
        private const val TAG = "MyrMyr"

        /** Scales the screen so its long side fits [maxSize], keeping sides a multiple of 16. */
        fun fitSize(screenWidth: Int, screenHeight: Int, maxSize: Int): Pair<Int, Int> {
            val longSide = maxOf(screenWidth, screenHeight)
            val scale = if (longSide > maxSize) maxSize.toDouble() / longSide else 1.0
            val w = ((screenWidth * scale).toInt() / 16 * 16).coerceAtLeast(16)
            val h = ((screenHeight * scale).toInt() / 16 * 16).coerceAtLeast(16)
            return w to h
        }
    }
}
