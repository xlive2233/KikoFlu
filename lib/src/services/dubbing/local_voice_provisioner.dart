// 本地自动音色编排：按音频唯一身份（hash/内容指纹）先查本地缓存，
// 未命中则从当前音频自动切取 3–8 秒干净人声（本地已缓存走本地解码；
// 流式播放未落盘时直接按 HTTP Range 只切目标区间，不等待整首下载），
// 调用端内 Pokka 克隆并落盘。
import 'dart:async';
import 'dart:typed_data';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';
import 'audio_source_identity.dart';
import 'local_tts_engine.dart';
import 'local_voice_cache.dart';
import 'reference_voice_extractor.dart';

/// 本地音色准备失败（用户可读中文消息）。
class LocalVoiceProvisionException implements Exception {
  LocalVoiceProvisionException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

typedef LocalAudioEnsurer = Future<String?> Function(AudioTrack track);
typedef LocalVoiceEncoder = Future<Uint8List> Function(Float32List samples);
typedef LocalRemoteAudioSlicer = Future<Float32List> Function({
  required AudioTrack track,
  required int startMs,
  required int endMs,
});

/// 自动切片克隆编排器；同一音频 single-flight，避免并发重复克隆。
class LocalVoiceProvisioner {
  LocalVoiceProvisioner({
    required LocalVoiceCache cache,
    required ReferenceVoiceExtractor extractor,
    required LocalAudioEnsurer ensureLocalAudio,
    required LocalVoiceEncoder encodeVoice,
    LocalRemoteAudioSlicer? sliceRemoteAudio,
  })  : _cache = cache,
        _extractor = extractor,
        _ensureLocalAudio = ensureLocalAudio,
        _encodeVoice = encodeVoice,
        _sliceRemoteAudio = sliceRemoteAudio;

  static const int _minSamples = 12000; // 0.5s @24k
  static const int _maxSamples = 192000; // 8s @24k
  static const int _minSegmentMs = 3000;
  static const int _maxSegmentMs = 8000;

  final LocalVoiceCache _cache;
  final ReferenceVoiceExtractor _extractor;
  final LocalAudioEnsurer _ensureLocalAudio;
  final LocalVoiceEncoder _encodeVoice;
  final LocalRemoteAudioSlicer? _sliceRemoteAudio;
  final Map<String, Future<LocalVoiceHandle>> _inFlight = {};

  String _quickKey(AudioTrack track) {
    final hash = track.hash?.trim().toLowerCase() ?? '';
    if (hash.isNotEmpty) return 'hash:$hash';
    final work = track.workId?.toString().trim() ?? '';
    return 'work:$work:track:${track.id}';
  }

  Future<LocalVoiceHandle> provision({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    LocalProgressCallback? onProgress,
  }) {
    final key = _quickKey(track);
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final future = _provisionInner(
      track: track,
      lyrics: lyrics,
      onProgress: onProgress,
    );
    _inFlight[key] = future;
    future.whenComplete(() {
      if (identical(_inFlight[key], future)) _inFlight.remove(key);
    });
    return future;
  }

  Future<LocalVoiceHandle> _handleFromRecord(
    LocalVoiceRecord record,
    Uint8List bytes,
  ) {
    final voiceKey = 'pokka_${record.id}';
    return Future.value(
      LocalVoiceHandle(
        sourceKey: record.sourceKey,
        voiceKey: voiceKey,
        voicePath: record.voiceFile,
        voiceBytes: bytes,
        reused: true,
      ),
    );
  }

  Future<LocalVoiceHandle> _provisionInner({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    LocalProgressCallback? onProgress,
  }) async {
    onProgress?.call(null, '正在检查该音频的本地音色缓存…');
    final quickIdentity = await computeAudioSourceIdentity(track);
    final quickHit = await _cache.findByIdentity(quickIdentity);
    if (quickHit != null) {
      final bytes = await _cache.readVoiceBytes(quickHit);
      if (bytes != null) {
        onProgress?.call(1.0, '已复用该音频的本地音色');
        return _handleFromRecord(quickHit, bytes);
      }
    }

    final attempts = _buildAttempts(lyrics);
    if (attempts.isEmpty) {
      throw LocalVoiceProvisionException('当前字幕没有可用的参考人声片段');
    }

    // 只查找已存在的本地文件/已完成缓存，绝不在这里等待整首音频下载。
    onProgress?.call(0.1, '正在定位可用的本地音频缓存…');
    final localPath = (await _ensureLocalAudio(track))?.trim();
    final resolvedLocalPath =
        (localPath != null && localPath.isNotEmpty) ? localPath : null;
    var identity = quickIdentity;
    if (resolvedLocalPath != null) {
      identity = await computeAudioSourceIdentity(
        track,
        localAudioPath: resolvedLocalPath,
      );
      // 若最初只有 work/track 临时键，拿到内容指纹后再查一次缓存。
      if (identity.sourceKey != quickIdentity.sourceKey ||
          (identity.fingerprint != null && quickIdentity.fingerprint == null)) {
        final hit = await _cache.findByIdentity(identity);
        if (hit != null) {
          final bytes = await _cache.readVoiceBytes(hit);
          if (bytes != null) {
            onProgress?.call(1.0, '已复用该音频的本地音色');
            return _handleFromRecord(hit, bytes);
          }
        }
      }
    } else {
      final url = track.url.trim();
      final scheme = Uri.tryParse(url)?.scheme.toLowerCase();
      if (url.isEmpty || (scheme != 'http' && scheme != 'https')) {
        throw LocalVoiceProvisionException(
          '当前音频尚未缓存且没有可用网络地址，无法自动克隆音色',
        );
      }
      if (_sliceRemoteAudio == null) {
        throw LocalVoiceProvisionException(
          '当前环境不支持在线截取参考人声，请等待音频缓存完成后重试',
        );
      }
      onProgress?.call(
        0.15,
        '正在从当前音频在线截取参考人声（只读取约 6 秒，无需等整首下载）…',
      );
    }

    Object? lastError;
    for (var i = 0; i < attempts.length; i++) {
      final segment = attempts[i];
      final seconds =
          ((segment.endMs - segment.startMs) / 1000).toStringAsFixed(1);
      onProgress?.call(
        0.35,
        resolvedLocalPath != null
            ? '正在切取 $seconds 秒参考人声…'
            : '正在在线切取 $seconds 秒参考人声…',
      );
      Float32List samples;
      try {
        final localSource = resolvedLocalPath;
        if (localSource != null) {
          samples = await _extractor.extractPcm24k(
            localAudioPath: localSource,
            startMs: segment.startMs,
            endMs: segment.endMs,
          );
        } else {
          samples = await _sliceRemoteAudio!(
            track: track,
            startMs: segment.startMs,
            endMs: segment.endMs,
          );
        }
      } catch (error) {
        lastError = error;
        continue;
      }
      if (samples.length > _maxSamples) {
        samples = Float32List.sublistView(samples, 0, _maxSamples);
      }
      if (samples.length < _minSamples) {
        lastError = '参考人声过短（<0.5 秒）';
        continue;
      }

      onProgress?.call(0.65, '正在本地克隆音色（首次约 1–3 秒）…');
      final Uint8List voiceBytes;
      try {
        voiceBytes = await _encodeVoice(samples);
      } catch (error) {
        throw LocalVoiceProvisionException(
          '本地克隆音色失败：${_shortError(error)}',
          cause: error,
        );
      }
      if (voiceBytes.length < 12 ||
          voiceBytes[0] != 0x50 ||
          voiceBytes[1] != 0x4B ||
          voiceBytes[2] != 0x56 ||
          voiceBytes[3] != 0x31) {
        throw LocalVoiceProvisionException('本地克隆音色失败：音色数据格式异常');
      }

      onProgress?.call(0.9, '正在保存本地音色缓存…');
      final saved = await _cache.save(
        sourceKey: identity.sourceKey,
        fingerprint: identity.fingerprint,
        voiceBytes: voiceBytes,
        referenceStartMs: segment.startMs,
        referenceEndMs: segment.endMs,
        referenceDurationMs: samples.length * 1000 ~/ 24000,
      );
      final handle = LocalVoiceHandle(
        sourceKey: identity.sourceKey,
        voiceKey: 'pokka_${saved.id}',
        voicePath: saved.voiceFile,
        voiceBytes: voiceBytes,
        reused: false,
      );
      onProgress?.call(1.0, '本地音色已就绪');
      return handle;
    }

    throw LocalVoiceProvisionException(
      '自动切取参考人声失败${lastError == null ? '' : '：${_shortError(lastError)}'}',
      cause: lastError,
    );
  }

  List<ReferenceVoiceSegment> _buildAttempts(List<LyricLine> lyrics) {
    final candidates = findReferenceSegments(
      lyrics,
      targetMs: 6000,
      minMs: _minSegmentMs,
      maxMs: _maxSegmentMs,
    );
    final attempts = <ReferenceVoiceSegment>[];
    for (final item in candidates) {
      var start = item.startMs;
      if (start < 0) start = 0;
      var end = item.endMs;
      if (end > start + _maxSegmentMs) end = start + _maxSegmentMs;
      if (end - start < _minSegmentMs) continue;
      attempts.add(
        ReferenceVoiceSegment(startMs: start, endMs: end, texts: item.texts),
      );
      if (attempts.length >= 4) break;
    }
    // 首用优先取时间靠前且时长接近 6 秒的片段：在线切片只需读取开头数秒数据，
    // 比选中段/尾段更快出声；失败时再依次尝试后面的候选。
    attempts.sort((a, b) {
      final da = ((a.endMs - a.startMs) - 6000).abs();
      final db = ((b.endMs - b.startMs) - 6000).abs();
      if (da != db) return da.compareTo(db);
      return a.startMs.compareTo(b.startMs);
    });
    if (attempts.isEmpty) {
      for (final line in lyrics) {
        if (!isValidLyricText(line.text)) continue;
        var start = line.startTime.inMilliseconds;
        if (start < 0) start = 0;
        var end = line.endTime.inMilliseconds;
        if (end - start < _minSegmentMs) end = start + 6000;
        if (end - start > _maxSegmentMs) end = start + _maxSegmentMs;
        attempts.add(
          ReferenceVoiceSegment(
            startMs: start,
            endMs: end,
            texts: <String>[line.text.trim()],
          ),
        );
        break;
      }
    }
    return attempts;
  }

  String _shortError(Object? error) {
    if (error == null) return '未知错误';
    final text = error.toString();
    final clean = text.startsWith('Exception: ') ? text.substring(11) : text;
    return clean.length > 160 ? '${clean.substring(0, 160)}…' : clean;
  }
}
