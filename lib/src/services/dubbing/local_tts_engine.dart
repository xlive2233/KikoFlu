// 端内本地配音引擎端口：控制器只依赖本抽象，真实实现为 Pokka Mini，
// 本地 TTS 引擎抽象；当前版本只由 Pokka Mini 实现。
import 'dart:async';
import 'dart:typed_data';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';

/// 本地准备/下载进度回调；[progress] 为 0.0–1.0（不确定时为 null）。
typedef LocalProgressCallback = void Function(double? progress, String message);

/// 本地音色句柄：由自动切片克隆或磁盘缓存复用得到。
class LocalVoiceHandle {
  const LocalVoiceHandle({
    required this.sourceKey,
    required this.voiceKey,
    required this.voicePath,
    required this.voiceBytes,
    required this.reused,
    this.referenceText,
  });

  /// 音频身份键（如 `hash:...` / `fp:...` / `work:...:track:...`）。
  final String sourceKey;

  /// 传给原生合成层用于预取缓存隔离的稳定键。
  final String voiceKey;

  /// 磁盘音色缓存文件路径。
  final String voicePath;

  /// PKV1 音色字节；HTTP 类引擎不产出字节，传空数组即可。
  final Uint8List voiceBytes;

  /// 本次是否直接复用已有缓存（未重新克隆）。
  final bool reused;

  final String? referenceText;
}

/// 本地合成播放事件。
abstract class LocalUtteranceEvent {
  const LocalUtteranceEvent(this.utteranceId);

  final String utteranceId;
}

class LocalUtteranceStarted extends LocalUtteranceEvent {
  const LocalUtteranceStarted(super.utteranceId);
}

class LocalUtteranceDone extends LocalUtteranceEvent {
  const LocalUtteranceDone(super.utteranceId);
}

class LocalUtteranceError extends LocalUtteranceEvent {
  const LocalUtteranceError(super.utteranceId, this.message);

  final String message;
}

/// 本地配音引擎接口。
abstract class LocalTtsEngine {
  Stream<LocalUtteranceEvent> get events;

  /// 确保模型可用并完成原生引擎初始化；首次会下载/解压模型并回调进度。
  Future<void> ensureReady({LocalProgressCallback? onProgress});

  /// 自动为 [track] 准备本地音色：按音频身份复用缓存，否则提取 3–8 秒参考人声
  /// 并本地克隆后缓存。
  Future<LocalVoiceHandle> provisionVoice({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    LocalProgressCallback? onProgress,
  });

  /// 开始（或切换）当前句的流式合成与播放，同时预取 [prefetchTexts]。
  /// 调用后立即返回，播放状态通过 [events] 通知。
  Future<void> speak({
    required String text,
    required LocalVoiceHandle voice,
    required String utteranceId,
    String language = 'zh',
    List<String> prefetchTexts = const [],
    double volume = 1.0,
    double speed = 1.0,
  });

  /// 即时更新当前 TTS 播放路音量；不影响原声播放器。
  Future<void> setVolume(double volume);

  /// 即时更新当前 TTS 播放路倍速；保持音调不变，不重启当前句。
  Future<void> setPlaybackSpeed(double speed);

  /// 立即停止播放、取消未完成合成与预取。
  Future<void> stop();

  /// 释放引擎资源。
  Future<void> dispose();
}
