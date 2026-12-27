import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/lyric/lyric_line.dart';
import '../../models/tts_provider.dart';
import '../../providers/tts_settings_provider.dart';
import 'dubbing_player.dart';
import 'reference_voice_extractor.dart';

/// 配音调度状态。
enum DubbingStatus { disabled, idle, synthesizing, playing, error }

/// 配音不可用或合成失败的具体原因，便于播放页给出简短可读提示。
enum DubbingBlockReason {
  none,
  missingApiKey,
  missingVoice,
  missingProvider,
  missingLyrics,
  synthesisFailed,
  playbackFailed,
}

/// 配音控制器对外暴露的不可变状态。
class DubbingState {
  const DubbingState({
    required this.status,
    this.activeLineIndex,
    this.activeText,
    this.errorMessage,
    this.segmentId,
    this.reason = DubbingBlockReason.none,
  });

  const DubbingState.disabled()
      : this(
          status: DubbingStatus.disabled,
          activeLineIndex: null,
          activeText: null,
          errorMessage: null,
          segmentId: null,
          reason: DubbingBlockReason.none,
        );

  const DubbingState.idle({
    this.activeLineIndex,
    this.activeText,
    this.segmentId,
    this.errorMessage,
    this.reason = DubbingBlockReason.none,
  })  : status = DubbingStatus.idle;

  final DubbingStatus status;
  final int? activeLineIndex;
  final String? activeText;
  final String? errorMessage;
  final String? segmentId;
  final DubbingBlockReason reason;

  DubbingState copyWith({
    DubbingStatus? status,
    int? activeLineIndex,
    String? activeText,
    String? errorMessage,
    String? segmentId,
    DubbingBlockReason? reason,
    bool clearActiveLine = false,
    bool clearError = false,
  }) {
    return DubbingState(
      status: status ?? this.status,
      activeLineIndex:
          clearActiveLine ? null : (activeLineIndex ?? this.activeLineIndex),
      activeText: activeText ?? this.activeText,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      segmentId: segmentId ?? this.segmentId,
      reason: reason ?? this.reason,
    );
  }
}

/// 合成服务端口：真实实现为 [DubbingSynthesizer]，测试可提供假实现。
abstract class DubbingSynthesizerPort {
  Future<File?> cachedFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format,
    double speed,
  });

  Future<File> synthesizeToFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format,
    double speed,
  });
}

/// 逐句配音调度器（方案 §3）。
///
/// 输入由 provider 层订阅主播放器流后转发：
/// - [onPosition]：播放进度（驱动激活字幕行判定、seek 跳变检测）；
/// - [onPlaying]：播放 / 暂停状态；
/// - [onTrackChanged]：切曲清理；
/// - [onLyricsChanged]：字幕列表（原文 / 译文）更新。
///
/// 副作用经端口与回调注入：配音片段走 [DubbingAudioPort]，原声压低走
/// [duckOriginalVolume] / [restoreOriginalVolume] 回调，便于单元测试隔离。
class DubbingController extends StateNotifier<DubbingState> {
  DubbingController({
    required DubbingAudioPort player,
    DubbingSynthesizerPort? synthesizer,
    this.duckOriginalVolume,
    this.restoreOriginalVolume,
    TtsSettings? initialSettings,
  })  : _player = player,
        _synthesizer = synthesizer,
        _settings = initialSettings,
        super(const DubbingState.disabled());

  final DubbingAudioPort _player;
  final DubbingSynthesizerPort? _synthesizer;
  final void Function(double duckVolume)? duckOriginalVolume;
  final VoidCallback? restoreOriginalVolume;

  TtsSettings? _settings;
  String? _remoteVoiceId;
  List<LyricLine> _displayLyrics = const [];
  List<LyricLine>? _translatedLyrics;
  bool _preferTranslated = true;

  int? _activeIndex;
  int _generation = 0;
  Duration _lastPosition = Duration.zero;
  String? _trackId;
  bool _disposed = false;

  bool get _isEnabled => _settings?.dubbingEnabled ?? false;

  /// 当前状态（供 E2E / UI 读取，避免外部直接访问受保护 state）。
  DubbingStatus get status => state.status;

  /// 当前不可用原因（供 E2E / UI 读取，避免外部直接访问受保护 state）。
  DubbingBlockReason get blockReason => state.reason;

  /// 当前简短错误提示（供 E2E / UI 读取）。
  String? get blockMessage => state.errorMessage;

  /// 刷新设置快照；总开关关闭时停止片段并恢复原声。
  ///
  /// 不传 [remoteVoiceId] 时保留当前已解析的音色，避免设置刷新把音色清空。
  void updateSettings(TtsSettings settings, {String? remoteVoiceId}) {
    final wasEnabled = _settings?.dubbingEnabled ?? false;
    _settings = settings;
    if (remoteVoiceId != null) {
      _remoteVoiceId = _normalizeVoiceId(remoteVoiceId);
    }
    if (!settings.dubbingEnabled) {
      _stopFragmentAndRestore();
      state = const DubbingState.disabled();
      return;
    }
    if (!wasEnabled) {
      // 刚开启：重置激活行，等待下一次进度回调进入当前句。
      _activeIndex = null;
    }
    // 正在合成 / 播放片段时，无关设置变更（如拖 duck 滑块）不要闪回 idle。
    final preserveActive = state.status == DubbingStatus.playing ||
        state.status == DubbingStatus.synthesizing;
    if (!preserveActive) {
      state = const DubbingState.idle();
    }
    _validateAvailability();
  }

  /// 音色列表刷新后，解析默认音色对应的远端 voiceId。
  ///
  /// 优先级：可用默认音色 → 设置记录的默认 ID → 第一个可用音色；
  /// `remoteVoiceId` 为空的 profile 不能参与选择。
  void applyProfiles(List<TtsVoiceProfile> profiles) {
    TtsVoiceProfile? profile;
    for (final p in profiles) {
      if (p.isDefault && _isUsableProfile(p)) {
        profile = p;
        break;
      }
    }
    if (profile == null) {
      final fallbackId = _settings?.defaultVoiceProfileId;
      if (fallbackId != null) {
        for (final p in profiles) {
          if (p.id == fallbackId && _isUsableProfile(p)) {
            profile = p;
            break;
          }
        }
      }
    }
    if (profile == null) {
      for (final p in profiles) {
        if (_isUsableProfile(p)) {
          profile = p;
          break;
        }
      }
    }
    _remoteVoiceId = _normalizeVoiceId(profile?.remoteVoiceId);
    if (state.status == DubbingStatus.idle) {
      _validateAvailability();
    }
  }

  bool _isUsableProfile(TtsVoiceProfile profile) =>
      _normalizeVoiceId(profile.remoteVoiceId) != null;

  /// 字幕列表更新（displayLyrics 已套时间轴偏移；译文平行列表）。
  void onLyricsChanged(
    List<LyricLine> displayLyrics,
    List<LyricLine>? translatedLyrics,
    bool preferTranslated,
  ) {
    _displayLyrics = displayLyrics;
    _translatedLyrics = translatedLyrics;
    _preferTranslated = preferTranslated;
    _activeIndex = null;
    _validateAvailability();
  }

  /// 播放进度回调。检测 seek 跳变后重新计算激活字幕行。
  void onPosition(Duration position) {
    if (_disposed || !_isEnabled) return;

    final delta = position - _lastPosition;
    final jumped = delta < Duration.zero ||
        delta.abs() > const Duration(milliseconds: 1500);
    _lastPosition = position;

    if (jumped) {
      _resetActiveLine();
    }

    final index = _findActiveIndex(position);
    if (index == null) {
      if (_activeIndex != null) _leaveLine();
      return;
    }
    if (index != _activeIndex) {
      _enterLine(index);
    }
  }

  /// 播放 / 暂停回调。暂停时停片段并恢复原声；继续时等待进度回调重播。
  void onPlaying(bool playing) {
    if (!playing) {
      _stopFragmentAndRestore();
      if (_activeIndex != null) {
        state = DubbingState.idle(
          activeLineIndex: _activeIndex,
          activeText: state.activeText,
          segmentId: state.segmentId,
        );
      }
    } else {
      _activeIndex = null;
    }
  }

  /// 切曲：停止片段、恢复原声、清空字幕与代际号，避免旧句串到新曲目。
  void onTrackChanged([Object? trackId]) {
    _trackId = trackId?.toString();
    _generation++;
    _stopFragmentAndRestore();
    _activeIndex = null;
    _displayLyrics = const [];
    _translatedLyrics = null;
    state = const DubbingState.idle();
  }

  /// 释放配音播放器并恢复原声音量。
  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _player.stop();
    restoreOriginalVolume?.call();
    super.dispose();
  }

  // ---- 内部调度 ----

  int? _findActiveIndex(Duration position) {
    for (var i = 0; i < _displayLyrics.length; i++) {
      final line = _displayLyrics[i];
      if (position >= line.startTime && position < line.endTime) return i;
    }
    return null;
  }

  String? _resolveText(int index) {
    if (index < 0 || index >= _displayLyrics.length) return null;
    String? text;
    if (_preferTranslated &&
        _translatedLyrics != null &&
        index < _translatedLyrics!.length) {
      final candidate = _translatedLyrics![index].text.trim();
      if (candidate.isNotEmpty) text = candidate;
    }
    text ??= _displayLyrics[index].text.trim();
    return isValidLyricText(text) ? text : null;
  }

  TtsProviderConfig? get _activeConfig {
    final settings = _settings;
    if (settings == null) return null;
    for (final provider in settings.providers) {
      if (provider.id == settings.activeProviderId) return provider;
    }
    return settings.providers.isEmpty ? null : settings.providers.first;
  }

  String? _normalizeVoiceId(String? voiceId) {
    if (voiceId == null) return null;
    final normalized = voiceId.trim();
    return normalized.isEmpty ? null : normalized;
  }

  String? get _activeRemoteVoiceId => _normalizeVoiceId(_remoteVoiceId);

  void _enterLine(int index) {
    final generation = ++_generation;
    _activeIndex = index;
    final text = _resolveText(index);
    final segmentId = '${_trackId ?? 'track'}-$index';

    if (text == null) {
      _stopFragmentAndRestore();
      state = DubbingState.idle(
        segmentId: segmentId,
        reason: DubbingBlockReason.missingLyrics,
        errorMessage: '当前字幕没有可用文本',
      );
      return;
    }

    final config = _activeConfig;
    final voiceId = _activeRemoteVoiceId;
    if (config == null) {
      _stopFragmentAndRestore();
      state = DubbingState.idle(
        activeLineIndex: index,
        activeText: text,
        segmentId: segmentId,
        reason: DubbingBlockReason.missingProvider,
        errorMessage: '尚未选择配音服务',
      );
      return;
    }
    if (!_hasCredentials(config)) {
      _stopFragmentAndRestore();
      state = DubbingState.idle(
        activeLineIndex: index,
        activeText: text,
        segmentId: segmentId,
        reason: DubbingBlockReason.missingApiKey,
        errorMessage: '配音未配置 Fish Audio API Key',
      );
      return;
    }
    if (voiceId == null) {
      _stopFragmentAndRestore();
      state = DubbingState.idle(
        activeLineIndex: index,
        activeText: text,
        segmentId: segmentId,
        reason: DubbingBlockReason.missingVoice,
        errorMessage: '还没有默认音色，请先克隆并保存音色',
      );
      return;
    }

    state = DubbingState(
      status: DubbingStatus.synthesizing,
      activeLineIndex: index,
      activeText: text,
      segmentId: segmentId,
    );
    _duck();
    unawaited(_startLine(generation, index, text, config, voiceId));
    _prefetchNext(generation, index, config, voiceId);
  }

  bool _hasCredentials(TtsProviderConfig config) {
    if (config.protocol != TtsProtocolType.fishAudio) return true;
    return config.apiKey.trim().isNotEmpty ||
        config.proxyToken.trim().isNotEmpty;
  }

  void _validateAvailability() {
    if (state.status != DubbingStatus.idle) return;

    final firstIndex = _firstValidIndex();
    if (_displayLyrics.isEmpty ||
        firstIndex == null ||
        _resolveText(firstIndex) == null) {
      state = const DubbingState.idle(
        reason: DubbingBlockReason.missingLyrics,
        errorMessage: '当前字幕没有可用文本',
      );
      return;
    }
    final config = _activeConfig;
    if (config == null) {
      state = const DubbingState.idle(
        reason: DubbingBlockReason.missingProvider,
        errorMessage: '尚未选择配音服务',
      );
      return;
    }
    if (!_hasCredentials(config)) {
      state = const DubbingState.idle(
        reason: DubbingBlockReason.missingApiKey,
        errorMessage: '配音未配置 Fish Audio API Key',
      );
      return;
    }
    if (_activeRemoteVoiceId == null) {
      state = const DubbingState.idle(
        reason: DubbingBlockReason.missingVoice,
        errorMessage: '还没有默认音色，请先克隆并保存音色',
      );
      return;
    }
    state = const DubbingState.idle();
  }

  int? _firstValidIndex() {
    for (var i = 0; i < _displayLyrics.length; i++) {
      if (_resolveText(i) != null) return i;
    }
    return null;
  }

  String _mapSynthesisError(Object error) {
    if (error is TtsException) {
      switch (error.statusCode) {
        case 401:
          return 'API Key 无效或已过期';
        case 402:
          return '配音额度不足，请更换模型或稍后重试';
        case 429:
          return '请求过于频繁，请稍后重试';
      }
      if (error.providerMessage != null && error.providerMessage!.isNotEmpty) {
        return error.providerMessage!.length > 40
            ? '${error.providerMessage!.substring(0, 40)}…'
            : error.providerMessage!;
      }
    }
    return '配音合成失败，请稍后重试';
  }

  Future<void> _startLine(
    int generation,
    int index,
    String text,
    TtsProviderConfig config,
    String voiceId,
  ) async {
    File? cached;
    try {
      cached = await _synthesizer!.cachedFile(
        config: config,
        remoteVoiceId: voiceId,
        text: text,
      );
    } catch (_) {
      cached = null;
    }
    if (generation != _generation || _disposed) return;

    if (cached != null) {
      try {
        await _playFragment(cached);
        state = DubbingState(
          status: DubbingStatus.playing,
          activeLineIndex: index,
          activeText: text,
          segmentId: state.segmentId,
        );
      } catch (error) {
        if (generation != _generation || _disposed) return;
        _enterPlaybackError(generation, index, text, error);
      }
      return;
    }

    try {
      final file = await _synthesizer!.synthesizeToFile(
        config: config,
        remoteVoiceId: voiceId,
        text: text,
      );
      if (generation != _generation || _disposed) return;
      await _playFragment(file);
      state = DubbingState(
        status: DubbingStatus.playing,
        activeLineIndex: index,
        activeText: text,
        segmentId: state.segmentId,
      );
    } catch (error) {
      if (generation != _generation || _disposed) return;
      // 合成失败：恢复原声，状态标记 error，但不中断原声播放。
      _stopFragmentAndRestore();
      state = DubbingState(
        status: DubbingStatus.error,
        activeLineIndex: index,
        activeText: text,
        errorMessage: _mapSynthesisError(error),
        segmentId: state.segmentId,
        reason: DubbingBlockReason.synthesisFailed,
      );
    }
  }

  void _enterPlaybackError(
    int generation,
    int index,
    String text,
    Object error,
  ) {
    _stopFragmentAndRestore();
    state = DubbingState(
      status: DubbingStatus.error,
      activeLineIndex: index,
      activeText: text,
      errorMessage: '配音片段播放失败，请检查音频文件后重试',
      segmentId: state.segmentId,
      reason: DubbingBlockReason.playbackFailed,
    );
  }

  Future<void> _prefetchNext(
    int generation,
    int currentIndex,
    TtsProviderConfig config,
    String voiceId,
  ) async {
    final ahead = _settings?.prefetchAhead ?? 1;
    if (ahead <= 0 || currentIndex + 1 >= _displayLyrics.length) return;
    final nextIndex = currentIndex + 1;
    final nextText = _resolveText(nextIndex);
    if (nextText == null) return;
    try {
      await _synthesizer?.synthesizeToFile(
        config: config,
        remoteVoiceId: voiceId,
        text: nextText,
      );
    } catch (_) {
      // 预合成失败静默跳过，不影响当前句播放。
    }
    if (generation != _generation || _disposed) return;
  }

  Future<void> _playFragment(File file) async {
    await _player.playFile(file, volume: 1.0);
  }

  void _leaveLine() {
    _stopFragmentAndRestore();
    _activeIndex = null;
    state = const DubbingState.idle();
  }

  void _resetActiveLine() {
    _generation++;
    _stopFragmentAndRestore();
    _activeIndex = null;
    state = const DubbingState.idle();
  }

  void _stopFragmentAndRestore() {
    unawaited(_player.stop());
    restoreOriginalVolume?.call();
  }

  void _duck() {
    final volume = _settings?.duckVolume ?? 0.25;
    duckOriginalVolume?.call(volume);
  }
}
