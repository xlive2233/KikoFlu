package com.meteor.kikoeruflutter

/**
 * Pokka Mini 本地语音引擎 JNI 入口。
 *
 * 原生库由 third_party/pokka 的 Apache-2.0 源码（pokka-core）与薄 JNI 封装编译而来。
 * 只做纯 CPU 端侧推理，不访问网络。
 */
object PokkaNative {
    init {
        System.loadLibrary("pokka_jni")
    }

    /** 加载模型包目录（config.json / model.safetensors / 前端资源）。 */
    external fun nativeInit(bundleDir: String): Boolean

    /** 把 24kHz 单声道参考人声编码为 PKV1 音色缓存字节。 */
    external fun nativeEncodeVoice(
        samples: FloatArray,
        denoiseLevel: Int,
        trimReferenceSilence: Boolean,
        referenceProcessingOrder: String,
    ): ByteArray

    /** 流式合成中文语音，分块回调 [callback]；回调返回 false 时立即取消。返回解码步数。 */
    external fun nativeSpeak(
        callback: PokkaStreamCallback,
        voiceBytes: ByteArray,
        text: String,
        language: String,
    ): Long

    /** 释放原生引擎全局引用。 */
    external fun nativeRelease()
}

/** 原生合成音频块回调；返回 true 继续合成，返回 false 取消。 */
interface PokkaStreamCallback {
    fun onNativeChunk(samples: FloatArray): Boolean
}
