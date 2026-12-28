package com.meteor.kikoeruflutter

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.PlaybackParams
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.ArrayDeque
import java.util.LinkedHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.max

/**
 * KikoFlu 端内 Pokka Mini 配音桥。
 *
 * MethodChannel: `com.meteor.kikoeruflutter/pokka_tts`
 * 方法：
 * - `initEngine({bundleDir})`：后台加载 Pokka 模型包；
 * - `encodeVoice({samples})`：把 24kHz 单声道 f32 参考人声编码为 PKV1 音色字节；
 * - `speak({text, language, voiceBytes, voiceKey, utteranceId, prefetchTexts})`：
 *   流式合成并用独立 AudioTrack 播放；同时把后续句子预取到内存缓存；
 * - `stop()`：立即停播当前句、中止正在进行的合成并清空未完成预取。
 *
 * 事件（Kotlin → Dart via MethodChannel.invokeMethod）：
 * - `onUtteranceStarted({utteranceId})`
 * - `onUtteranceDone({utteranceId})`
 * - `onUtteranceError({utteranceId, message})`
 */
class PokkaTtsEngine private constructor(
    private val appContext: Context,
    private val messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, CHANNEL_NAME)

    private val lock = Object()
    private val speechQueue = ArrayDeque<SynthTask>()
    private val prefetchQueue = ArrayDeque<SynthTask>()
    @Volatile
    private var activeTask: SynthTask? = null
    private var workerStarted = false

    private val speechToken = AtomicLong(0L)
    private val prefetchEpoch = AtomicLong(0L)
    @Volatile
    private var engineReady = false
    @Volatile
    private var bundleDirLoaded: String? = null
    @Volatile
    private var disposed = false

    private var currentSession: PlaybackSession? = null
    @Volatile private var currentVolume: Float = 1f
    @Volatile private var currentSpeed: Float = 1f
    private var lastVoiceKey: String? = null
    private val prefetchCache = LinkedHashMap<String, FloatArray>(16, 0.75f, true)
    private var prefetchCacheBytes = 0L

    init {
        channel.setMethodCallHandler(this)
        Log.i(TAG, "Pokka 语音通道已注册")
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initEngine" -> handleInit(call, result)
            "encodeVoice" -> handleEncode(call, result)
            "speak" -> handleSpeak(call, result)
            "stop" -> {
                stopInternal()
                result.success(true)
            }
            "setVolume" -> {
                currentVolume = (call.argument<Double>("volume") ?: 1.0).toFloat().coerceIn(0f, 1f)
                currentSession?.setVolume(currentVolume)
                result.success(true)
            }
            "setPlaybackSpeed" -> {
                currentSpeed = (call.argument<Double>("speed") ?: 1.0).toFloat().coerceIn(0.25f, 2f)
                currentSession?.setSpeed(currentSpeed)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleInit(call: MethodCall, result: MethodChannel.Result) {
        val bundleDir = call.argument<String>("bundleDir")
        if (bundleDir.isNullOrBlank()) {
            result.error("bad_args", "缺少模型目录 bundleDir", null)
            return
        }
        if (engineReady && bundleDirLoaded == bundleDir) {
            result.success(true)
            return
        }
        Thread({
            try {
                val ok = PokkaNative.nativeInit(bundleDir)
                if (!ok) {
                    mainHandler.post { result.error("init_failed", "本地语音引擎初始化失败", null) }
                    return@Thread
                }
                synchronized(lock) {
                    bundleDirLoaded = bundleDir
                    engineReady = true
                    startWorkerLocked()
                }
                mainHandler.post { result.success(true) }
            } catch (error: Throwable) {
                Log.e(TAG, "Pokka 原生库加载失败", error)
                mainHandler.post {
                    result.error("init_failed", error.message ?: "本地语音引擎初始化失败", null)
                }
            }
        }, "pokka-init").start()
    }

    private fun handleEncode(call: MethodCall, result: MethodChannel.Result) {
        val denoiseLevel = call.argument<Int>("denoiseLevel") ?: 0
        val trimReferenceSilence = call.argument<Boolean>("trimReferenceSilence") ?: false
        val referenceProcessingOrder = call.argument<String>("referenceProcessingOrder") ?: "denoise_first"
        val samplesAny = call.argument<Any>("samples")
        val samples: FloatArray = when (samplesAny) {
            is FloatArray -> samplesAny
            is ByteArray -> {
                val buffer = ByteBuffer.wrap(samplesAny).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
                val array = FloatArray(buffer.remaining())
                buffer.get(array)
                array
            }
            is List<*> -> FloatArray(samplesAny.size) { i -> (samplesAny[i] as? Number)?.toFloat() ?: 0f }
            else -> {
                result.error("bad_args", "缺少参考人声采样", null)
                return
            }
        }
        if (!engineReady) {
            result.error("not_ready", "本地语音引擎尚未初始化", null)
            return
        }
        Thread({
            try {
                val voice = PokkaNative.nativeEncodeVoice(samples, denoiseLevel, trimReferenceSilence, referenceProcessingOrder)
                mainHandler.post { result.success(voice) }
            } catch (error: Throwable) {
                mainHandler.post {
                    result.error("encode_failed", error.message ?: "参考人声编码失败", null)
                }
            }
        }, "pokka-encode").start()
    }

    @Suppress("UNCHECKED_CAST")
    private fun handleSpeak(call: MethodCall, result: MethodChannel.Result) {
        if (!engineReady) {
            result.error("not_ready", "本地语音引擎尚未初始化", null)
            return
        }
        val text = call.argument<String>("text")?.trim().orEmpty()
        if (text.isEmpty()) {
            result.error("bad_args", "合成文本为空", null)
            return
        }
        val language = call.argument<String>("language")?.trim().orEmpty().ifEmpty { "zh" }
        val voiceKey = call.argument<String>("voiceKey")?.trim().orEmpty().ifEmpty { "default" }
        val utteranceId = call.argument<String>("utteranceId")?.trim().orEmpty().ifEmpty { "utt" }
        val voiceBytes: ByteArray? = call.argument<ByteArray>("voiceBytes")
        if (voiceBytes == null || voiceBytes.isEmpty()) {
            result.error("bad_args", "缺少本地音色数据", null)
            return
        }
        val volume = (call.argument<Double>("volume") ?: 1.0).toFloat().coerceIn(0f, 1f)
        val speed = (call.argument<Double>("speed") ?: 1.0).toFloat().coerceIn(0.25f, 2f)
        currentVolume = volume
        currentSpeed = speed
        val rawPrefetch = call.argument<List<*>>("prefetchTexts") ?: emptyList<Any?>()
        val prefetchTexts = rawPrefetch
            .mapNotNull { it as? String }
            .map { it.trim() }
            .filter { it.isNotEmpty() }

        val token = speechToken.incrementAndGet()
        val epoch = prefetchEpoch.incrementAndGet()

        // 先停止旧播放并取消旧合成/预取，确保不会两段叠音。
        val oldSession: PlaybackSession?
        synchronized(lock) {
            oldSession = currentSession
            currentSession = null
            // 当前句到来：立即取消正在运行的预取任务（队列内排队项与已在合成的预取都中止），
            // 保证当前句合成与首包优先，预取不抢占当前句；旧会话音频不会写入新会话。
            activeTask?.cancelRequested?.set(true)
            speechQueue.clear()
            prefetchQueue.clear()
            if (lastVoiceKey != voiceKey) {
                prefetchCache.clear()
                prefetchCacheBytes = 0L
                lastVoiceKey = voiceKey
            }
        }
        oldSession?.cancel()

        val session = PlaybackSession(utteranceId, token, currentVolume, currentSpeed)
        synchronized(lock) {
            currentSession = session
            // 高优先级：当前句。
            speechQueue.addFirst(
                SynthTask(
                    token = token,
                    epoch = epoch,
                    voiceKey = voiceKey,
                    voiceBytes = voiceBytes,
                    text = text,
                    language = language,
                    playback = session,
                    prefetchOnly = false,
                    cancelRequested = AtomicBoolean(false),
                )
            )
            // 当前句之后的若干句同时加入预取队列，按顺序合成进内存缓存。
            var added = 0
            for (nextText in prefetchTexts) {
                val key = cacheKey(voiceKey, nextText)
                val cached = synchronized(prefetchCache) { prefetchCache.containsKey(key) }
                if (cached) continue
                prefetchQueue.addLast(
                    SynthTask(
                        token = 0L,
                        epoch = epoch,
                        voiceKey = voiceKey,
                        voiceBytes = voiceBytes,
                        text = nextText,
                        language = language,
                        playback = null,
                        prefetchOnly = true,
                        cancelRequested = AtomicBoolean(false),
                    )
                )
                added++
                // 预取最多保留 3 段：优先保证当前句不卡顿，避免后台预取挤占合成线程。
                if (added >= 3) break
            }
            startWorkerLocked()
            lock.notifyAll()
        }
        result.success(true)
    }

    private fun stopInternal() {
        speechToken.incrementAndGet()
        prefetchEpoch.incrementAndGet()
        val oldSession: PlaybackSession?
        synchronized(lock) {
            oldSession = currentSession
            currentSession = null
            activeTask?.cancelRequested?.set(true)
            activeTask = null
            speechQueue.clear()
            prefetchQueue.clear()
        }
        oldSession?.cancel()
    }

    private fun startWorkerLocked() {
        if (workerStarted || disposed) return
        workerStarted = true
        Thread({ workerLoop() }, "pokka-synth-worker").apply {
            isDaemon = true
            start()
        }
    }

    private fun workerLoop() {
        while (!disposed) {
            val task: SynthTask = synchronized(lock) {
                while (!disposed && speechQueue.isEmpty() && prefetchQueue.isEmpty()) {
                    lock.wait()
                }
                if (disposed) return
                if (speechQueue.isNotEmpty()) {
                    speechQueue.removeFirst()
                } else {
                    prefetchQueue.removeFirst()
                }
            }
            activeTask = task
            try {
                if (!task.cancelRequested.get()) {
                    runTask(task)
                }
            } catch (_: Throwable) {
                // 单句任务失败不应终止整个合成工作线程；具体错误由 runTask 内分发。
            } finally {
                synchronized(lock) {
                    if (activeTask === task) activeTask = null
                }
            }
        }
    }

    private fun runTask(task: SynthTask) {
        val session = task.playback
        val key = cacheKey(task.voiceKey, task.text)

        // 预取已完成：直接播放内存中的 PCM，几乎零等待。
        if (!task.prefetchOnly) {
            val cached: FloatArray? = synchronized(prefetchCache) {
                val value = prefetchCache[key]
                value?.copyOf()
            }
            if (cached != null && cached.isNotEmpty()) {
                if (session == null || session.cancelled || task.cancelRequested.get()) return
                var offset = 0
                while (offset < cached.size) {
                    if (session.cancelled || task.cancelRequested.get() ||
                        task.token != speechToken.get()
                    ) {
                        return
                    }
                    val size = minOf(1920, cached.size - offset)
                    val chunk = FloatArray(size)
                    System.arraycopy(cached, offset, chunk, 0, size)
                    session.enqueueChunk(chunk)
                    offset += size
                }
                session.markEnd()
                return
            }
        } else {
            // 预取任务检查是否已过期/已存在。
            if (task.epoch != prefetchEpoch.get() || task.cancelRequested.get()) return
            val exists = synchronized(prefetchCache) { prefetchCache.containsKey(key) }
            if (exists) return
        }

        if (task.prefetchOnly) {
            val pieces = ArrayList<FloatArray>()
            var total = 0
            val callback = object : PokkaStreamCallback {
                override fun onNativeChunk(samples: FloatArray): Boolean {
                    try {
                        if (task.cancelRequested.get() || task.epoch != prefetchEpoch.get()) {
                            return false
                        }
                        pieces.add(samples)
                        total += samples.size
                        return true
                    } catch (error: Throwable) {
                        Log.e(TAG, "onNativeChunk 预取回调异常", error)
                        throw error
                    }
                }
            }
            try {
                PokkaNative.nativeSpeak(callback, task.voiceBytes, task.text, task.language)
            } catch (error: Throwable) {
                Log.w(TAG, "预取合成已中止：${error.message}", error)
                return
            }
            if (task.cancelRequested.get() || task.epoch != prefetchEpoch.get() || total <= 0) {
                return
            }
            val merged = FloatArray(total)
            var offset = 0
            for (piece in pieces) {
                System.arraycopy(piece, 0, merged, offset, piece.size)
                offset += piece.size
            }
            synchronized(prefetchCache) {
                prefetchCache[key] = merged
                prefetchCacheBytes += merged.size * 4L
                while (prefetchCacheBytes > MAX_PREFETCH_BYTES || prefetchCache.size > MAX_PREFETCH_ITEMS) {
                    val eldestKey = prefetchCache.keys.firstOrNull() ?: break
                    val removed = prefetchCache.remove(eldestKey)
                    prefetchCacheBytes -= (removed?.size ?: 0) * 4L
                }
            }
            return
        }

        if (session == null) return
        val speakStartMs = SystemClock.elapsedRealtime()
        var firstChunkElapsedMs = -1L
        var totalSamples = 0L
        val callback = object : PokkaStreamCallback {
            override fun onNativeChunk(samples: FloatArray): Boolean {
                try {
                    if (firstChunkElapsedMs < 0L) {
                        firstChunkElapsedMs = SystemClock.elapsedRealtime() - speakStartMs
                        Log.i(
                            TAG,
                            "Pokka 首块音频到达：${samples.size} samples，首块耗时 ${firstChunkElapsedMs}ms",
                        )
                    }
                    if (task.cancelRequested.get() || session.cancelled ||
                        task.token != speechToken.get()
                    ) {
                        return false
                    }
                    totalSamples += samples.size
                    session.enqueueChunk(samples)
                    return true
                } catch (error: Throwable) {
                    Log.e(TAG, "onNativeChunk 播放回调异常", error)
                    throw error
                }
            }
        }
        try {
            val steps = PokkaNative.nativeSpeak(
                callback,
                task.voiceBytes,
                task.text,
                task.language,
            )
            if (!task.cancelRequested.get() && !session.cancelled) {
                Log.i(
                    TAG,
                    "Pokka 合成结束：steps=$steps，音频 ${totalSamples * 1000 / SAMPLE_RATE}ms，总耗时 ${SystemClock.elapsedRealtime() - speakStartMs}ms",
                )
                if (steps <= 0) {
                    session.fail("本地合成未返回有效结果")
                } else {
                    session.markEnd()
                }
            }
        } catch (error: Throwable) {
            Log.e(TAG, "本地语音合成失败", error)
            if (!task.cancelRequested.get() && !session.cancelled) {
                session.fail(error.message ?: "本地语音合成失败")
            }
        }
    }

    private fun cacheKey(voiceKey: String, text: String): String = "$voiceKey\u0000$text"

    private fun dispatchStarted(session: PlaybackSession) {
        val token = session.token
        if (token != speechToken.get()) return
        val utteranceId = session.utteranceId
        mainHandler.post {
            // 投递到主线程后再次校验：令牌未变、会话未取消、仍是当前会话、utteranceId 一致；
            // 旧会话的延迟回调不得触发 Started，也不得提前开始下一段。
            if (token == speechToken.get() && !session.cancelled &&
                currentSession === session && session.utteranceId == utteranceId
            ) {
                channel.invokeMethod("onUtteranceStarted", mapOf("utteranceId" to utteranceId))
            }
        }
    }

    private fun dispatchDone(session: PlaybackSession) {
        val token = session.token
        if (token != speechToken.get()) return
        val utteranceId = session.utteranceId
        mainHandler.post {
            if (token == speechToken.get() && !session.cancelled &&
                currentSession === session && session.utteranceId == utteranceId
            ) {
                channel.invokeMethod("onUtteranceDone", mapOf("utteranceId" to utteranceId))
            }
        }
    }

    private fun dispatchError(session: PlaybackSession, message: String) {
        val token = session.token
        if (token != speechToken.get()) return
        val utteranceId = session.utteranceId
        mainHandler.post {
            if (token == speechToken.get() && !session.cancelled &&
                currentSession === session && session.utteranceId == utteranceId
            ) {
                channel.invokeMethod(
                    "onUtteranceError",
                    mapOf("utteranceId" to utteranceId, "message" to message),
                )
            }
        }
    }

    /** 单句播放会话：独立 AudioTrack + 独立播放线程，便于立即取消。 */
    private inner class PlaybackSession(
        val utteranceId: String,
        val token: Long,
        private var sessionVolume: Float,
        private var sessionSpeed: Float,
    ) {
        private val events = LinkedBlockingQueue<PlaybackEvent>()
        @Volatile
        var cancelled = false

        @Volatile
        private var track: AudioTrack? = null
        private var started = false
        private var totalFramesWritten = 0L

        private val thread = Thread({ playbackLoop() }, "pokka-playback").apply {
            isDaemon = true
            start()
        }

        fun enqueueChunk(samples: FloatArray) {
            if (!cancelled) events.offer(PlaybackEvent.Chunk(samples))
        }

        fun markEnd() {
            if (!cancelled) events.offer(PlaybackEvent.End)
        }

        fun fail(message: String) {
            if (!cancelled) events.offer(PlaybackEvent.Fail(message))
        }

        fun setVolume(volume: Float) {
            sessionVolume = volume.coerceIn(0f, 1f)
            try { track?.setVolume(sessionVolume) } catch (_: Throwable) {}
        }

        fun setSpeed(speed: Float) {
            sessionSpeed = speed.coerceIn(0.25f, 2f)
            try {
                track?.playbackParams = PlaybackParams().setSpeed(sessionSpeed).setPitch(1f)
            } catch (_: Throwable) {}
        }

        fun cancel() {
            if (cancelled) return
            cancelled = true
            // 先清空事件队列中的旧尾音片段（旧会话残留 PCM 不得写入新会话播放器），
            // 再 offer 一个 End 唤醒阻塞在 events.take() 的播放线程，使其退出循环并在
            // finally 中释放 AudioTrack；旧尾音不会被回放。
            events.clear()
            events.offer(PlaybackEvent.End)
            val current = track
            if (current != null) {
                try {
                    current.pause()
                    current.flush()
                } catch (_: Throwable) {
                }
            }
        }

        private fun playbackLoop() {
            try {
                while (!cancelled) {
                    val event = events.take()
                    if (cancelled) break
                    when (event) {
                        is PlaybackEvent.Chunk -> {
                            if (!ensureTrack()) {
                                if (!cancelled) dispatchError(this@PlaybackSession, "无法创建音频播放器")
                                break
                            }
                            if (!started) {
                                started = true
                                val audioTrack = track ?: break
                                audioTrack.play()
                                dispatchStarted(this@PlaybackSession)
                            }
                            val pcm = floatToPcm16(event.samples)
                            var offset = 0
                            while (offset < pcm.size && !cancelled) {
                                val count = minOf(4096, pcm.size - offset)
                                val written = track?.write(
                                    pcm,
                                    offset,
                                    count,
                                    AudioTrack.WRITE_BLOCKING,
                                ) ?: -1
                                if (written <= 0) {
                                    if (!cancelled) {
                                        dispatchError(this@PlaybackSession, "音频输出中断")
                                    }
                                    cancelled = true
                                    break
                                }
                                offset += written
                                totalFramesWritten += written
                            }
                        }

                        is PlaybackEvent.End -> {
                            if (!cancelled) {
                                if (!started) {
                                    dispatchError(this@PlaybackSession, "本地合成结果为空")
                                } else {
                                    drainPlayback()
                                    if (!cancelled) dispatchDone(this@PlaybackSession)
                                }
                            }
                            break
                        }

                        is PlaybackEvent.Fail -> {
                            if (!cancelled) dispatchError(this@PlaybackSession, event.message)
                            break
                        }
                    }
                }
            } catch (error: Throwable) {
                Log.e(TAG, "本地配音播放线程异常", error)
                if (!cancelled) {
                    dispatchError(this@PlaybackSession, error.message ?: "本地配音播放失败")
                }
            } finally {
                releaseTrack()
            }
        }

        private fun ensureTrack(): Boolean {
            if (track != null) return true
            return try {
                val minBuffer = AudioTrack.getMinBufferSize(
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
                val bufferBytes = max(minBuffer, 24_000 * 2 * 240 / 1000)
                val attributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
                val format = AudioFormat.Builder()
                    .setSampleRate(SAMPLE_RATE)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
                val created = AudioTrack.Builder()
                    .setAudioAttributes(attributes)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(bufferBytes)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                if (created.state != AudioTrack.STATE_INITIALIZED) {
                    Log.e(TAG, "AudioTrack 初始化失败：state=${created.state}, bufferBytes=$bufferBytes")
                    try {
                        created.release()
                    } catch (_: Throwable) {
                    }
                    return false
                }
                track = created
                try {
                    created.setVolume(sessionVolume)
                    created.playbackParams = PlaybackParams().setSpeed(sessionSpeed).setPitch(1f)
                } catch (_: Throwable) {}
                true
            } catch (error: Throwable) {
                Log.e(TAG, "创建 AudioTrack 失败", error)
                false
            }
        }

        private fun drainPlayback() {
            val audioTrack = track ?: return
            val deadline = SystemClock.elapsedRealtime() + 3000
            while (!cancelled && SystemClock.elapsedRealtime() < deadline) {
                val head = try {
                    audioTrack.playbackHeadPosition.toLong() and 0xFFFFFFFFL
                } catch (_: Throwable) {
                    break
                }
                if (head >= totalFramesWritten) break
                try {
                    Thread.sleep(15)
                } catch (_: InterruptedException) {
                    break
                }
            }
        }

        private fun releaseTrack() {
            val current = track
            track = null
            if (current != null) {
                try {
                    current.stop()
                } catch (_: Throwable) {
                }
                try {
                    current.release()
                } catch (_: Throwable) {
                }
            }
        }
    }

    private data class SynthTask(
        val token: Long,
        val epoch: Long,
        val voiceKey: String,
        val voiceBytes: ByteArray,
        val text: String,
        val language: String,
        val playback: PlaybackSession?,
        val prefetchOnly: Boolean,
        val cancelRequested: AtomicBoolean,
    )

    private sealed class PlaybackEvent {
        class Chunk(val samples: FloatArray) : PlaybackEvent()
        object End : PlaybackEvent()
        class Fail(val message: String) : PlaybackEvent()
    }

    private fun floatToPcm16(samples: FloatArray): ShortArray {
        val out = ShortArray(samples.size)
        for (i in samples.indices) {
            val clamped = samples[i].coerceIn(-1f, 1f)
            out[i] = (clamped * 32767f).toInt().toShort()
        }
        return out
    }

    /** 仅在真正替换引擎或进程销毁时调用；Activity 销毁路径不应调用，以免清空共享引擎上的通道 handler。 */
    fun dispose() {
        disposeInternal()
    }

    private fun disposeInternal() {
        disposed = true
        stopInternal()
        synchronized(lock) {
            lock.notifyAll()
        }
        channel.setMethodCallHandler(null)
        Log.i(TAG, "Pokka 语音通道已释放")
    }

    /** 停播当前句并清空队列；不清空 MethodChannel handler，供 Activity 销毁时调用。 */
    fun stop() {
        stopInternal()
    }

    companion object {
        const val CHANNEL_NAME = "com.meteor.kikoeruflutter/pokka_tts"
        private const val TAG = "PokkaTtsEngine"
        private const val SAMPLE_RATE = 24_000
        private const val MAX_PREFETCH_BYTES = 16L * 1024 * 1024
        private const val MAX_PREFETCH_ITEMS = 8

        @Volatile
        private var shared: PokkaTtsEngine? = null
        @Volatile
        private var sharedMessenger: BinaryMessenger? = null

        /**
         * 跨 Activity 幂等挂载：AudioServiceActivity 使用 FlutterEngineCache 共享引擎，
         * Activity 销毁/重建时 messenger 不变。同 messenger 直接复用共享实例并确保 handler
         * 仍在；messenger 变化才清理旧实例后新建。持有 applicationContext，不绑定 Activity。
         */
        fun attach(context: Context, messenger: BinaryMessenger): PokkaTtsEngine {
            synchronized(this) {
                val existing = shared
                if (existing != null && sharedMessenger === messenger) {
                    existing.channel.setMethodCallHandler(existing)
                    return existing
                }
                existing?.disposeInternal()
                val engine = PokkaTtsEngine(context.applicationContext, messenger)
                shared = engine
                sharedMessenger = messenger
                return engine
            }
        }
    }
}
