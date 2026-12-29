package com.meteor.kikoeruflutter

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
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

            "sliceAudioToPcm24k" -> {
                val path = call.argument<String>("path")
                val remoteUrl = call.argument<String>("url")
                val rawHeaders = call.argument<Map<*, *>>("headers")
                val headers = HashMap<String, String>()
                rawHeaders?.forEach { (key, value) ->
                    val k = key?.toString()
                    val v = value?.toString()
                    if (!k.isNullOrBlank() && v != null) headers[k] = v
                }
                val startMs = call.argument<Int>("startMs") ?: 0
                val endMs = call.argument<Int>("endMs") ?: 0
                if (path.isNullOrBlank() && remoteUrl.isNullOrBlank()) {
                    result.error("bad_args", "Missing audio path/url", null)
                    return
                }
                thread(name = "audio-slice-pcm", isDaemon = true) {
                    try {
                        val pcm = sliceToPcm24kF32(
                            path?.takeIf { it.isNotBlank() },
                            remoteUrl?.takeIf { it.isNotBlank() },
                            headers,
                            startMs,
                            endMs,
                        )
                        mainHandler.post { result.success(pcm) }
                    } catch (error: Throwable) {
                        mainHandler.post {
                            result.error("slice_failed", error.message, null)
                        }
                    }
                }
            }

            "decodeAudioToPcm16kMono" -> {
                val path = call.argument<String>("path")
                val remoteUrl = call.argument<String>("url")
                val rawHeaders = call.argument<Map<*, *>>("headers")
                val headers = HashMap<String, String>()
                rawHeaders?.forEach { (key, value) ->
                    val k = key?.toString()
                    val v = value?.toString()
                    if (!k.isNullOrBlank() && v != null) headers[k] = v
                }
                val startMs = call.argument<Int>("startMs") ?: 0
                val endMs = call.argument<Int>("endMs") ?: 0
                if (path.isNullOrBlank() && remoteUrl.isNullOrBlank()) {
                    result.error("bad_args", "Missing audio path/url", null)
                    return
                }
                thread(name = "audio-transcribe-pcm", isDaemon = true) {
                    try {
                        val pcm = decodeToPcm16kMonoS16(
                            path?.takeIf { it.isNotBlank() },
                            remoteUrl?.takeIf { it.isNotBlank() },
                            headers,
                            startMs,
                            endMs,
                        )
                        mainHandler.post { result.success(pcm) }
                    } catch (error: Throwable) {
                        mainHandler.post {
                            result.error("decode_failed", error.message, null)
                        }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    /**
     * 转录专用解码：指定区间输出 16 kHz 单声道 s16le PCM。
     *
     * 与参考音切片不同：不裁剪首尾静音、不限 8 秒；`endMs <= 0` 表示解码到音频结尾。
     * 后台线程执行，结果回到主线程回调。
     */
    private fun decodeToPcm16kMonoS16(
        path: String?,
        remoteUrl: String?,
        headers: Map<String, String>,
        startMs: Int,
        endMs: Int,
    ): ByteArray {
        val toEnd = endMs <= 0
        val decoded = decodeRawPcm(path, remoteUrl, headers, startMs, endMs, toEnd)
        val channels = decoded.channels.coerceIn(1, 2)
        val frameCount = decoded.pcm.size / (2 * channels)
        if (frameCount <= 0) return ByteArray(0)

        val mono = FloatArray(frameCount)
        for (i in 0 until frameCount) {
            var sum = 0f
            for (ch in 0 until channels) {
                val pos = (i * channels + ch) * 2
                val lo = decoded.pcm[pos].toInt() and 0xFF
                val hi = decoded.pcm[pos + 1].toInt()
                val sample = ((hi shl 8) or lo).toShort().toFloat() / 32768f
                sum += sample
            }
            mono[i] = sum / channels
        }

        val srcRate = decoded.sampleRate.coerceAtLeast(8000)
        val resampled: FloatArray
        if (srcRate == TRANSCRIBE_SAMPLE_RATE) {
            resampled = mono
        } else {
            val ratio = srcRate.toDouble() / TRANSCRIBE_SAMPLE_RATE.toDouble()
            val outLen = (mono.size / ratio).toInt().coerceAtLeast(1)
            resampled = FloatArray(outLen)
            for (i in 0 until outLen) {
                val srcPos = i * ratio
                val idx = srcPos.toInt()
                val frac = (srcPos - idx).toFloat()
                val a = mono[idx.coerceIn(0, mono.size - 1)]
                val b = mono[(idx + 1).coerceIn(0, mono.size - 1)]
                resampled[i] = a + (b - a) * frac
            }
        }

        val out = ByteArray(resampled.size * 2)
        for (i in resampled.indices) {
            val clamped = resampled[i].coerceIn(-1f, 1f)
            val sample = (clamped * 32768f).toInt().coerceIn(-32768, 32767)
            val base = i * 2
            out[base] = (sample and 0xFF).toByte()
            out[base + 1] = ((sample shr 8) and 0xFF).toByte()
        }
        return out
    }

    private data class DecodedPcm(
        val pcm: ByteArray,
        val sampleRate: Int,
        val channels: Int,
    )

    private fun sliceToWav(path: String, startMs: Int, endMs: Int): ByteArray {
        val decoded = decodePcm16(path, null, emptyMap(), startMs, endMs)
        return buildWav(decoded.pcm, decoded.sampleRate, decoded.channels)
    }

    /**
     * 把指定区间解码为 24kHz 单声道 f32 小端 PCM，并裁掉首尾静音，最多保留 8 秒。
     * 优先使用本地路径；本地未缓存时直接把远程 URL 交给 MediaExtractor 按需读取
     * HTTP Range（只拉取目标区间所需数据，不等待整首音频下载完成）。
     */
    private fun sliceToPcm24kF32(
        path: String?,
        remoteUrl: String?,
        headers: Map<String, String>,
        startMs: Int,
        endMs: Int,
    ): ByteArray {
        val decoded = decodePcm16(path, remoteUrl, headers, startMs, endMs)
        val bytes = decoded.pcm
        val channels = decoded.channels.coerceIn(1, 2)
        val frameCount = bytes.size / (2 * channels)
        if (frameCount < decoded.sampleRate / 4) {
            throw IllegalStateException("参考片段过短或解码为空")
        }
        val mono = FloatArray(frameCount)
        for (i in 0 until frameCount) {
            var sum = 0f
            for (ch in 0 until channels) {
                val pos = (i * channels + ch) * 2
                val lo = bytes[pos].toInt() and 0xFF
                val hi = bytes[pos + 1].toInt()
                val sample = ((hi shl 8) or lo).toShort().toFloat() / 32768f
                sum += sample
            }
            mono[i] = sum / channels
        }

        val srcRate = decoded.sampleRate.coerceAtLeast(8000)
        val resampled: FloatArray
        if (srcRate == TARGET_SAMPLE_RATE) {
            resampled = mono
        } else {
            val ratio = srcRate.toDouble() / TARGET_SAMPLE_RATE.toDouble()
            val outLen = (mono.size / ratio).toInt().coerceAtLeast(1)
            resampled = FloatArray(outLen)
            for (i in 0 until outLen) {
                val srcPos = i * ratio
                val idx = srcPos.toInt()
                val frac = (srcPos - idx).toFloat()
                val a = mono[idx.coerceIn(0, mono.size - 1)]
                val b = mono[(idx + 1).coerceIn(0, mono.size - 1)]
                resampled[i] = a + (b - a) * frac
            }
        }

        // 20ms 窗口能量检测，裁掉首尾静音并保留 40ms 余量。
        val window = TARGET_SAMPLE_RATE / 50
        val threshold = 0.012f
        var firstVoiced = -1
        var lastVoiced = -1
        var winStart = 0
        while (winStart + window <= resampled.size) {
            var energy = 0f
            for (i in winStart until winStart + window) {
                val v = resampled[i]
                energy += v * v
            }
            val rms = kotlin.math.sqrt(energy / window)
            if (rms >= threshold) {
                if (firstVoiced < 0) firstVoiced = winStart
                lastVoiced = winStart + window
            }
            winStart += window
        }
        val trimmed: FloatArray = if (firstVoiced >= 0 && lastVoiced > firstVoiced) {
            val pad = TARGET_SAMPLE_RATE / 25
            val start = (firstVoiced - pad).coerceAtLeast(0)
            val end = (lastVoiced + pad).coerceAtMost(resampled.size)
            resampled.copyOfRange(start, end)
        } else {
            resampled
        }
        if (trimmed.size < TARGET_SAMPLE_RATE / 2) {
            throw IllegalStateException("参考片段有效人声不足 0.5 秒")
        }
        val capped = if (trimmed.size > TARGET_SAMPLE_RATE * 8) {
            trimmed.copyOfRange(0, TARGET_SAMPLE_RATE * 8)
        } else {
            trimmed
        }
        val out = ByteArray(capped.size * 4)
        for (i in capped.indices) {
            val bits = java.lang.Float.floatToRawIntBits(capped[i])
            val base = i * 4
            out[base] = (bits and 0xFF).toByte()
            out[base + 1] = ((bits shr 8) and 0xFF).toByte()
            out[base + 2] = ((bits shr 16) and 0xFF).toByte()
            out[base + 3] = ((bits shr 24) and 0xFF).toByte()
        }
        return out
    }

    private fun decodePcm16(
        path: String?,
        remoteUrl: String?,
        headers: Map<String, String>,
        startMs: Int,
        endMs: Int,
    ): DecodedPcm {
        if (startMs < 0 || endMs <= startMs) {
            throw IllegalArgumentException("无效的切片区间: startMs=$startMs, endMs=$endMs")
        }
        return decodeRawPcm(path, remoteUrl, headers, startMs, endMs, false)
    }

    private fun decodeRawPcm(
        path: String?,
        remoteUrl: String?,
        headers: Map<String, String>,
        startMs: Int,
        endMs: Int,
        toEnd: Boolean,
    ): DecodedPcm {
        if (startMs < 0) {
            throw IllegalArgumentException("无效的切片区间: startMs=$startMs")
        }
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        var codecStarted = false
        try {
            if (!remoteUrl.isNullOrBlank()) {
                val uri = Uri.parse(remoteUrl)
                val scheme = uri.scheme?.lowercase()
                if (scheme == "file") {
                    val localPath = uri.path
                        ?: throw IllegalArgumentException("无效的本地音频 URL")
                    extractor.setDataSource(localPath)
                } else if (scheme == "http" || scheme == "https") {
                    // MediaExtractor + MediaHTTPConnection 按需发起带 Range 的请求，
                    // 只读取目标参考音区间附近的数据；Cookie 等头由调用方传入。
                    extractor.setDataSource(appContext, uri, headers)
                } else {
                    throw IllegalArgumentException("不支持的音频地址协议: $scheme")
                }
            } else if (!path.isNullOrBlank()) {
                extractor.setDataSource(path)
            } else {
                throw IllegalArgumentException("缺少音频路径或远程地址")
            }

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
            val endUs = if (toEnd) Long.MAX_VALUE else endMs * 1000L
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

            return DecodedPcm(pcm.toByteArray(), sampleRate, channelCount)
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
        private const val TARGET_SAMPLE_RATE = 24_000
        private const val TRANSCRIBE_SAMPLE_RATE = 16_000
    }
}
