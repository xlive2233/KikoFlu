package com.meteor.kikoeruflutter

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import kotlin.concurrent.thread

/**
 * 配音参考音原生切片桥。
 *
 * MethodChannel: `com.meteor.kikoeruflutter/audio_dubbing`
 * 方法 `sliceAudioToWav`：入参 `{path, startMs, endMs}`，返回 16bit PCM 封装的
 * RIFF WAV 字节数组。解码在后台线程执行，结果回到主线程回调。
 */
class AudioSliceBridge(
    context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, CHANNEL_NAME)

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "sliceAudioToWav" -> {
                val path = call.argument<String>("path")
                val startMs = call.argument<Int>("startMs") ?: 0
                val endMs = call.argument<Int>("endMs") ?: 0
                if (path.isNullOrBlank()) {
                    result.error("bad_args", "Missing audio path", null)
                    return
                }
                thread(name = "audio-slice-wav", isDaemon = true) {
                    try {
                        val wav = sliceToWav(path, startMs, endMs)
                        mainHandler.post { result.success(wav) }
                    } catch (error: Throwable) {
                        mainHandler.post {
                            result.error("slice_failed", error.message, null)
                        }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun sliceToWav(path: String, startMs: Int, endMs: Int): ByteArray {
        if (startMs < 0 || endMs <= startMs) {
            throw IllegalArgumentException("无效的切片区间: startMs=$startMs, endMs=$endMs")
        }
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        var codecStarted = false
        try {
            extractor.setDataSource(path)

            var audioTrackIndex = -1
            var format: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val trackFormat = extractor.getTrackFormat(i)
                val mime = trackFormat.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    audioTrackIndex = i
                    format = trackFormat
                    break
                }
            }
            if (audioTrackIndex < 0 || format == null) {
                throw IllegalStateException("未找到音频轨")
            }
            extractor.selectTrack(audioTrackIndex)

            var sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channelCount = format
                .getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                .coerceIn(1, 2)

            val mime = format.getString(MediaFormat.KEY_MIME)
                ?: throw IllegalStateException("音频编码格式缺失")
            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(format, null, null, 0)
            codec.start()
            codecStarted = true

            val pcm = ByteArrayOutputStream()
            val startUs = startMs * 1000L
            val endUs = endMs * 1000L
            extractor.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

            val bufferInfo = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false

            while (!outputDone) {
                if (!inputDone) {
                    val inputIndex = codec.dequeueInputBuffer(10_000)
                    if (inputIndex >= 0) {
                        val inputBuffer = codec.getInputBuffer(inputIndex)!!
                        val sampleSize = extractor.readSampleData(inputBuffer, 0)
                        if (sampleSize < 0) {
                            codec.queueInputBuffer(
                                inputIndex,
                                0,
                                0,
                                0,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            inputDone = true
                        } else {
                            val pts = extractor.sampleTime
                            if (pts >= endUs) {
                                codec.queueInputBuffer(
                                    inputIndex,
                                    0,
                                    0,
                                    pts,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                inputDone = true
                            } else {
                                codec.queueInputBuffer(inputIndex, 0, sampleSize, pts, 0)
                                extractor.advance()
                            }
                        }
                    }
                }

                val outputIndex = codec.dequeueOutputBuffer(bufferInfo, 10_000)
                when (outputIndex) {
                    MediaCodec.INFO_TRY_AGAIN_LATER -> Unit

                    MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val newFormat = codec.outputFormat
                        sampleRate = newFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        channelCount = newFormat
                            .getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                            .coerceIn(1, 2)
                    }

                    else -> {
                        if (outputIndex >= 0) {
                            val outputBuffer = codec.getOutputBuffer(outputIndex)!!
                            if (bufferInfo.size > 0) {
                                val ptsUs = bufferInfo.presentationTimeUs
                                if (ptsUs >= startUs && ptsUs < endUs) {
                                    val chunk = ByteArray(bufferInfo.size)
                                    outputBuffer.position(bufferInfo.offset)
                                    outputBuffer.get(chunk)
                                    pcm.write(chunk)
                                }
                            }
                            codec.releaseOutputBuffer(outputIndex, false)
                        }
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            outputDone = true
                        }
                    }
                }
            }

            return buildWav(pcm.toByteArray(), sampleRate, channelCount)
        } finally {
            if (codecStarted) codec?.stop()
            codec?.release()
            extractor.release()
        }
    }

    private fun buildWav(pcm: ByteArray, sampleRate: Int, channels: Int): ByteArray {
        val header = ByteArray(44)
        header.putString(0, "RIFF")
        header.putLittleEndianInt(4, 36 + pcm.size)
        header.putString(8, "WAVE")
        header.putString(12, "fmt ")
        header.putLittleEndianInt(16, 16)
        header.putLittleEndianShort(20, 1) // PCM
        header.putLittleEndianShort(22, channels)
        header.putLittleEndianInt(24, sampleRate)
        header.putLittleEndianInt(28, sampleRate * channels * 2)
        header.putLittleEndianShort(32, channels * 2)
        header.putLittleEndianShort(34, 16)
        header.putString(36, "data")
        header.putLittleEndianInt(40, pcm.size)
        return header + pcm
    }

    private fun ByteArray.putString(offset: Int, value: String) {
        val bytes = value.toByteArray(Charsets.US_ASCII)
        System.arraycopy(bytes, 0, this, offset, bytes.size)
    }

    private fun ByteArray.putLittleEndianInt(offset: Int, value: Int) {
        this[offset] = (value and 0xFF).toByte()
        this[offset + 1] = ((value shr 8) and 0xFF).toByte()
        this[offset + 2] = ((value shr 16) and 0xFF).toByte()
        this[offset + 3] = ((value shr 24) and 0xFF).toByte()
    }

    private fun ByteArray.putLittleEndianShort(offset: Int, value: Int) {
        this[offset] = (value and 0xFF).toByte()
        this[offset + 1] = ((value shr 8) and 0xFF).toByte()
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    companion object {
        const val CHANNEL_NAME = "com.meteor.kikoeruflutter/audio_dubbing"
    }
}
