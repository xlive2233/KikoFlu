//! KikoFlu 端内本地配音 JNI 封装。
//!
//! 只调用 Apache-2.0 许可的 `pokka-core` 纯 CPU 运行时：
//! - `nativeInit`：加载 Pokka Mini Q8 模型包与文本前端；
//! - `nativeEncodeVoice`：把 24kHz 单声道参考人声编码为可复用的音色潜变量
//!   （PKV1 字节格式，供 Dart 落盘缓存，同一音频复用）；
//! - `nativeSpeak`：按中文文本流式合成 24kHz PCM，通过回调对象分块交给 Kotlin；
//!   回调返回 false 时立即中止当前合成（暂停/拖动/取消）。
//! - `nativeRelease`：释放全局引擎引用。

use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

use jni::objects::{JByteArray, JClass, JFloatArray, JObject, JString, JValue};
use jni::sys::{jboolean, jbyteArray, jlong, JNI_FALSE, JNI_TRUE};
use jni::JNIEnv;
use pokka_core::mimi::MimiEncoder;
use nnnoiseless::DenoiseState;
use pokka_core::{GenParams, PokkaFrontend, PokkaModel};

/// 全局引擎：模型、文本前端与懒加载的 Mimi 说话人编码器。
struct Engine {
    model: PokkaModel,
    frontend: PokkaFrontend,
    mimi: Mutex<Option<MimiEncoder>>,
    bundle_dir: PathBuf,
}

static ENGINE: OnceLock<Mutex<Option<Arc<Engine>>>> = OnceLock::new();

fn engine_slot() -> &'static Mutex<Option<Arc<Engine>>> {
    ENGINE.get_or_init(|| Mutex::new(None))
}

fn throw_error(env: &mut JNIEnv, message: impl AsRef<str>) {
    let _ = env.throw_new("java/lang/RuntimeException", message.as_ref());
}

/// 把 Java String 对象转成 Rust String；独立函数确保 JavaStr 临时引用
/// 在 JString 局部引用释放前完成所有权拷贝。
fn jstring_to_rust<'local>(env: &mut JNIEnv<'local>, obj: JObject<'local>) -> Option<String> {
    let jstr = JString::from(obj);
    let result = match env.get_string(&jstr) {
        Ok(value) => Some(value.into()),
        Err(_) => None,
    };
    result
}

/// 取出并清理当前线程挂起的 Java 异常，返回完整 Java 异常栈文本。
/// 仅用于把 JNI 回调失败的真实原因（例如 R8 改名导致的 NoSuchMethodError）
/// 原样暴露给 Kotlin / 日志；调用后 JNI 异常状态已清理。
fn take_pending_java_exception(env: &mut JNIEnv) -> Option<String> {
    if !env.exception_check().unwrap_or(false) {
        return None;
    }
    let throwable = match env.exception_occurred() {
        Ok(value) => value,
        Err(error) => {
            let _ = env.exception_clear();
            return Some(format!("读取 Java 异常失败：{error}"));
        }
    };
    let _ = env.exception_clear();

    let mut details: Option<String> = None;
    if let Ok(log_class) = env.find_class("android/util/Log") {
        if let Ok(value) = env.call_static_method(
            &log_class,
            "getStackTraceString",
            "(Ljava/lang/Throwable;)Ljava/lang/String;",
            &[JValue::Object(&throwable)],
        ) {
            if let Ok(obj) = value.l() {
                if let Some(rendered) = jstring_to_rust(env, obj) {
                    if !rendered.trim().is_empty() {
                        details = Some(rendered);
                    }
                }
            }
        }
    }
    if env.exception_check().unwrap_or(false) {
        let _ = env.exception_clear();
    }
    if details.is_none() {
        if let Ok(value) = env.call_method(
            &throwable,
            "toString",
            "()Ljava/lang/String;",
            &[],
        ) {
            if let Ok(obj) = value.l() {
                if let Some(rendered) = jstring_to_rust(env, obj) {
                    details = Some(rendered);
                }
            }
        }
    }
    if env.exception_check().unwrap_or(false) {
        let _ = env.exception_clear();
    }
    let text = details.unwrap_or_else(|| "未知 Java 异常".to_string());
    let trimmed = text.trim();
    let mut out: String = trimmed.chars().take(1600).collect();
    if trimmed.chars().count() > 1600 {
        out.push('…');
    }
    Some(out)
}

/// 把 `frames × 32` 的潜变量序列化为 PKV1：`magic(4) + frames(u32 LE) + floats(u32 LE) + f32 LE`。

/// Reference-only conservative leading/trailing silence trim. Internal natural
/// speech pauses are preserved; this helper never runs on the TTS synthesis PCM path.
fn trim_reference_silence(pcm: &[f32]) -> Vec<f32> {
    const HOP: usize = 240; // 10 ms @ 24 kHz
    const THR: f32 = 0.005;
    if pcm.len() < HOP * 2 {
        return pcm.to_vec();
    }
    let rms: Vec<f32> = pcm
        .chunks(HOP)
        .map(|chunk| {
            let len = chunk.len() as f32;
            (chunk.iter().map(|x| x * x).sum::<f32>() / len).sqrt()
        })
        .collect();
    let Some(first) = rms.iter().position(|&r| r > THR) else {
        return pcm.to_vec();
    };
    let Some(last) = rms.iter().rposition(|&r| r > THR) else {
        return pcm.to_vec();
    };
    let start = first * HOP;
    let end = ((last + 1) * HOP).min(pcm.len());
    pcm[start..end].to_vec()
}

/// nnnoiseless (BSD-3-Clause, pure-Rust RNNoise port, bundled legal weights)
/// reference-speech denoise. 24 kHz input is linearly upsampled 2x to the
/// required 48 kHz/480-sample frame, processed, then downsampled back.
fn reference_denoise_passes(level: i32) -> usize {
    match level {
        1 => 1,
        2 => 2,
        3 => 3,
        _ => 0,
    }
}

/// Reference-only RNNoise cascade: 0 off, 1 light, 2 standard, 3 strong.
/// The 24 kHz reference is upsampled once to 48 kHz, processed by 1/2/3
/// independent passes, then downsampled back to 24 kHz. No dry/wet blend.
fn denoise_reference_pcm(input: &[f32], level: i32) -> Vec<f32> {
    let passes = reference_denoise_passes(level);
    if passes == 0 || input.is_empty() {
        return input.to_vec();
    }

    let mut up: Vec<f32> = Vec::with_capacity(input.len() * 2);
    for (i, &x) in input.iter().enumerate() {
        up.push(x);
        let next = input.get(i + 1).copied().unwrap_or(x);
        up.push((x + next) * 0.5);
    }

    for _ in 0..passes {
        let mut state = DenoiseState::new();
        let mut processed: Vec<f32> = Vec::with_capacity(up.len());
        for frame in up.chunks(DenoiseState::FRAME_SIZE) {
            let mut in_frame = [0.0f32; DenoiseState::FRAME_SIZE];
            in_frame[..frame.len()].copy_from_slice(frame);
            let scaled: Vec<f32> = in_frame.iter().map(|v| v * 32_768.0).collect();
            let mut out_frame = [0.0f32; DenoiseState::FRAME_SIZE];
            state.process_frame(&mut out_frame, &scaled);
            processed.extend(out_frame.iter().take(frame.len()).map(|v| v / 32_768.0));
        }
        up = processed;
    }

    up.into_iter().step_by(2).collect()
}

/// Apply reference-side denoise/trim before Mimi speaker encoding. Order only
/// affects reference samples; synthesized TTS chunks are never processed here.
fn process_reference_pcm(input: &[f32], level: i32, trim: bool) -> Vec<f32> {
    let mut pcm = input.to_vec();
    if level > 0 {
        pcm = denoise_reference_pcm(&pcm, level);
    }
    if trim {
        pcm = trim_reference_silence(&pcm);
    }
    pcm
}

fn serialize_voice(frames: usize, latents: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(12 + latents.len() * 4);
    out.extend_from_slice(b"PKV1");
    out.extend_from_slice(&(frames as u32).to_le_bytes());
    out.extend_from_slice(&(latents.len() as u32).to_le_bytes());
    for value in latents {
        out.extend_from_slice(&value.to_le_bytes());
    }
    out
}

fn parse_voice(bytes: &[u8]) -> Result<(usize, Vec<f32>), String> {
    if bytes.len() < 12 || &bytes[0..4] != b"PKV1" {
        return Err("音色缓存文件格式无效（缺少 PKV1 标识）".to_string());
    }
    let frames = u32::from_le_bytes(bytes[4..8].try_into().unwrap()) as usize;
    let floats = u32::from_le_bytes(bytes[8..12].try_into().unwrap()) as usize;
    if frames == 0 || floats != frames * 32 || bytes.len() != 12 + floats * 4 {
        return Err(format!(
            "音色缓存文件长度异常：frames={frames}, floats={floats}, bytes={}",
            bytes.len()
        ));
    }
    let mut latents = Vec::with_capacity(floats);
    for chunk in bytes[12..].chunks_exact(4) {
        latents.push(f32::from_le_bytes(chunk.try_into().unwrap()));
    }
    Ok((frames, latents))
}

fn current_engine() -> Result<Arc<Engine>, String> {
    let slot = engine_slot()
        .lock()
        .map_err(|_| "本地引擎状态锁异常".to_string())?;
    slot.clone().ok_or_else(|| "本地语音引擎尚未初始化".to_string())
}

/// 初始化本地引擎。
#[no_mangle]
pub extern "system" fn Java_com_meteor_kikoeruflutter_PokkaNative_nativeInit<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    bundle_dir: JString<'local>,
) -> jboolean {
    let dir: String = match env.get_string(&bundle_dir) {
        Ok(value) => value.into(),
        Err(error) => {
            throw_error(&mut env, format!("读取模型目录失败：{error}"));
            return JNI_FALSE;
        }
    };
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<(), String> {
        let model = PokkaModel::from_dir(&dir, true)
            .map_err(|error| format!("加载 Pokka Mini 模型失败：{error}"))?;
        let frontend = PokkaFrontend::from_bundle_dir(&dir)
            .map_err(|error| format!("加载 Pokka 文本前端失败：{error}"))?;
        let engine = Arc::new(Engine {
            model,
            frontend,
            mimi: Mutex::new(None),
            bundle_dir: PathBuf::from(&dir),
        });
        let mut slot = engine_slot()
            .lock()
            .map_err(|_| "本地引擎状态锁异常".to_string())?;
        *slot = Some(engine);
        Ok(())
    }));
    match result {
        Ok(Ok(())) => JNI_TRUE,
        Ok(Err(message)) => {
            throw_error(&mut env, message);
            JNI_FALSE
        }
        Err(_) => {
            throw_error(&mut env, "本地语音引擎初始化发生内部错误");
            JNI_FALSE
        }
    }
}

/// 把 24kHz 单声道参考人声编码为音色缓存字节（PKV1）。
#[no_mangle]
pub extern "system" fn Java_com_meteor_kikoeruflutter_PokkaNative_nativeEncodeVoice<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    samples: JFloatArray<'local>,
    denoise_level: jni::sys::jint,
    trim_reference_silence: jboolean,
    _reference_processing_order: JString<'local>,
) -> jbyteArray {
    let len = match env.get_array_length(&samples) {
        Ok(value) => value as usize,
        Err(error) => {
            throw_error(&mut env, format!("读取参考人声长度失败：{error}"));
            return std::ptr::null_mut();
        }
    };
    if len < 12_000 {
        throw_error(
            &mut env,
            format!(
                "参考人声太短（{:.2} 秒），至少需要 0.5 秒清晰人声",
                len as f32 / 24_000.0
            ),
        );
        return std::ptr::null_mut();
    }
    // Pokka 推荐约 5 秒参考音；这里允许最多 8 秒，超出部分截断，避免输入异常长音频。
    let usable_len = len.min(24_000 * 8);
    let mut audio = vec![0.0f32; usable_len];
    if let Err(error) = env.get_float_array_region(&samples, 0, &mut audio) {
        throw_error(&mut env, format!("读取参考人声采样失败：{error}"));
        return std::ptr::null_mut();
    }
    let audio = process_reference_pcm(
        &audio,
        denoise_level,
        trim_reference_silence == JNI_TRUE,
    );

    let result = catch_unwind(AssertUnwindSafe(|| -> Result<Vec<u8>, String> {
        let engine = current_engine()?;
        let mut guard = engine
            .mimi
            .lock()
            .map_err(|_| "音色编码器锁异常".to_string())?;
        if guard.is_none() {
            let weights = engine.bundle_dir.join("model.safetensors");
            let encoder = MimiEncoder::from_file(&weights)
                .map_err(|error| format!("加载参考人声编码器失败：{error}"))?;
            *guard = Some(encoder);
        }
        let mimi = guard.as_ref().unwrap();
        let latents = mimi
            .encode(&audio)
            .map_err(|error| format!("参考人声编码失败：{error}"))?;
        if latents.is_empty() || latents.len() % 32 != 0 {
            return Err(format!("参考人声编码结果异常：latents={}", latents.len()));
        }
        let frames = latents.len() / 32;
        Ok(serialize_voice(frames, &latents))
    }));
    match result {
        Ok(Ok(bytes)) => match env.byte_array_from_slice(&bytes) {
            Ok(array) => array.into_raw(),
            Err(error) => {
                throw_error(&mut env, format!("返回音色数据失败：{error}"));
                std::ptr::null_mut()
            }
        },
        Ok(Err(message)) => {
            throw_error(&mut env, message);
            std::ptr::null_mut()
        }
        Err(_) => {
            throw_error(&mut env, "音色编码发生内部错误");
            std::ptr::null_mut()
        }
    }
}

/// 流式合成并逐块回调 Kotlin 对象的方法 `onNativeChunk(float[] samples): boolean`。
/// 返回 false 表示取消，立即停止解码。返回值为总解码步数。
#[no_mangle]
pub extern "system" fn Java_com_meteor_kikoeruflutter_PokkaNative_nativeSpeak<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    callback: JObject<'local>,
    voice_bytes: JByteArray<'local>,
    text: JString<'local>,
    language: JString<'local>,
) -> jlong {
    let voice_data = match env.convert_byte_array(&voice_bytes) {
        Ok(value) => value,
        Err(error) => {
            throw_error(&mut env, format!("读取音色缓存失败：{error}"));
            return 0;
        }
    };
    let text_value: String = match env.get_string(&text) {
        Ok(value) => value.into(),
        Err(error) => {
            throw_error(&mut env, format!("读取合成文本失败：{error}"));
            return 0;
        }
    };
    let language_value: String = match env.get_string(&language) {
        Ok(value) => value.into(),
        Err(error) => {
            throw_error(&mut env, format!("读取合成语言失败：{error}"));
            return 0;
        }
    };
    if text_value.trim().is_empty() {
        throw_error(&mut env, "合成文本为空");
        return 0;
    }

    let result = catch_unwind(AssertUnwindSafe(|| -> Result<jlong, String> {
        let engine = current_engine()?;
        if language_value == "ja" && !engine.frontend.has_ja_dict() {
            return Err("日语发音词典未就绪，请升级到 Pokka Mini v2 模型".to_string());
        }
        let (frames, latents) = parse_voice(&voice_data)?;
        let chunks = engine
            .frontend
            .split_text_for_tts(&text_value, &language_value, None, 280);
        let segments: Vec<String> = if chunks.is_empty() {
            vec![text_value.clone()]
        } else {
            chunks.into_iter().map(|(text, _)| text).collect()
        };
        let params = GenParams::default();
        let mut total_steps: usize = 0;
        let mut cancelled = false;
        let mut callback_error: Option<String> = None;

        for segment in segments {
            if cancelled {
                break;
            }
            let tokens = engine.frontend.encode(&language_value, &segment, None);
            if tokens.is_empty() {
                continue;
            }
            let mut last_error: Option<String> = None;
            let mut segment_cancelled = false;
            let stats = engine.model.stream_until(
                &tokens,
                &latents,
                frames,
                &params,
                None,
                |pcm| {
                    if pcm.is_empty() {
                        return true;
                    }
                    match env.new_float_array(pcm.len() as i32) {
                        Ok(array) => {
                            if let Err(error) = env.set_float_array_region(&array, 0, pcm) {
                                // 失败路径也必须释放本次分配创建的局部引用。
                                let _ = env.delete_local_ref(JObject::from(array));
                                last_error = Some(format!("返回合成音频块失败：{error}"));
                                return false;
                            }
                            let array_obj = JObject::from(array);
                            let outcome = match env.call_method(
                                &callback,
                                "onNativeChunk",
                                "([F)Z",
                                &[JValue::Object(&array_obj)],
                            ) {
                                Ok(value) => match value.z() {
                                    Ok(true) => Ok(true),
                                    Ok(false) => Ok(false),
                                    Err(error) => {
                                        Err(format!("读取回调取消标志失败：{error}"))
                                    }
                                },
                                Err(error) => {
                                    // 关键：call_method 失败时会留下挂起的 Java 异常。
                                    // 先取出完整异常栈并清理异常状态，再释放 float[] 局部引用。
                                    let stack = take_pending_java_exception(&mut env);
                                    let detail = match stack {
                                        Some(stack) => {
                                            format!("{error}；Java 异常栈：{stack}")
                                        }
                                        None => format!("{error}"),
                                    };
                                    Err(format!("回调播放端失败：{detail}"))
                                }
                            };
                            // 每个合成块创建的 float[] 局部引用必须在回调后立即释放，
                            // 否则长句连续合成时局部引用表会持续增长并溢出。
                            let _ = env.delete_local_ref(array_obj);
                            match outcome {
                                Ok(true) => true,
                                Ok(false) => {
                                    segment_cancelled = true;
                                    false
                                }
                                Err(error) => {
                                    last_error = Some(error);
                                    false
                                }
                            }
                        }
                        Err(error) => {
                            last_error = Some(format!("分配合成音频块失败：{error}"));
                            false
                        }
                    }
                },
            );
            total_steps += stats.steps;
            if let Some(error) = last_error {
                if env.exception_check().unwrap_or(false) {
                    // 防止 JNI 异常残留导致后续调用失败；把原因交给 Kotlin 侧处理。
                    let _ = env.exception_clear();
                }
                callback_error = Some(error);
                break;
            }
            if segment_cancelled {
                cancelled = true;
            }
            if !segment_cancelled && stats.samples == 0 {
                callback_error = Some("模型没有生成有效音频".to_string());
                break;
            }
        }
        if let Some(error) = callback_error {
            return Err(error);
        }
        // 取消时 Kotlin 侧已切换代际号，不会再播放旧音频；返回已跑步数即可。
        Ok(total_steps as jlong)
    }));

    match result {
        Ok(Ok(steps)) => steps,
        Ok(Err(message)) => {
            throw_error(&mut env, message);
            0
        }
        Err(_) => {
            throw_error(&mut env, "本地语音合成发生内部错误");
            0
        }
    }
}

/// 释放本地引擎（退出或控制器销毁时调用）。
#[no_mangle]
pub extern "system" fn Java_com_meteor_kikoeruflutter_PokkaNative_nativeRelease<'local>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
) {
    if let Ok(mut slot) = engine_slot().lock() {
        *slot = None;
    }
}


#[cfg(test)]
mod reference_audio_tests {
    use super::*;

    #[test]
    fn keeps_middle_pause_and_trims_only_edges() {
        let mut pcm = vec![0.0f32; 240];
        pcm.push(0.5);
        pcm.extend(vec![0.0f32; 240]);
        pcm.push(-0.5);
        pcm.extend(vec![0.0f32; 240]);

        let out = trim_reference_silence(&pcm);
        assert!(out.len() < pcm.len());
        assert!(out
            .windows(240)
            .any(|window| window.iter().all(|sample| *sample == 0.0)));
    }

    #[test]
    fn all_silence_and_short_reference_are_safe() {
        let silent = vec![0.0f32; 720];
        let out = trim_reference_silence(&silent);
        assert_eq!(out.len(), silent.len());
        assert!(out.iter().all(|sample| sample.is_finite()));

        let short = vec![0.1f32; 120];
        let out = trim_reference_silence(&short);
        assert_eq!(out.len(), short.len());
        assert!(out.iter().all(|sample| sample.is_finite()));
    }

    #[test]
    fn reference_denoise_uses_cascade_passes_and_preserves_pcm_shape() {
        assert_eq!(reference_denoise_passes(0), 0);
        assert_eq!(reference_denoise_passes(1), 1);
        assert_eq!(reference_denoise_passes(2), 2);
        assert_eq!(reference_denoise_passes(3), 3);

        let pcm = (0..480).map(|i| (i as f32 * 0.01).sin()).collect::<Vec<_>>();
        for level in [1, 2, 3] {
            let out = denoise_reference_pcm(&pcm, level);
            assert_eq!(out.len(), pcm.len());
            assert!(out.iter().all(|sample| sample.is_finite()));
        }
    }

    #[test]
    fn denoise_level_zero_returns_original_samples() {
        let pcm = vec![0.1f32, -0.2, 0.3, 0.05];
        assert_eq!(denoise_reference_pcm(&pcm, 0), pcm);
    }

    #[test]
    fn denoise_preserves_length_and_finite_output() {
        let pcm = (0..480).map(|i| (i as f32 * 0.01).sin()).collect::<Vec<_>>();
        let out = denoise_reference_pcm(&pcm, 2);
        assert_eq!(out.len(), pcm.len());
        assert!(out.iter().all(|sample| sample.is_finite()));
    }

    #[test]
    fn reference_processing_produces_finite_output() {
        let pcm = (0..480).map(|i| (i as f32 * 0.01).cos()).collect::<Vec<_>>();
        let out = process_reference_pcm(&pcm, 1, true);
        assert!(!out.is_empty());
        assert!(out.iter().all(|sample| sample.is_finite()));
    }
}
