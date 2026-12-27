// 自动音色供给：按音频唯一标识先复用已克隆音色，未命中再提取参考人声并克隆。
// 纯业务编排层：不触碰 UI、不修改控制器与现有 Provider 接线。
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';
import '../../models/tts_provider.dart';
import '../voice_profile_store.dart';
import 'audio_source_identity.dart';
import 'reference_voice_extractor.dart';
import 'tts_gateway.dart';

/// 音色供给失败错误码。
enum VoiceProvisionErrorCode {
  missingProvider,
  missingApiKey,
  unsupportedProvider,
  missingAudioFile,
  noReferenceSegment,
  extractionFailed,
  cloneFailed,
}

/// 音色供给业务异常；[cause] 保留底层原始异常便于排查（不向 UI 暴露密钥）。
class VoiceProvisionException implements Exception {
  VoiceProvisionException({
    required this.code,
    required this.message,
    this.cause,
  });

  final VoiceProvisionErrorCode code;
  final String message;
  final Object? cause;

  @override
  String toString() => 'VoiceProvisionException(${code.name}): $message';
}

/// 一次供给结果：复用或新克隆得到的 profile，以及来源键。
class VoiceProvisionResult {
  const VoiceProvisionResult({
    required this.profile,
    required this.reused,
    required this.cloned,
    required this.sourceKey,
  });

  final TtsVoiceProfile profile;

  /// 是否复用了已保存的 profile（true 表示未再次克隆）。
  final bool reused;

  /// 是否本次新克隆。
  final bool cloned;

  /// 命中 / 生成该 profile 的音频来源键。
  final String sourceKey;
}

/// 确保 [track] 有本地音频文件路径；返回 null 表示无法获取。
typedef LocalAudioEnsurer = Future<String?> Function(AudioTrack track);

/// 自动音色编排：
/// 1. 按 hash 先查已保存 profile，命中直接复用（不下载、不克隆）；
/// 2. 未命中则获取本地音频、计算文件指纹，再查一次；
/// 3. 选参考段 → 切片 → 网关克隆 → 落盘 profile；
/// 4. 同一 provider + sourceKey 的并发请求共享进行中的 Future（single-flight）。
class AutoVoiceProvisioner {
  AutoVoiceProvisioner({
    required VoiceProfileStore store,
    required TtsGateway gateway,
    required ReferenceVoiceExtractor extractor,
    required LocalAudioEnsurer ensureLocalAudio,
    DateTime Function()? now,
  })  : _store = store,
        _gateway = gateway,
        _extractor = extractor,
        _ensureLocalAudio = ensureLocalAudio,
        _now = now ?? DateTime.now;

  final VoiceProfileStore _store;
  final TtsGateway _gateway;
  final ReferenceVoiceExtractor _extractor;
  final LocalAudioEnsurer _ensureLocalAudio;
  final DateTime Function() _now;

  /// 进行中的 single-flight Future，键为 `providerId|sourceKey`。
  final Map<String, Future<VoiceProvisionResult>> _inFlight = {};

  /// 只查复用：不下载、不读文件指纹、不克隆。
  ///
  /// 有 [AudioTrack.hash] 时可直接按 hash 身份查 store；无 hash 时仅凭
  /// workId/trackId 兜底键查询。文件指纹匹配留给 [ensureVoice] 获取本地路径后处理。
  Future<TtsVoiceProfile?> findReusableProfile({
    required AudioTrack track,
    required TtsProviderConfig config,
  }) async {
    final identity = await computeAudioSourceIdentity(track);
    return _store.findReusableProfile(
      identity: identity,
      providerId: config.id,
    );
  }

  /// 确保当前音频已有可用音色：命中复用，否则提取参考人声并克隆后保存。
  Future<VoiceProvisionResult> ensureVoice({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    required TtsProviderConfig config,
  }) async {
    // a. 配置与能力 / 鉴权检查。
    if (config.id.trim().isEmpty) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.missingProvider,
        message: '未选择配音服务',
      );
    }
    final capabilities = _gateway.capabilitiesFor(config);
    if (!capabilities.supportsVoiceClone) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.unsupportedProvider,
        message: '当前配音服务不支持音色克隆',
      );
    }
    if (config.protocol == TtsProtocolType.fishAudio &&
        config.apiKey.trim().isEmpty &&
        config.proxyToken.trim().isEmpty) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.missingApiKey,
        message: '配音未配置 Fish Audio API Key',
      );
    }

    // b. 快速复用：不触碰文件，先按 hash 身份查 store。
    final quickIdentity = await computeAudioSourceIdentity(track);
    final quickHit = await _store.findReusableProfile(
      identity: quickIdentity,
      providerId: config.id,
    );
    if (quickHit != null) {
      return VoiceProvisionResult(
        profile: quickHit,
        reused: true,
        cloned: false,
        sourceKey: quickIdentity.sourceKey,
      );
    }

    // c. 获取本地音频路径；失败则报错（不提示“请先下载当前曲目”）。
    final localPath = await _ensureLocalAudio(track);
    if (localPath == null || localPath.trim().isEmpty) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.missingAudioFile,
        message: '无法获取当前音频文件，请检查网络后重试',
      );
    }

    final identity = await computeAudioSourceIdentity(
      track,
      localAudioPath: localPath,
    );
    final localHit = await _store.findReusableProfile(
      identity: identity,
      providerId: config.id,
    );
    if (localHit != null) {
      return VoiceProvisionResult(
        profile: localHit,
        reused: true,
        cloned: false,
        sourceKey: identity.sourceKey,
      );
    }

    // single-flight：同一 provider + sourceKey 并发/连续调用共享进行中的 Future。
    final flightKey = '${config.id}|${identity.sourceKey}';
    final existing = _inFlight[flightKey];
    if (existing != null) {
      return existing;
    }

    final future = _provisionClone(
      track: track,
      lyrics: lyrics,
      config: config,
      identity: identity,
      localPath: localPath,
    );
    // 附加静默错误监听：首个调用者之外仍可能没有其他监听者，避免进行中的
    // Future 出错被上报为未处理异步异常；失败结果仍由当前 await 向上抛出。
    future.then((_) {}, onError: (_) {});
    _inFlight[flightKey] = future;

    try {
      return await future;
    } finally {
      // 完成或失败都移除，允许后续重试。
      _inFlight.remove(flightKey);
    }
  }

  Future<VoiceProvisionResult> _provisionClone({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    required TtsProviderConfig config,
    required AudioSourceIdentity identity,
    required String localPath,
  }) async {
    // d. 选参考段：默认 8–15s；为空时宽松兜底分组取 2–30s 连续片段。
    final segment = _pickReferenceSegment(lyrics);
    if (segment == null) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.noReferenceSegment,
        message: '无可用人声片段，无法克隆音色',
      );
    }

    // e. 切片参考人声；底层异常映射为 extractionFailed 并保留 cause。
    final trackHash = track.hash?.trim().toLowerCase() ?? '';
    final trackHashArg = trackHash.isNotEmpty ? trackHash : identity.sourceKey;
    final ReferenceSampleResult sample;
    try {
      sample = await _extractor.extract(
        trackHash: trackHashArg,
        lines: lyrics,
        localAudioPath: localPath,
        startMs: segment.startMs,
        endMs: segment.endMs,
      );
    } catch (error) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.extractionFailed,
        message: '参考人声切片失败，请稍后重试',
        cause: error,
      );
    }

    // f. 网关克隆；TtsException 映射为简短中文文案，code=cloneFailed。
    final TtsCloneResult clone;
    try {
      clone = await _gateway.cloneVoice(
        config: config,
        samplePath: sample.file.path,
        title: track.title,
      );
    } catch (error) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.cloneFailed,
        message: _mapCloneErrorMessage(error),
        cause: error,
      );
    }
    if (clone.remoteVoiceId.trim().isEmpty) {
      throw VoiceProvisionException(
        code: VoiceProvisionErrorCode.cloneFailed,
        message: '音色克隆失败，请稍后重试',
      );
    }

    // g. 生成确定性 profile 并保存（不夺默认音色）。
    final profileId = buildAutoProfileId(config.id, identity.sourceKey);
    final profile = TtsVoiceProfile(
      id: profileId,
      providerId: config.id,
      remoteVoiceId: clone.remoteVoiceId,
      name: track.title.trim().isNotEmpty ? track.title.trim() : '自动音色',
      samplePath: sample.file.path,
      sampleHash: sample.sampleHash,
      durationMs: sample.durationMs,
      createdAt: _now(),
      isDefault: false,
      sourceKey: identity.sourceKey,
      audioFingerprint: identity.fingerprint ?? '',
    );
    await _store.upsert(profile);

    return VoiceProvisionResult(
      profile: profile,
      reused: false,
      cloned: true,
      sourceKey: identity.sourceKey,
    );
  }

  /// 默认选段 + 宽松兜底：先按 8–15s 命中；否则按 ≤1s 间隙分组，
  /// 取首个总时长 2s–30s 的连续片段（至少 1 行）。
  ReferenceVoiceSegment? _pickReferenceSegment(List<LyricLine> lyrics) {
    final primary = findReferenceSegments(lyrics);
    if (primary.isNotEmpty) return primary.first;

    final validIndexes = <int>[];
    for (var i = 0; i < lyrics.length; i++) {
      if (isValidLyricText(lyrics[i].text)) validIndexes.add(i);
    }

    final runs = <List<int>>[];
    List<int>? currentRun;
    for (final idx in validIndexes) {
      if (currentRun == null) {
        currentRun = [idx];
        runs.add(currentRun);
        continue;
      }
      final prevIdx = currentRun.last;
      final gap = lyrics[idx].startTime - lyrics[prevIdx].endTime;
      if (gap <= const Duration(seconds: 1)) {
        currentRun.add(idx);
      } else {
        currentRun = [idx];
        runs.add(currentRun);
      }
    }

    for (final run in runs) {
      final startMs = lyrics[run.first].startTime.inMilliseconds;
      final endMs = lyrics[run.last].endTime.inMilliseconds;
      final durationMs = endMs - startMs;
      if (durationMs >= 2000 && durationMs <= 30000) {
        return ReferenceVoiceSegment(
          startMs: startMs,
          endMs: endMs,
          texts: [
            for (final i in run) lyrics[i].text.trim(),
          ],
        );
      }
    }
    return null;
  }

  String _mapCloneErrorMessage(Object error) {
    if (error is TtsException) {
      switch (error.statusCode) {
        case 401:
          return 'API Key 无效或已过期';
        case 402:
          return '配音额度不足，请稍后重试';
        case 429:
          return '请求过于频繁，请稍后重试';
        default:
          final providerMessage = error.providerMessage?.trim() ?? '';
          if (providerMessage.isNotEmpty) {
            return providerMessage.length > 40
                ? '${providerMessage.substring(0, 40)}…'
                : providerMessage;
          }
          return '音色克隆失败，请稍后重试';
      }
    }
    return '音色克隆失败，请稍后重试';
  }
}

/// 供测试复用的确定性 id 生成（与 [buildAutoProfileId] 同一规则）。
String autoProfileIdFor(String providerId, String sourceKey) {
  final input = utf8.encode('$providerId|$sourceKey');
  final hex = sha256.convert(input).toString();
  return 'auto_${hex.substring(0, 16)}';
}
