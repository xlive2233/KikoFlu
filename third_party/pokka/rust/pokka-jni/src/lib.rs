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
use pokka_core::{
    default_chunk_max_steps, short_chunk_silence_samples, GenParams, PokkaFrontend,
    PokkaModel, SilenceStopMonitor, StreamSilenceTrimmer,
};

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
        let (frames, latents) = parse_voice(&voice_data)?;
        let chunks = engine
            .frontend
            .split_text_for_tts(&text_value, &language_value, None, 280);
        let segments: Vec<String> = if chunks.is_empty() {
            vec![text_value.clone()]
        } else {
            chunks.into_iter().map(|(text, _)| text).collect()
        };
        // 内置最优默认生成参数（不暴露给用户设置，无持久化）：
        // - temp 0.25、eos_threshold -4.0、steps_after_eos 2、min_steps_before_eos 6、
        //   chunk_frames 4、seed 470 沿用 core 默认；
        // - max_steps 不再固定 300（约 24 秒）：在 core 按 token 缩放的基础上再取一个
        //   更紧的线性上限 min(default_chunk_max_steps(n), n*2+12 clamp(32,300))，
        //   70 token ≈ 152 步（约 12s）、40 token ≈ 92 步（约 7s），长段仍留余量；
        //   既显著压低尾音重复拖长，又不截断正常长度的句子；
        // - SilenceStopMonitor：所有分段都启用保守静音停止——单分句短句 400ms，
        //   其余分段（含合并段/长句）800ms；命中后真正停止流生成（回调返回 false），
        //   而不是只丢弃后续音频继续跑满步数；
        // - StreamSilenceTrimmer：去前导死音、裁掉尾部挂起静音（保留正常尾音与淡入淡出）。
        const SHORT_SILENCE_SAMPLES: usize = 9_600; // 400ms @24kHz
        const LONG_SILENCE_SAMPLES: usize = 19_200; // 800ms @24kHz
        let base_params = GenParams::default();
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
            let token_count = tokens.len();
            // 收紧本段最大步数：core token 缩放值与线性上限取较小者。
            let linear_cap = token_count
                .saturating_mul(2)
                .saturating_add(12)
                .clamp(32, 300);
            let mut params = base_params.clone();
            params.max_steps = default_chunk_max_steps(token_count).min(linear_cap);

            // 单分句短句用 400ms 静音阈值；其余分段（合并段/长句/多逗号句）用 800ms，
            // 避免自然句内停顿被误截。所有分段都挂载监控，覆盖长中文字幕与合并段。
            let silence_limit = match short_chunk_silence_samples(&segment, token_count) {
                Some(_) => SHORT_SILENCE_SAMPLES,
                None => LONG_SILENCE_SAMPLES,
            };
            let mut silence_monitor = Some(SilenceStopMonitor::new(silence_limit));
            // 每段独立的流式静音裁剪器；fade 5ms（120 samples @24kHz）避免边界爆音。
            let mut trimmer = StreamSilenceTrimmer::new(120);

            let mut last_error: Option<String> = None;
            let mut segment_cancelled = false;
            // 静音监控命中与 Kotlin 主动取消是两回事：命中静音停止流但不算会话取消，
            // 段尾仍正常 flush trimmer 尾垫，并继续处理后续分段。
            let mut silence_stopped = false;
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
                    // 静音停止监控：命中阈值时只保留命中位置之前的样本；命中后令流回调
                    // 返回 false 真正停止生成（不再继续跑满 max_steps），但不标记会话取消。
                    let (pcm_out, silence_hit) = match silence_monitor.as_mut() {
                        Some(monitor) => match monitor.check(pcm) {
                            Some(keep_len) => {
                                let keep = keep_len.min(pcm.len());
                                (&pcm[..keep], true)
                            }
                            None => (pcm, false),
                        },
                        None => (pcm, false),
                    };
                    if silence_hit {
                        silence_stopped = true;
                    }
                    // 流式裁剪：先压入裁剪器，再把可输出块交给回调；段尾由 finish() flush。
                    let emitted = match trimmer.push(pcm_out) {
                        Some(out) => out,
                        None => Vec::new(),
                    };
                    // 静音命中时即使本块已无保留样本，也要停止流；否则把裁剪结果交给回调。
                    if silence_hit {
                        if !emitted.is_empty() {
                            match env.new_float_array(emitted.len() as i32) {
                                Ok(array) => {
                                    if env.set_float_array_region(&array, 0, &emitted).is_ok() {
                                        let array_obj = JObject::from(array);
                                        let _ = env.call_method(
                                            &callback,
                                            "onNativeChunk",
                                            "([F)Z",
                                            &[JValue::Object(&array_obj)],
                                        );
                                        let _ = env.delete_local_ref(array_obj);
                                    } else {
                                        let _ = env.delete_local_ref(array);
                                    }
                                }
                                Err(_) => {}
                            }
                        }
                        return false;
                    }
                    if emitted.is_empty() {
                        return true;
                    }
                    match env.new_float_array(emitted.len() as i32) {
                        Ok(array) => {
                            if let Err(error) = env.set_float_array_region(&array, 0, &emitted) {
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
            // 段尾 flush 裁剪器残留尾部静音（保留 50ms 尾垫 + 淡出）；静音停止命中不属于
            // 会话取消，因此同样正常 flush 尾垫，仅 Kotlin 主动取消（segment_cancelled）才跳过。
            if let Some(tail) = trimmer.finish() {
                if !tail.is_empty() && !segment_cancelled && !cancelled {
                    match env.new_float_array(tail.len() as i32) {
                        Ok(array) => {
                            if env.set_float_array_region(&array, 0, &tail).is_ok() {
                                let array_obj = JObject::from(array);
                                let _ = env.call_method(
                                    &callback,
                                    "onNativeChunk",
                                    "([F)Z",
                                    &[JValue::Object(&array_obj)],
                                );
                                let _ = env.delete_local_ref(array_obj);
                            } else {
                                let _ = env.delete_local_ref(array);
                            }
                        }
                        Err(_) => {}
                    }
                }
            }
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
            // 静音停止命中（silence_stopped）不是错误：段尾已 flush 保留尾垫，不计入失败。
            if !segment_cancelled && !silence_stopped && stats.samples == 0 {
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
