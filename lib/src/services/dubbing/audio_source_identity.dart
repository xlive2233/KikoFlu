// 音频来源身份标识：按音频唯一标识（hash / 本地文件指纹 / workId:trackId）生成稳定键，
// 供音色 profile 复用匹配。纯 Dart 层，不依赖网络与 UI。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../models/audio_track.dart';
import '../../models/tts_provider.dart';

/// 一条音频的来源身份。
///
/// [sourceKey] 是持久化到 profile 的稳定匹配键；[fingerprint] 为本地文件内容
/// sha256 hex（读不到文件时为 null），用于无 hash 场景下跨缓存路径命中同一音频。
class AudioSourceIdentity {
  const AudioSourceIdentity({
    required this.sourceKey,
    this.fingerprint,
  });

  /// 稳定匹配键，形如 `hash:<hash>` / `fp:<sha256hex>` / `work:<workId>:track:<trackId>`。
  final String sourceKey;

  /// 本地音频文件内容 sha256 hex；读不到文件时为 null。
  final String? fingerprint;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AudioSourceIdentity &&
          sourceKey == other.sourceKey &&
          fingerprint == other.fingerprint;

  @override
  int get hashCode => Object.hash(sourceKey, fingerprint);
}

/// 流式分块计算文件内容 sha256 hex（大文件可直接读取，避免一次性载入内存）。
Future<String> sha256FileHex(File file) async {
  // 分块增量计算，避免把整首音频（几十 MB）一次性累积进内存。
  final completer = Completer<Digest>();
  final sink = sha256.startChunkedConversion(_FileDigestSink(completer));
  await for (final List<int> chunk in file.openRead()) {
    sink.add(chunk);
  }
  sink.close();
  return (await completer.future).toString();
}

class _FileDigestSink implements Sink<Digest> {
  _FileDigestSink(this._completer);

  final Completer<Digest> _completer;

  @override
  void add(Digest data) {
    if (!_completer.isCompleted) _completer.complete(data);
  }

  @override
  void close() {}
}

/// 计算 [track] 的音频来源身份。
///
/// 规则：
/// 1. [AudioTrack.hash] 非空（trim + 小写）→ `hash:<hash>`；
/// 2. 否则 [localAudioPath] 指向存在的文件 → 计算指纹 → `fp:<sha256hex>`；
/// 3. 兜底 `work:<workId或空>:track:<trackId>`，确保不同 track 不撞键。
///
/// [fingerprint] 在能读到本地文件时尽量填入（即使已有 hash 也填），便于
/// hash / 无 hash 两种入口互相命中；读不到则为 null。
Future<AudioSourceIdentity> computeAudioSourceIdentity(
  AudioTrack track, {
  String? localAudioPath,
}) async {
  final normalizedHash = track.hash?.trim().toLowerCase() ?? '';
  String? fingerprint;

  final path = localAudioPath?.trim();
  if (path != null && path.isNotEmpty) {
    final file = File(path);
    if (await file.exists()) {
      try {
        fingerprint = await sha256FileHex(file);
      } catch (_) {
        fingerprint = null;
      }
    }
  }

  if (normalizedHash.isNotEmpty) {
    return AudioSourceIdentity(
      sourceKey: 'hash:$normalizedHash',
      fingerprint: fingerprint,
    );
  }

  if (fingerprint != null && fingerprint.isNotEmpty) {
    return AudioSourceIdentity(
      sourceKey: 'fp:$fingerprint',
      fingerprint: fingerprint,
    );
  }

  final workId = track.workId?.toString() ?? '';
  return AudioSourceIdentity(
    sourceKey: 'work:$workId:track:${track.id}',
    fingerprint: fingerprint,
  );
}

/// 判断已保存的 [profile] 是否与本次音频身份 [identity] 匹配。
///
/// 匹配条件（任一成立即可）：
/// - profile.sourceKey 与 identity.sourceKey 相同；
/// - 双方 fingerprint 均非空且相同；
/// - profile.sourceKey 等于 `fp:<identity.fingerprint>`。
/// 空串不参与匹配。
bool profileMatchesAudioIdentity(
  TtsVoiceProfile profile,
  AudioSourceIdentity identity,
) {
  final profileKey = profile.sourceKey.trim();
  final identityKey = identity.sourceKey.trim();
  if (profileKey.isNotEmpty &&
      identityKey.isNotEmpty &&
      profileKey == identityKey) {
    return true;
  }

  final profileFp = profile.audioFingerprint.trim();
  final identityFp = identity.fingerprint?.trim() ?? '';
  if (profileFp.isNotEmpty && identityFp.isNotEmpty && profileFp == identityFp) {
    return true;
  }

  if (identityFp.isNotEmpty && profileKey == 'fp:$identityFp') {
    return true;
  }
  return false;
}

/// 供 provisioner 复用的确定性 id 生成：`auto_<sha256('providerId|sourceKey').前16 hex>`。
String buildAutoProfileId(String providerId, String sourceKey) {
  final input = utf8.encode('$providerId|$sourceKey');
  final hex = sha256.convert(input).toString();
  return 'auto_${hex.substring(0, 16)}';
}
