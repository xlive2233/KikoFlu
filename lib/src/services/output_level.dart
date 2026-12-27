// 纯计算：主声道有效输出音量（用户音量 × 增益 × duck 压低系数）。
//
// 与 [AudioPlayerService] 的平台分支保持一致，抽成无副作用函数便于单元测试。
// 公共入口签名保持不变，控制器与 provider 后续继续依赖
// `setVolume / updateAudioGain / setDuckVolume / restoreDuckVolume`。

import "dart:math" as math;

import "../models/audio_gain_settings.dart";

/// 受支持的输出平台分类。
enum OutputPlatform {
  /// Android（LoudnessEnhancer 负责正向放大，setVolume 只做衰减）。
  android,

  /// Windows / Linux（media_kit / WASAPI），增益全程走乘法衰减链。
  desktop,

  /// iOS / macOS（AVPlayer 天花板 1.0，仅衰减增益生效）。
  apple,
}

/// 计算给定状态下传给 just_audio `AudioPlayer.setVolume` 的有效音量。
///
/// 参数：
/// - [userVolume]：用户音量，0.0–1.0；
/// - [duckFactor]：配音压低系数，1.0 不压低，0.0 完全静音；
/// - [gainDecibels]：全局增益（分贝），未经归一化也可传入；
/// - [passthrough]：直通模式开启时忽略增益，等同于 0 dB；
/// - [platform]：输出平台，决定增益是否允许正向放大。
///
/// 约束：当 [duckFactor] 为 0.0 时，结果恒为精确 0.0，不受用户音量、
/// 增益、直通或平台影响。
double computeEffectiveOutputVolume({
  required double userVolume,
  required double duckFactor,
  required double gainDecibels,
  bool passthrough = false,
  OutputPlatform platform = OutputPlatform.desktop,
}) {
  final user = userVolume.clamp(0.0, 1.0).toDouble();
  final duck = duckFactor.clamp(0.0, 1.0).toDouble();

  // duck 0.0：整链必须输出精确静音，禁止任何近似残留。
  if (duck == 0.0) return 0.0;

  final normalizedGain = passthrough
      ? AudioGainSettings.defaultDecibels
      : AudioGainSettings.normalize(gainDecibels);

  final double baseVolume;
  switch (platform) {
    case OutputPlatform.android:
      // 正向增益由 LoudnessEnhancer 承担；负增益才进入音量乘法链。
      baseVolume = normalizedGain < 0
          ? user * AudioGainSettings.linearMultiplier(normalizedGain)
          : user;
      break;
    case OutputPlatform.apple:
      // AVPlayer 不能超过原生 1.0 上限，只取衰减部分。
      baseVolume = user *
          AudioGainSettings.linearMultiplier(math.min(normalizedGain, 0));
      break;
    case OutputPlatform.desktop:
      baseVolume = user * AudioGainSettings.linearMultiplier(normalizedGain);
      break;
  }

  final effective = baseVolume * duck;
  return effective.clamp(0.0, 1.0).toDouble();
}

/// Android LoudnessEnhancer 目标增益（仅取非负分贝；负增益交给音量链）。
double androidEnhancerTargetGain(double gainDecibels) {
  final normalized = AudioGainSettings.normalize(gainDecibels);
  return math.max(normalized, 0);
}

/// Android LoudnessEnhancer 是否需要启用。
bool androidEnhancerEnabled(double gainDecibels) =>
    AudioGainSettings.normalize(gainDecibels) > 0;
