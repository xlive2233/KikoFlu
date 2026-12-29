import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';
import '../../models/local_tts_backend.dart';
import '../../models/tts_provider.dart';
import '../../providers/tts_settings_provider.dart';
import 'dubbing_player.dart';
import 'dubbing_segment_builder.dart';
import 'local_pokka_engine.dart';
import 'local_tts_engine.dart';
import 'reference_voice_extractor.dart';

/// 配音调度状态。
enum DubbingStatus {
  disabled,
  idle,
  preparing,
  cloning,
  synthesizing,
  playing,
  paused,
  error,

  /// 当前音频没有字幕，已静默跳过（不报错、不关总开关、保持原声）。
  skipped,
}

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
    this.progress,
    this.progressMessage,
  });

  const DubbingState.disabled()
    : this(
        status: DubbingStatus.disabled,
        activeLineIndex: null,
        activeText: null,
        errorMessage: null,
        segmentId: null,
        reason: DubbingBlockReason.none,
        progress: null,
        progressMessage: null,
      );

  const DubbingState.idle({
    this.activeLineIndex,
    this.activeText,
    this.segmentId,
    this.errorMessage,
    this.reason = DubbingBlockReason.none,
    this.progress,
    this.progressMessage,
  }) : status = DubbingStatus.idle;

  final DubbingStatus status;
  final int? activeLineIndex;
  final String? activeText;
  final String? errorMessage;
  final String? segmentId;
  final DubbingBlockReason reason;

  /// 本地模型下载/准备进度 0.0–1.0（不确定时为 null）。
  final double? progress;

  /// 本地准备/克隆过程的中文提示，供播放页横幅展示。
  final String? progressMessage;

  DubbingState copyWith({
    DubbingStatus? status,
    int? activeLineIndex,
    String? activeText,
    String? errorMessage,
    String? segmentId,
    DubbingBlockReason? reason,
    double? progress,
    String? progressMessage,
    bool clearActiveLine = false,
    bool clearError = false,
    bool clearProgress = false,
  }) {
    return DubbingState(
      status: status ?? this.status,
      activeLineIndex: clearActiveLine
          ? null
          : (activeLineIndex ?? this.activeLineIndex),
      activeText: activeText ?? this.activeText,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      segmentId: segmentId ?? this.segmentId,
      reason: reason ?? this.reason,
      progress: clearProgress ? null : (progress ?? this.progress),
      progressMessage: clearProgress
          ? null
          : (progressMessage ?? this.progressMessage),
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
/// 支持两条路径：
/// - 端内本地路径（默认）：自动准备模型 → 按音频身份自动切片克隆音色 →
///   按字幕逐句本地流式合成播放，原声在整个开启会话内保持压低；
/// - 旧 Fish 云端路径（兼容）：无本地引擎或用户关闭本地配音时沿用。
///
/// 输入由 provider 层订阅主播放器流后转发：
/// - [onPosition]：播放进度（驱动激活字幕行判定、seek 跳变检测）；
/// - [onPlaying]：播放 / 暂停状态；
/// - [onTrackChanged]：切曲清理；
/// - [onLyricsChanged]：字幕列表（原文 / 译文）更新。
class DubbingController extends StateNotifier<DubbingState> {
  DubbingController({
    required DubbingAudioPort player,
    DubbingSynthesizerPort? synthesizer,
    this.duckOriginalVolume,
    this.restoreOriginalVolume,
    TtsSettings? initialSettings,
    LocalTtsEngine? localEngine,
    void Function(String message)? onFatalError,
  }) : _player = player,
       _synthesizer = synthesizer,
       _localEngine = localEngine,
       _onFatalError = onFatalError,
       _settings = initialSettings,
       super(const DubbingState.disabled()) {
    final engine = _localEngine;
    if (engine != null) {
      _localEventSub = engine.events.listen(_onLocalEvent);
    }
  }

  final DubbingAudioPort _player;
  final DubbingSynthesizerPort? _synthesizer;
  final LocalTtsEngine? _localEngine;
  final void Function(String message)? _onFatalError;
  final void Function(double duckVolume)? duckOriginalVolume;
  final VoidCallback? restoreOriginalVolume;

  TtsSettings? _settings;
  double _ttsVolume = 1.0;
  double _ttsSpeed = 1.0;
  String? _remoteVoiceId;
  List<LyricLine> _displayLyrics = const [];
  List<LyricLine>? _translatedLyrics;
  bool _preferTranslated = true;

  /// 当前曲目的字幕是否已经加载完成（即使结果为空也算完成）。
  bool _lyricsLoadCompleted = false;

  /// 当前音频因无字幕被静默跳过；保留会话开启，切到有字幕的下一首可自动恢复。
  bool _skippedNoLyrics = false;

  int? _activeIndex;
  int _generation = 0;
  Duration _lastPosition = Duration.zero;
  bool _hasPosition = false;
  bool _mainPlaying = true;
  String? _trackId;
  AudioTrack? _currentTrack;
  bool _disposed = false;

  /// 相邻短字幕合并出的配音段缓存；歌词刷新后重建，仅用于本地 Pokka 路径分段合成。
  List<DubbingSegment> _segments = const [];
  final DubbingSegmentBuilder _segmentBuilder = const DubbingSegmentBuilder();

  /// 当前正在合成/播放的合并段；null 表示单行兜底或尚未进入段。
  DubbingSegment? _activeSegment;

  /// 当前合并段是否已经收到完成事件；结束后不允许在同一时间范围内重复触发。
  bool _segmentFinished = false;

  /// 本次合成是否使用了合并文本（用于失败后回退单句）。
  bool _activeIsMerged = false;

  /// 合并段失败回退单句是否已尝试过（防无限循环）。
  bool _segmentFallbackTried = false;

  /// 整个配音会话是否处于开启状态（关闭/失败后为 false）。
  bool _sessionEnabled = false;

  // ---- 本地路径运行时 ----
  StreamSubscription<LocalUtteranceEvent>? _localEventSub;
  bool _localSessionActive = false;
  LocalVoiceHandle? _localVoice;
  String? _activeSegmentId;
  int _localSessionToken = 0;
  int? _preparingToken;
  int? _provisioningToken;
  LocalTtsBackend? _activeLocalBackend;
  Timer? _seekTimer;
  bool _seekPending = false;

  // 本地自动准备阶段的等待兜底：等待音频或字幕时定时重试，超时明确报错，
  // 避免字幕回灌丢失后永远停在“正在等待字幕加载后自动克隆音色…”。
  static const int _provisionRetryIntervalMs = 500;
  static const int _waitTrackMaxTicks = 16; // 8 秒
  static const int _waitLyricsMaxTicks = 30; // 15 秒
  Timer? _provisionRetryTimer;
  bool? _provisionWaitForTrack; // true=等音频信息；false=等字幕
  int _provisionWaitTicks = 0;

  // 无字幕“已跳过”轻提示只短暂显示，1.5 秒后状态自动回到正常 idle，
  // 不常驻播放页，也不使用进度条/Snackbar。
  Timer? _skipHintTimer;
  static const Duration _skipHintDuration = Duration(milliseconds: 1500);

  bool get _isEnabled => _sessionEnabled;

  bool get _useLocal =>
      _localEngine != null && (_settings?.useLocalEngine ?? false);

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
    if (_disposed) return;
    final wasEnabled = _sessionEnabled;
    final prevUseLocal = _useLocal;
    final prevBackend = _activeLocalBackend;
    _settings = settings;
    _ttsVolume = settings.ttsVolume.clamp(0.0, 1.0).toDouble();
    _localEngine?.setVolume(_ttsVolume);
    if (remoteVoiceId != null) {
      _remoteVoiceId = _normalizeVoiceId(remoteVoiceId);
    }
    if (!settings.dubbingEnabled) {
      _sessionEnabled = false;
      _cancelProvisionWait();
      _cancelSkipHintTimer();
      _shutdownSession(restoreOriginal: true);
      state = const DubbingState.disabled();
      return;
    }
    final useLocal = _useLocal;
    if (!wasEnabled) {
      _sessionEnabled = true;
      _hasPosition = false;
      _activeIndex = null;
      _seekPending = false;
      _cancelSeekTimer();
      if (useLocal) {
        _startLocalSession();
      } else {
        _localSessionToken++;
        _localSessionActive = false;
        _provisioningToken = null;
        _stopLocalOutput();
        _stopLegacyOutput();
        _localVoice = null;
        _activeIndex = null;
        state = const DubbingState.idle();
        _validateAvailability();
      }
      return;
    }

    // 已开启状态下的设置刷新。
    if (prevUseLocal != useLocal) {
      if (useLocal) {
        _stopLegacyOutput();
        _startLocalSession();
      } else {
        _localSessionToken++;
        _localSessionActive = false;
        _provisioningToken = null;
        _stopLocalOutput();
        _localVoice = null;
        _activeIndex = null;
        state = const DubbingState.idle();
        _validateAvailability();
      }
      return;
    }

    if (useLocal) {
      // 本地会话中：仅更新原声压低音量/预取设置；后端切换才重新准备。
      if (settings.localBackend != prevBackend) {
        _restartLocalSession();
        return;
      }
      // 无字幕跳过或模型准备阶段不压低原声；只有已经在克隆/播放时才刷新压低音量。
      if (_localVoice != null || _provisioningToken != null) {
        _duck();
      }
      return;
    }

    // 旧 Fish 路径：正在合成/播放时无关设置变更不要闪回 idle。
    final preserveActive =
        state.status == DubbingStatus.playing ||
        state.status == DubbingStatus.synthesizing;
    if (!preserveActive) {
      state = const DubbingState.idle();
    }
    _duck();
    _validateAvailability();
  }

  /// 同步主播放器倍速到 TTS 播放路；当前句不重启、不取消，避免叠句。
  void setPlaybackSpeed(double speed) {
    if (_disposed) return;
    _ttsSpeed = speed.clamp(0.25, 2.0).toDouble();
    _localEngine?.setPlaybackSpeed(_ttsSpeed);
    unawaited(_player.setSpeed(_ttsSpeed));
  }

  void _restartLocalSession() {
    if (!_sessionEnabled || !_useLocal) return;
    _cancelProvisionWait();
    _stopLocalOutput();
    _localSessionToken++;
    _localSessionActive = false;
    _provisioningToken = null;
    _localVoice = null;
    _activeIndex = null;
    _activeSegmentId = null;
    _seekPending = false;
    _cancelSeekTimer();
    _startLocalSession();
  }

  /// 音色列表刷新后，解析默认音色对应的远端 voiceId（旧 Fish 路径用）。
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
    if (_useLocal && _sessionEnabled) {
      // 本地模式不依赖 Fish 音色配置，保留当前状态。
      return;
    }
    if (state.status == DubbingStatus.idle) {
      _validateAvailability();
    }
  }

  bool _isUsableProfile(TtsVoiceProfile profile) =>
      _normalizeVoiceId(profile.remoteVoiceId) != null;

  /// 字幕重新进入加载中（例如切歌或手动刷新），清掉“已加载完成”标记。
  void onLyricsLoading() {
    if (_disposed) return;
    _lyricsLoadCompleted = false;
  }

  /// 字幕列表更新（displayLyrics 已套时间轴偏移；译文平行列表）。
  ///
  /// [loadCompleted] 为 true 表示本次是加载完成后的最终字幕状态；
  /// 若此时列表为空，则视为“当前音频没有字幕”，立即静默跳过（不报错、不关总开关）。
  void onLyricsChanged(
    List<LyricLine> displayLyrics,
    List<LyricLine>? translatedLyrics,
    bool preferTranslated, {
    bool loadCompleted = false,
    bool transcriptionOnly = false,
  }) {
    // 仅原文转录字幕：不参与音色准备与合成，清空待配音字幕并保持原声。
    if (transcriptionOnly) {
      _displayLyrics = const [];
      _translatedLyrics = null;
      _preferTranslated = preferTranslated;
      _lyricsLoadCompleted = loadCompleted;
      _segments = const [];
      _skipLocalNoLyrics('转录字幕仅显示原文，不参与配音朗读');
      return;
    }

    final unchanged =
        _sameLyricLines(_displayLyrics, displayLyrics) &&
        _sameLyricLines(_translatedLyrics, translatedLyrics) &&
        _preferTranslated == preferTranslated;
    _displayLyrics = displayLyrics;
    _translatedLyrics = translatedLyrics;
    _preferTranslated = preferTranslated;
    _lyricsLoadCompleted = loadCompleted;
    _rebuildSegments();

    if (_sessionEnabled && _useLocal && _localSessionActive) {
      if (_displayLyrics.isEmpty) {
        if (loadCompleted) {
          // 歌词加载完成但结果为空：静默跳过当前音频，原声保持正常。
          _skipLocalNoLyrics();
          return;
        }
        if (_localVoice == null &&
            (!unchanged || _provisionRetryTimer == null)) {
          unawaited(_provisionLocalVoice(_localSessionToken));
        }
        return;
      }
      if (_skippedNoLyrics) {
        // 跳过之后又拿到了可用字幕（可能是本曲字幕延迟到达），自动恢复克隆与配音。
        _skippedNoLyrics = false;
        _startLocalSession();
        return;
      }
      if (_localVoice == null) {
        // 翻译进度等重复字幕回调不要反复打断等待；若此前确实未被唤醒，这里补一次触发。
        if (!unchanged || _provisionRetryTimer == null) {
          unawaited(_provisionLocalVoice(_localSessionToken));
        }
        return;
      }
      // 译文进度更新但文本/时间轴没变时，不打断当前句的流式播放。
      if (unchanged) return;
      // 音色已就绪：字幕刷新后按当前播放位置重新对齐当前句。
      _stopLocalOutput();
      _activeIndex = null;
      _cancelSeekTimer();
      _seekPending = false;
      if (!_mainPlaying) {
        state = const DubbingState(status: DubbingStatus.paused);
        return;
      }
      state = const DubbingState(status: DubbingStatus.idle);
      _syncLocalLine(_lastPosition, force: true);
      return;
    }

    _activeIndex = null;
    if (!_sessionEnabled) return;
    _validateAvailability();
  }

  /// 播放进度回调。检测 seek 跳变后重新计算激活字幕行。
  void onPosition(Duration position) {
    if (_disposed) return;
    if (!_isEnabled) {
      // 未开启时也记录最新播放位置，开启瞬间可直接对齐当前字幕句。
      _lastPosition = position;
      _hasPosition = false;
      return;
    }

    final delta = position - _lastPosition;
    final jumped =
        _hasPosition &&
        (delta < Duration.zero ||
            delta.abs() > const Duration(milliseconds: 1500));
    _lastPosition = position;
    _hasPosition = true;

    if (_useLocal && _localSessionActive) {
      if (jumped) {
        _handleLocalSeek();
        return;
      }
      if (_seekPending) {
        _cancelSeekTimer();
        _seekPending = false;
        _syncLocalLine(position, force: true);
        return;
      }
      _syncLocalLine(position);
      return;
    }

    if (jumped) {
      _resetLegacyActiveLine();
    }

    final index = _findActiveIndex(position);
    if (index == null) {
      if (_activeIndex != null) _leaveLegacyLine();
      return;
    }
    if (index != _activeIndex) {
      _enterLegacyLine(index);
    }
  }

  /// 播放 / 暂停回调。
  ///
  /// 本地路径：暂停立即停止 TTS 并取消未完成合成，原声压低会话保持；
  /// 恢复后从当前字幕句完整重读。
  void onPlaying(bool playing) {
    final previous = _mainPlaying;
    _mainPlaying = playing;
    if (_disposed || !_isEnabled) return;
    if (previous == playing) return;

    if (_useLocal) {
      if (playing) {
        _localResume();
      } else {
        _localPause();
      }
      return;
    }

    if (!playing) {
      _stopLegacyOutput();
      if (_activeIndex != null) {
        state = DubbingState(
          status: DubbingStatus.paused,
          activeLineIndex: _activeIndex,
          activeText: state.activeText,
          segmentId: state.segmentId,
          progress: null,
          progressMessage: null,
        );
      } else {
        state = const DubbingState(status: DubbingStatus.paused);
      }
    } else {
      _activeIndex = null;
      if (state.status == DubbingStatus.paused ||
          state.status == DubbingStatus.idle) {
        state = const DubbingState.idle();
      }
    }
  }

  /// 切曲：停止旧片段并清空字幕状态；配音仍开启时保留压低会话，
  /// 本地模式会自动针对新音频重新克隆并继续，旧 Fish 模式等待新字幕/进度。
  void onTrackChanged([Object? trackId, AudioTrack? track]) {
    if (_disposed) return;
    final nextTrackId = trackId?.toString();
    // 进度/详情刷新会让 currentTrackProvider 重复发射同一曲目；
    // 曲目没真变时必须保留字幕与当前会话，避免清空字幕后永远等不到回灌。
    if (nextTrackId != null &&
        nextTrackId.isNotEmpty &&
        nextTrackId == _trackId) {
      if (track != null) _currentTrack = track;
      return;
    }
    _cancelProvisionWait();
    _cancelSkipHintTimer();
    _trackId = nextTrackId;
    _currentTrack = track;
    _hasPosition = false;
    _lastPosition = Duration.zero;
    _cancelSeekTimer();
    _seekPending = false;
    _generation++;
    _localSessionToken++;
    _provisioningToken = null;
    _activeIndex = null;
    _activeSegmentId = null;
    _activeSegment = null;
    _segmentFinished = false;
    _activeIsMerged = false;
    _segmentFallbackTried = false;
    _localVoice = null;
    _displayLyrics = const [];
    _translatedLyrics = null;
    _segments = const [];
    _lyricsLoadCompleted = false;
    _skippedNoLyrics = false;

    if (!_sessionEnabled) {
      _stopLocalOutput();
      _stopLegacyOutput();
      state = const DubbingState.disabled();
      return;
    }

    if (_useLocal) {
      // 切歌继续配音：先不压低原声，等新音频有字幕并开始克隆时再压低；
      // 若新音频无字幕则保持原声正常播放。
      _stopLocalOutput();
      _localSessionActive = true;
      final token = ++_localSessionToken;
      _activeLocalBackend = _settings?.localBackend;
      state = const DubbingState(
        status: DubbingStatus.preparing,
        progressMessage: '已切换音频，正在准备新音频的本地音色…',
      );
      unawaited(_prepareLocalSession(token));
      return;
    }

    // 旧 Fish 路径切曲：停止旧片段但保持压低会话，等待新字幕/进度。
    _stopLegacyOutput();
    state = const DubbingState.idle();
  }

  /// 释放配音播放器并恢复原声音量。
  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cancelSeekTimer();
    _cancelProvisionWait();
    _cancelSkipHintTimer();
    _localSessionToken++;
    await _localEventSub?.cancel();
    _localEventSub = null;
    _stopLocalOutput();
    await _player.stop();
    restoreOriginalVolume?.call();
    super.dispose();
  }

  // ---- 本地路径实现 ----

  bool _isLocalTokenValid(int token) =>
      !_disposed &&
      _sessionEnabled &&
      _localSessionActive &&
      token == _localSessionToken &&
      _useLocal;

  void _startLocalSession() {
    _cancelProvisionWait();
    _cancelSkipHintTimer();
    _preparingToken = null;
    _localSessionActive = true;
    _skippedNoLyrics = false;
    _localVoice = null;
    _provisioningToken = null;
    _activeIndex = null;
    _activeSegmentId = null;
    _activeSegment = null;
    _segmentFinished = false;
    _activeIsMerged = false;
    _segmentFallbackTried = false;
    _seekPending = false;
    _cancelSeekTimer();
    _stopLocalOutput();
    final token = ++_localSessionToken;
    _activeLocalBackend = _settings?.localBackend;
    state = const DubbingState(
      status: DubbingStatus.preparing,
      progressMessage: '正在准备本地语音模型…',
    );
    unawaited(_prepareLocalSession(token));
  }

  Future<void> _prepareLocalSession(int token) async {
    final engine = _localEngine;
    final settings = _settings;
    if (engine == null || settings == null) return;
    if (!_isLocalTokenValid(token)) return;
    _preparingToken = token;
    try {
      await engine.ensureReady(
        onProgress: (progress, message) {
          if (!_isLocalTokenValid(token)) return;
          state = DubbingState(
            status: DubbingStatus.preparing,
            progress: progress,
            progressMessage: message,
          );
        },
      );
    } catch (error) {
      if (!_isLocalTokenValid(token)) return;
      _failLocal(_friendlyError(error, '本地语音模型准备失败'));
      return;
    }
    if (!_isLocalTokenValid(token)) return;
    if (_preparingToken == token) _preparingToken = null;
    await _provisionLocalVoice(token);
  }

  Future<void> _provisionLocalVoice(int token) async {
    if (!_isLocalTokenValid(token)) return;
    // 模型仍在下载/初始化时，onLyricsChanged 等回调不要抢跑克隆；
    // _prepareLocalSession 会在 ensureReady 完成后主动调用本方法。
    if (_preparingToken == token) return;
    if (_localVoice != null || _provisioningToken != null) return;
    final track = _currentTrack;
    if (track == null) {
      _waitForProvisionInput(token, forTrack: true);
      return;
    }
    if (_displayLyrics.isEmpty) {
      if (_lyricsLoadCompleted) {
        // 歌词已加载完成但为空：静默跳过，不再等 15 秒，也不报错。
        _skipLocalNoLyrics();
        return;
      }
      _waitForProvisionInput(token, forTrack: false);
      return;
    }
    // 音频与字幕都已就绪，进入真正的模型克隆流程，清掉等待计时；
    // 只有真正要克隆/播放时才开始压低原声，无字幕期间保持原声正常音量。
    _cancelProvisionWait();
    final engine = _localEngine!;
    _provisioningToken = token;
    _duck();
    state = const DubbingState(
      status: DubbingStatus.preparing,
      progressMessage: '正在自动准备本地音色…',
    );
    LocalVoiceHandle handle;
    try {
      handle = await engine.provisionVoice(
        track: track,
        lyrics: _displayLyrics,
        onProgress: (progress, message) {
          if (!_isLocalTokenValid(token) || _provisioningToken != token) {
            return;
          }
          final nextStatus = message.contains('克隆')
              ? DubbingStatus.cloning
              : DubbingStatus.preparing;
          state = DubbingState(
            status: nextStatus,
            progress: progress,
            progressMessage: message,
          );
        },
      );
    } catch (error) {
      if (_provisioningToken == token) _provisioningToken = null;
      if (!_isLocalTokenValid(token)) return;
      _failLocal(_friendlyError(error, '自动克隆本地音色失败'));
      return;
    }
    if (_provisioningToken == token) _provisioningToken = null;
    if (!_isLocalTokenValid(token)) return;
    _localVoice = handle;
    final readyMessage = handle.reused ? '已复用该音频的本地音色' : '本地音色已就绪';
    if (!_mainPlaying) {
      state = DubbingState(
        status: DubbingStatus.paused,
        progressMessage: readyMessage,
      );
      return;
    }
    state = DubbingState(
      status: DubbingStatus.idle,
      progressMessage: readyMessage,
    );
    _syncLocalLine(_lastPosition, force: true);
  }

  void _syncLocalLine(Duration position, {bool force = false}) {
    if (!_sessionEnabled || !_useLocal || !_localSessionActive) return;
    final voice = _localVoice;
    if (voice == null) return;
    if (!_mainPlaying) {
      if (state.status != DubbingStatus.paused &&
          state.status != DubbingStatus.preparing &&
          state.status != DubbingStatus.cloning) {
        state = DubbingState(
          status: DubbingStatus.paused,
          activeLineIndex: _activeIndex,
          activeText: state.activeText,
          segmentId: state.segmentId,
        );
      }
      return;
    }

    final index = _findActiveIndex(position);
    if (index == null) {
      if (_activeIndex != null || _activeSegmentId != null) {
        _stopLocalOutput();
        _activeIndex = null;
        _activeSegment = null;
        _segmentFinished = false;
        state = const DubbingState(status: DubbingStatus.idle);
      } else if (state.status != DubbingStatus.idle &&
          state.status != DubbingStatus.paused) {
        state = const DubbingState(status: DubbingStatus.idle);
      }
      return;
    }

    final segment = _segmentContaining(index);

    // 同一段仍处于激活或已结束：只更新字幕高亮行跟随原时间轴，不重启合成，
    // 避免段内逐行再次触发 engine.speak 造成重复合成/重读。
    if (segment != null &&
        _activeSegment != null &&
        segment.startIndex == _activeSegment!.startIndex &&
        segment.endIndex == _activeSegment!.endIndex) {
      _activeIndex = index;
      state = state.copyWith(activeLineIndex: index);
      if (_segmentFinished) {
        // 段已结束：不允许再次进入合成，等待位置离开本段时间范围。
      }
      return;
    }

    if (!force && index == _activeIndex) return;
    // 仅自然从段首进入（或 seek 回到段首）时使用整段合并文本；
    // 由 seek / force 进入段中某一行时，回退只合成当前单行。
    final allowMerged = segment != null && index == segment.startIndex;
    _enterLocalLine(index, allowMerged: allowMerged);
  }

  void _enterLocalLine(int index, {bool allowMerged = true}) {
    final voice = _localVoice;
    if (voice == null) return;
    final segment = _segmentContaining(index);
    final useMerged = segment != null && allowMerged && index == segment.startIndex;
    final text = useMerged ? segment.mergedText : _resolveText(index);
    final generation = ++_generation;
    _activeIndex = index;
    final segmentId = 'local-${_trackId ?? 'track'}-$index-$generation';
    if (text == null) {
      _stopLocalOutput();
      _activeIndex = null;
      _activeSegment = null;
      _segmentFinished = false;
      _activeIsMerged = false;
      state = DubbingState(
        status: DubbingStatus.idle,
        segmentId: segmentId,
        reason: DubbingBlockReason.missingLyrics,
        errorMessage: '当前字幕没有可用文本',
      );
      return;
    }

    final prefetchTexts = useMerged
        ? _buildPrefetchTexts(index, segment)
        : _buildPrefetchTexts(index, null);
    _activeSegment = useMerged ? segment : null;
    _segmentFinished = false;
    _activeIsMerged = useMerged;
    _segmentFallbackTried = false;
    _activeSegmentId = segmentId;
    state = DubbingState(
      status: DubbingStatus.synthesizing,
      activeLineIndex: index,
      activeText: text,
      segmentId: segmentId,
    );
    unawaited(
      _speakLocal(
        engine: _localEngine!,
        generation: generation,
        segmentId: segmentId,
        text: text,
        voice: voice,
        prefetchTexts: prefetchTexts,
      ),
    );
  }

  /// 假名优先判为日语；纯汉字/中文保持 zh，避免中文被误判为日语。
  String detectPokkaLanguage(String text) {
    return RegExp(r'[ぁ-ゖァ-ヶー]').hasMatch(text) ? 'ja' : 'zh';
  }

  /// 按设置解析 Pokka 合成语言：手动 zh/ja 强制覆盖，auto 走假名检测。
  String resolvePokkaLanguage(String text) {
    switch (_settings?.pokkaLanguageMode ?? 'auto') {
      case 'zh':
        return 'zh';
      case 'ja':
        return 'ja';
      default:
        return detectPokkaLanguage(text);
    }
  }

  Future<void> _speakLocal({
    required LocalTtsEngine engine,
    required int generation,
    required String segmentId,
    required String text,
    required LocalVoiceHandle voice,
    required List<String> prefetchTexts,
  }) async {
    try {
      await engine.speak(
        text: text,
        voice: voice,
        utteranceId: segmentId,
        language: resolvePokkaLanguage(text),
        prefetchTexts: prefetchTexts,
        volume: _ttsVolume,
        speed: _ttsSpeed,
      );
    } catch (error) {
      if (_disposed ||
          generation != _generation ||
          _activeSegmentId != segmentId ||
          !_isEnabled) {
        return;
      }
      _handleLocalFailure(_friendlyError(error, '本地合成启动失败'));
    }
  }

  /// 本地合成失败处理：合并段先回退当前行单句合成一次；单句再失败才关闭整首配音。
  void _handleLocalFailure(String message) {
    if (_activeIsMerged && !_segmentFallbackTried && _activeIndex != null) {
      _segmentFallbackTried = true;
      final fallbackIndex = _activeIndex!;
      _stopLocalOutput();
      _enterLocalLine(fallbackIndex, allowMerged: false);
      return;
    }
    _failLocal(message);
  }

  List<String> _buildPrefetchTexts(int currentIndex, DubbingSegment? currentSegment) {
    final raw = _settings?.prefetchAhead ?? 2;
    if (raw <= 0) return const <String>[];
    final count = raw < 2 ? 2 : raw;
    final texts = <String>[];
    // 未形成合并段（单行兜底）时沿用逐句预取；已有合并段时预取后续整段的合成文本。
    if (currentSegment == null) {
      for (
        var j = currentIndex + 1;
        j < _displayLyrics.length && texts.length < count && texts.length < 4;
        j++
      ) {
        final next = _resolveText(j);
        if (next != null && next.isNotEmpty) texts.add(next);
      }
      return texts;
    }
    for (final segment in _segments) {
      if (segment.startIndex <= currentSegment.endIndex) continue;
      texts.add(segment.mergedText);
      if (texts.length >= count || texts.length >= 4) break;
    }
    return texts;
  }

  /// 按当前字幕列表重建合并段缓存；歌词为空时清空。
  void _rebuildSegments() {
    _activeSegment = null;
    _segmentFinished = false;
    if (_displayLyrics.isEmpty) {
      _segments = const [];
      return;
    }
    _segments = _segmentBuilder.build(_displayLyrics, _resolveText);
  }

  /// 查找包含指定字幕行下标的合并段；未命中返回 null（单行兜底路径）。
  DubbingSegment? _segmentContaining(int index) {
    for (final segment in _segments) {
      if (segment.contains(index)) return segment;
    }
    return null;
  }

  void _onLocalEvent(LocalUtteranceEvent event) {
    if (_disposed || !_useLocal || !_localSessionActive || !_isEnabled) return;
    if (_localVoice == null) return;
    // 旧事件防护分两层：① Kotlin 会话内已二次校验令牌 / !cancelled / currentSession 一致 /
    // utteranceId；② 这里用 utteranceId 与当前段 _activeSegmentId 严格相等守卫，不匹配的
    // 旧 Started/Done/Error 直接丢弃，不回填旧段落、不提前触发下一段完成状态。
    if (event is LocalUtteranceStarted) {
      if (event.utteranceId == _activeSegmentId &&
          state.status == DubbingStatus.synthesizing) {
        state = DubbingState(
          status: DubbingStatus.playing,
          activeLineIndex: _activeIndex,
          activeText: state.activeText,
          segmentId: event.utteranceId,
          progress: null,
          progressMessage: null,
        );
      }
      return;
    }
    if (event is LocalUtteranceDone) {
      if (event.utteranceId == _activeSegmentId) {
        _activeSegmentId = null;
        // 保留 _activeSegment 引用用于阻止段内重复触发；finished 标记段已结束。
        _segmentFinished = true;
        if (_isEnabled) {
          state = DubbingState(
            status: DubbingStatus.idle,
            activeLineIndex: _activeIndex,
            activeText: state.activeText,
            segmentId: event.utteranceId,
          );
        }
      }
      return;
    }
    if (event is LocalUtteranceError) {
      if (event.utteranceId == _activeSegmentId) {
        _handleLocalFailure('本地配音失败：${event.message}');
      }
    }
  }

  void _handleLocalSeek() {
    _cancelSeekTimer();
    // seek 先递增本地会话令牌：旧 utteranceId 的原生回调即使晚到也会被令牌校验拒绝，
    // 不会回填旧段落或提前触发 onUtteranceDone；随后停止播放并清空原生队列。
    _localSessionToken++;
    _stopLocalOutput();
    _activeIndex = null;
    if (_localVoice == null) {
      // 仍在准备模型/克隆音色：保持准备状态，就绪后按最新位置对齐。
      _seekPending = false;
      return;
    }
    if (!_mainPlaying) {
      _seekPending = false;
      state = const DubbingState(status: DubbingStatus.paused);
      return;
    }
    _seekPending = true;
    state = const DubbingState(status: DubbingStatus.idle);
    _seekTimer = Timer(const Duration(milliseconds: 250), () {
      _seekTimer = null;
      if (_disposed ||
          !_isEnabled ||
          !_useLocal ||
          !_localSessionActive ||
          !_seekPending) {
        return;
      }
      _seekPending = false;
      _syncLocalLine(_lastPosition, force: true);
    });
  }

  void _localPause() {
    if (!_localSessionActive || !_isEnabled) return;
    _cancelSeekTimer();
    _seekPending = false;
    final hadActive = _activeSegmentId != null || _activeIndex != null;
    _stopLocalOutput();
    if (_localVoice == null) {
      // 正在准备/克隆：暂停只停进度输出，模型准备完成后保持暂停状态。
      return;
    }
    if (hadActive) {
      state = DubbingState(
        status: DubbingStatus.paused,
        activeLineIndex: _activeIndex,
        activeText: state.activeText,
        segmentId: state.segmentId,
      );
    } else {
      state = DubbingState(
        status: DubbingStatus.paused,
        activeLineIndex: _activeIndex,
        activeText: state.activeText,
      );
    }
  }

  void _localResume() {
    if (!_localSessionActive || !_isEnabled) return;
    _cancelSeekTimer();
    _seekPending = false;
    if (_localVoice == null) return;
    _syncLocalLine(_lastPosition, force: true);
  }

  void _stopLocalOutput() {
    _generation++;
    _activeSegmentId = null;
    _activeSegment = null;
    _segmentFinished = false;
    final engine = _localEngine;
    if (engine != null) {
      unawaited(engine.stop());
    }
  }

  /// 当前音频无字幕时静默跳过：
  /// - 不调用 [_failLocal]，不弹“中文配音已停止”，不关闭配音总开关；
  /// - 恢复原声音量，状态标记为 [DubbingStatus.skipped]（非错误红字）；
  /// - 保留本地会话开启，切到有字幕的下一首或字幕延迟到达时可自动继续。
  void _skipLocalNoLyrics([String message = '当前音频无字幕，已跳过']) {
    if (_disposed) return;
    // 同一曲目重复收到空字幕（例如 currentTrackProvider 刷新）时保持幂等，
    // 不要反复停止输出/恢复音量。
    if (_skippedNoLyrics && state.status == DubbingStatus.skipped) return;
    _cancelProvisionWait();
    _preparingToken = null;
    _localSessionToken++;
    _provisioningToken = null;
    _cancelSeekTimer();
    _seekPending = false;
    _stopLocalOutput();
    _stopLegacyOutput();
    _localVoice = null;
    _activeIndex = null;
    _activeSegmentId = null;
    _skippedNoLyrics = true;
    _localSessionActive = true;
    restoreOriginalVolume?.call();
    state = DubbingState(
      status: DubbingStatus.skipped,
      progressMessage: message,
    );
    _cancelSkipHintTimer();
    _skipHintTimer = Timer(_skipHintDuration, () {
      _skipHintTimer = null;
      if (_disposed ||
          !_sessionEnabled ||
          !_useLocal ||
          _localVoice != null ||
          _displayLyrics.isNotEmpty) {
        return;
      }
      if (state.status == DubbingStatus.skipped) {
        // 提示自动消失，配音状态回到正常 idle，不常驻任何横幅/提示。
        state = const DubbingState(status: DubbingStatus.idle);
      }
    });
  }

  void _failLocal(String message) {
    if (_disposed) return;
    _cancelProvisionWait();
    _cancelSkipHintTimer();
    _preparingToken = null;
    _localSessionToken++;
    _localSessionActive = false;
    _sessionEnabled = false;
    _skippedNoLyrics = false;
    _provisioningToken = null;
    _cancelSeekTimer();
    _seekPending = false;
    _stopLocalOutput();
    _stopLegacyOutput();
    _activeIndex = null;
    _activeSegmentId = null;
    _localVoice = null;
    restoreOriginalVolume?.call();
    state = DubbingState(
      status: DubbingStatus.error,
      activeLineIndex: null,
      activeText: null,
      segmentId: state.segmentId,
      errorMessage: message,
      reason: DubbingBlockReason.synthesisFailed,
    );
    final callback = _onFatalError;
    if (callback != null) {
      try {
        callback(message);
      } catch (_) {}
    }
  }

  void _cancelSeekTimer() {
    _seekTimer?.cancel();
    _seekTimer = null;
  }

  void _cancelSkipHintTimer() {
    _skipHintTimer?.cancel();
    _skipHintTimer = null;
  }

  void _shutdownSession({required bool restoreOriginal}) {
    _cancelProvisionWait();
    _cancelSkipHintTimer();
    _preparingToken = null;
    _localSessionToken++;
    _localSessionActive = false;
    _skippedNoLyrics = false;
    _provisioningToken = null;
    _cancelSeekTimer();
    _seekPending = false;
    _stopLocalOutput();
    _stopLegacyOutput();
    _localVoice = null;
    _activeIndex = null;
    _activeSegmentId = null;
    _hasPosition = false;
    if (restoreOriginal) restoreOriginalVolume?.call();
  }

  bool _sameLyricLines(List<LyricLine>? a, List<LyricLine>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.text != y.text ||
          x.startTime != y.startTime ||
          x.endTime != y.endTime) {
        return false;
      }
    }
    return true;
  }

  /// 等待音频信息/字幕时的定时重试与超时兜底。
  /// 等待期间每 500ms 重试一次；等字幕超时则按“当前音频无字幕”静默跳过，
  /// 不报错、不关总开关、恢复原声；等音频信息超时仍按异常处理。
  void _waitForProvisionInput(int token, {required bool forTrack}) {
    if (!_isLocalTokenValid(token)) return;
    if (!forTrack && _displayLyrics.isNotEmpty) {
      _cancelProvisionWait();
      unawaited(_provisionLocalVoice(token));
      return;
    }
    if (!forTrack && _lyricsLoadCompleted && _displayLyrics.isEmpty) {
      _skipLocalNoLyrics();
      return;
    }
    if (forTrack && _currentTrack != null) {
      _cancelProvisionWait();
      unawaited(_provisionLocalVoice(token));
      return;
    }
    final switched = _provisionWaitForTrack != forTrack;
    if (switched) {
      _provisionWaitForTrack = forTrack;
      _provisionWaitTicks = 0;
    }
    final maxTicks = forTrack ? _waitTrackMaxTicks : _waitLyricsMaxTicks;
    if (_provisionWaitTicks >= maxTicks) {
      if (forTrack) {
        _failLocal('等待音频信息超时（8 秒）：未收到当前播放音频，无法自动克隆音色');
      } else {
        // 等字幕超时同样视为当前音频无字幕：静默跳过，不报错、不关开关。
        _skipLocalNoLyrics();
      }
      return;
    }
    if (forTrack) {
      state = const DubbingState(
        status: DubbingStatus.preparing,
        progressMessage: '正在等待当前音频信息…（最多等待 8 秒）',
      );
    } else {
      state = const DubbingState(
        status: DubbingStatus.preparing,
        progressMessage: '正在等待字幕加载后自动克隆音色…（最多等待 15 秒）',
      );
    }
    _provisionWaitTicks++;
    _provisionRetryTimer?.cancel();
    _provisionRetryTimer = Timer(
      const Duration(milliseconds: _provisionRetryIntervalMs),
      () {
        _provisionRetryTimer = null;
        if (!_isLocalTokenValid(token)) return;
        unawaited(_provisionLocalVoice(token));
      },
    );
  }

  void _cancelProvisionWait() {
    _provisionRetryTimer?.cancel();
    _provisionRetryTimer = null;
    _provisionWaitForTrack = null;
    _provisionWaitTicks = 0;
  }

  String _friendlyError(Object? error, String fallback) {
    if (error == null) return fallback;
    if (error is LocalTtsException) return error.message;
    if (error is PlatformException) {
      final msg = error.message ?? error.code;
      return msg.isEmpty ? fallback : '$fallback：$msg';
    }
    final text = error.toString();
    final clean = text.startsWith('Exception: ') ? text.substring(11) : text;
    return clean.isEmpty ? fallback : '$fallback：$clean';
  }

  // ---- 旧 Fish 路径（保持兼容） ----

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

  void _enterLegacyLine(int index) {
    final generation = ++_generation;
    _activeIndex = index;
    final text = _resolveText(index);
    final segmentId = '${_trackId ?? 'track'}-$index';

    if (text == null) {
      _stopLegacyOutput();
      _activeIndex = null;
      state = DubbingState(
        status: DubbingStatus.idle,
        segmentId: segmentId,
        reason: DubbingBlockReason.missingLyrics,
        errorMessage: '当前字幕没有可用文本',
      );
      return;
    }

    final config = _activeConfig;
    final voiceId = _activeRemoteVoiceId;
    if (config == null) {
      _stopLegacyOutput();
      _restoreDuck();
      state = DubbingState(
        status: DubbingStatus.idle,
        activeLineIndex: index,
        activeText: text,
        segmentId: segmentId,
        reason: DubbingBlockReason.missingProvider,
        errorMessage: '尚未选择配音服务',
      );
      return;
    }
    if (!_hasCredentials(config)) {
      _stopLegacyOutput();
      _restoreDuck();
      state = DubbingState(
        status: DubbingStatus.idle,
        activeLineIndex: index,
        activeText: text,
        segmentId: segmentId,
        reason: DubbingBlockReason.missingApiKey,
        errorMessage: '配音服务未配置可用凭据',
      );
      return;
    }
    if (voiceId == null) {
      _stopLegacyOutput();
      _restoreDuck();
      state = DubbingState(
        status: DubbingStatus.idle,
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
    unawaited(_startLegacyLine(generation, index, text, config, voiceId));
    _prefetchLegacyNext(generation, index, config, voiceId);
  }

  bool _hasCredentials(TtsProviderConfig config) => true;

  void _validateAvailability() {
    if (state.status != DubbingStatus.idle) return;

    final firstIndex = _firstValidIndex();
    if (_displayLyrics.isEmpty ||
        firstIndex == null ||
        _resolveText(firstIndex) == null) {
      _restoreDuck();
      state = const DubbingState.idle(
        reason: DubbingBlockReason.missingLyrics,
        errorMessage: '当前字幕没有可用文本',
      );
      return;
    }
    final config = _activeConfig;
    if (config == null) {
      _restoreDuck();
      state = const DubbingState.idle(
        reason: DubbingBlockReason.missingProvider,
        errorMessage: '尚未选择配音服务',
      );
      return;
    }
    if (!_hasCredentials(config)) {
      _restoreDuck();
      state = const DubbingState.idle(
        reason: DubbingBlockReason.missingApiKey,
        errorMessage: '配音服务未配置可用凭据',
      );
      return;
    }
    if (_activeRemoteVoiceId == null) {
      _restoreDuck();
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

  Future<void> _startLegacyLine(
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
        if (generation != _generation || _disposed) return;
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
      if (generation != _generation || _disposed) return;
      state = DubbingState(
        status: DubbingStatus.playing,
        activeLineIndex: index,
        activeText: text,
        segmentId: state.segmentId,
      );
    } catch (error) {
      if (generation != _generation || _disposed) return;
      // 合成失败：恢复原声，状态标记 error，但不中断原声播放。
      _stopLegacyOutput();
      _restoreDuck();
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
    _stopLegacyOutput();
    _restoreDuck();
    state = DubbingState(
      status: DubbingStatus.error,
      activeLineIndex: index,
      activeText: text,
      errorMessage: '配音片段播放失败，请检查音频文件后重试',
      segmentId: state.segmentId,
      reason: DubbingBlockReason.playbackFailed,
    );
  }

  Future<void> _prefetchLegacyNext(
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
    await _player.playFile(
      file,
      volume: _ttsVolume,
      speed: _ttsSpeed,
    );
  }

  void _leaveLegacyLine() {
    _stopLegacyOutput();
    _activeIndex = null;
    state = const DubbingState.idle();
  }

  void _resetLegacyActiveLine() {
    _generation++;
    _stopLegacyOutput();
    _activeIndex = null;
    state = const DubbingState.idle();
  }

  void _stopLegacyOutput() {
    unawaited(_player.stop());
  }

  void _duck() {
    final volume = _settings?.duckVolume ?? 0.25;
    duckOriginalVolume?.call(volume);
  }

  void _restoreDuck() {
    restoreOriginalVolume?.call();
  }
}
