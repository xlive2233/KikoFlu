import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

/// 配音片段播放端口：便于测试用假播放器替换 [DubbingPlayer]。
abstract class DubbingAudioPort {
  Future<void> playFile(File file, {double volume, double speed});
  Future<void> setSpeed(double speed);
  Future<void> stop();
  Future<void> pause();
}

/// 配音片段播放器（第二路 just_audio 实例）。
///
/// 约束（参见方案 §3 / 调研报告 §1.4）：
/// - 不注册进 `audio_service`，系统通知栏只跟随主播放器；
/// - 与主 `AudioPlayerService._player` 完全隔离，音量、进度、状态各自独立；
/// - 开始下一片段前必须先停旧片段，避免两段配音并行叠音。
///
/// 跨平台说明：本类只调用 just_audio 公开接口（setVolume / setFilePath /
/// play / pause / stop / dispose），不含 Android 专属 API。Linux 上 just_audio
/// 经 `just_audio_media_kit` 走 media_kit（初始化在 `main.dart` 的
/// `JustAudioMediaKit.ensureInitialized()`），第二路实例可直接复用，无需额外初始化。
///
/// 构造时可注入 `AudioPlayer` 工厂，便于单元测试替换为假实现。
class DubbingPlayer implements DubbingAudioPort {
  DubbingPlayer({AudioPlayer Function()? playerFactory})
      : _playerFactory = playerFactory ?? _defaultFactory;

  final AudioPlayer Function() _playerFactory;

  AudioPlayer? _player;
  File? _currentFile;
  double _volume = 1.0;
  double _speed = 1.0;
  bool _disposed = false;

  static AudioPlayer _defaultFactory() => AudioPlayer(
        handleInterruptions: false,
        androidApplyAudioAttributes: false,
      );

  AudioPlayer get _internal {
    return _player ??= _playerFactory();
  }

  /// 当前正在播放的片段文件（可能为 null）。
  File? get currentFile => _currentFile;

  /// 当前片段是否处于播放状态。
  Future<bool> get playing async => _player?.playing ?? false;

  /// 播放指定音频片段；[volume] 为配音路自身音量（0.0–1.0）。
  @override
  Future<void> playFile(File file, {double volume = 1.0, double speed = 1.0}) async {
    if (_disposed) return;
    if (!await file.exists()) {
      throw FileSystemException('配音音频文件不存在', file.path);
    }
    final length = await file.length();
    if (length == 0) {
      throw FileSystemException('配音音频文件为空', file.path);
    }
    _currentFile = file;
    _volume = volume.clamp(0.0, 1.0).toDouble();
    _speed = speed.clamp(0.25, 2.0).toDouble();
    await _internal.setVolume(_volume);
    await _internal.setSpeed(_speed);
    await _internal.setFilePath(file.path);
    await _internal.play();
  }

  /// 暂停配音片段（保留片段引用，便于继续播放）。
  @override
  Future<void> pause() async {
    if (_disposed) return;
    await _internal.pause();
  }

  /// 停止配音片段并清空当前片段引用。
  @override
  Future<void> stop() async {
    if (_disposed) return;
    await _internal.stop();
    _currentFile = null;
  }

  /// 设置配音路音量。
  Future<void> setSpeed(double speed) async {
    if (_disposed) return;
    _speed = speed.clamp(0.25, 2.0).toDouble();
    await _internal.setSpeed(_speed);
  }

  Future<void> setVolume(double volume) async {
    if (_disposed) return;
    _volume = volume.clamp(0.0, 1.0).toDouble();
    await _internal.setVolume(_volume);
  }

  /// 释放播放器资源。调用后不可再使用。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _player?.dispose();
    _player = null;
    _currentFile = null;
  }

  @visibleForTesting
  AudioPlayer? get debugPlayer => _player;
}
