import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/audio_source_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('旧 JSON 无 sourceKey/audioFingerprint 时加载为空串，新字段 round-trip', () {
    const legacyJson = <String, dynamic>{
      'id': 'legacy-1',
      'providerId': 'fish-default',
      'remoteVoiceId': 'voice-old',
      'name': '旧音色',
      'samplePath': '',
      'sampleHash': '',
      'durationMs': 0,
      'createdAt': 0,
      'isDefault': true,
    };
    final legacy = TtsVoiceProfile.fromJson(legacyJson);
    expect(legacy.sourceKey, '');
    expect(legacy.audioFingerprint, '');
    expect(legacy.isDefault, isTrue);
    expect(legacy.remoteVoiceId, 'voice-old');

    final encoded = legacy.toJson();
    expect(encoded['sourceKey'], '');
    expect(encoded['audioFingerprint'], '');

    final restored = TtsVoiceProfile.fromJson(encoded);
    expect(restored.sourceKey, '');
    expect(restored.audioFingerprint, '');
    expect(restored.isDefault, isTrue);

    final fresh = TtsVoiceProfile(
      id: 'fresh-1',
      providerId: 'fish-default',
      remoteVoiceId: 'voice-new',
      name: '新音色',
      createdAt: DateTime.fromMillisecondsSinceEpoch(1),
      sourceKey: 'hash:abc123',
      audioFingerprint: 'deadbeef',
    );
    final freshJson = fresh.toJson();
    final freshBack = TtsVoiceProfile.fromJson(freshJson);
    expect(freshBack.sourceKey, 'hash:abc123');
    expect(freshBack.audioFingerprint, 'deadbeef');
  });

  group('computeAudioSourceIdentity', () {
    test('hash 非空时优先生成 hash:<hash> 键（大小写归一）', () async {
      final track = AudioTrack(
        id: 't1',
        title: '曲目',
        url: 'https://example.com/a.mp3',
        workId: 7,
        hash: 'ABC123',
      );
      final identity = await computeAudioSourceIdentity(track);
      expect(identity.sourceKey, 'hash:abc123');
      expect(identity.fingerprint, isNull);
    });

    test('同一文件两次指纹一致；不同内容指纹不同', () async {
      final dir = await Directory.systemTemp.createTemp('identity-fp');
      final a = File('${dir.path}/a.bin');
      final b = File('${dir.path}/b.bin');
      await a.writeAsBytes([1, 2, 3, 4]);
      await b.writeAsBytes([9, 8, 7, 6]);

      final trackA = AudioTrack(
        id: 'ta',
        title: 'A',
        url: 'https://example.com/a',
      );
      final ia1 = await computeAudioSourceIdentity(trackA, localAudioPath: a.path);
      final ia2 = await computeAudioSourceIdentity(trackA, localAudioPath: a.path);
      final ib = await computeAudioSourceIdentity(trackA, localAudioPath: b.path);

      expect(ia1.sourceKey, startsWith('fp:'));
      expect(ia1.fingerprint, isNotNull);
      expect(ia1.fingerprint, ia2.fingerprint);
      expect(ia1.fingerprint, isNot(ib.fingerprint));
      await dir.delete(recursive: true);
    });

    test('无 hash 且无文件时兜底 work:<workId>:track:<trackId>，不同 track 不撞键', () async {
      final t1 = AudioTrack(
        id: 'track-x',
        title: 'X',
        url: 'https://example.com/x',
        workId: 3,
      );
      final t2 = AudioTrack(
        id: 'track-y',
        title: 'Y',
        url: 'https://example.com/y',
        workId: 3,
      );
      final i1 = await computeAudioSourceIdentity(t1);
      final i2 = await computeAudioSourceIdentity(t2);
      expect(i1.sourceKey, 'work:3:track:track-x');
      expect(i2.sourceKey, 'work:3:track:track-y');
      expect(i1.sourceKey, isNot(i2.sourceKey));
    });

    test('有 hash 时仍尽量填入本地文件指纹', () async {
      final dir = await Directory.systemTemp.createTemp('identity-hash-fp');
      final file = File('${dir.path}/c.bin');
      await file.writeAsBytes([5, 5, 5]);
      final track = AudioTrack(
        id: 'hc',
        title: 'H',
        url: 'https://example.com/h',
        hash: 'HASH1',
      );
      final identity = await computeAudioSourceIdentity(track, localAudioPath: file.path);
      expect(identity.sourceKey, 'hash:hash1');
      expect(identity.fingerprint, isNotNull);
      await dir.delete(recursive: true);
    });
  });

  group('profileMatchesAudioIdentity', () {
    AudioSourceIdentity identityOf(String key, [String? fp]) =>
        AudioSourceIdentity(sourceKey: key, fingerprint: fp);

    TtsVoiceProfile profileOf({
      String sourceKey = '',
      String fingerprint = '',
      String providerId = 'fish-default',
    }) =>
        TtsVoiceProfile(
          id: 'p',
          providerId: providerId,
          remoteVoiceId: 'v',
          name: 'n',
          createdAt: DateTime.fromMillisecondsSinceEpoch(0),
          sourceKey: sourceKey,
          audioFingerprint: fingerprint,
        );

    test('sourceKey 相同即匹配；空串不参与匹配', () {
      final identity = identityOf('hash:abc');
      expect(profileMatchesAudioIdentity(profileOf(sourceKey: 'hash:abc'), identity), isTrue);
      expect(profileMatchesAudioIdentity(profileOf(sourceKey: ''), identity), isFalse);
      expect(profileMatchesAudioIdentity(profileOf(sourceKey: 'hash:zzz'), identity), isFalse);
    });

    test('双方 fingerprint 相同可互认；profile 的 fp 等于 fp:<identity fp> 也命中', () {
      const fp = 'abcdef123456';
      final identity = identityOf('work:3:track:t', fp);
      expect(profileMatchesAudioIdentity(profileOf(fingerprint: fp), identity), isTrue);
      expect(
        profileMatchesAudioIdentity(profileOf(sourceKey: 'fp:$fp'), identity),
        isTrue,
      );
      expect(profileMatchesAudioIdentity(profileOf(fingerprint: 'other'), identity), isFalse);
    });

    test('hash 身份与指纹身份可跨入口互相命中', () async {
      final dir = await Directory.systemTemp.createTemp('identity-cross');
      final file = File('${dir.path}/d.bin');
      await file.writeAsBytes([1, 2, 3]);
      final hashTrack = AudioTrack(
        id: 'cross-h',
        title: 'H',
        url: 'https://example.com/h',
        hash: 'CROSS',
      );
      final hashIdentity = await computeAudioSourceIdentity(
        hashTrack,
        localAudioPath: file.path,
      );
      final plainTrack = AudioTrack(
        id: 'cross-p',
        title: 'P',
        url: 'https://example.com/p',
      );
      final plainIdentity = await computeAudioSourceIdentity(
        plainTrack,
        localAudioPath: file.path,
      );

      // 按指纹匹配：两条身份指纹相同 → profile 存指纹即可互相命中。
      final profile = profileOf(fingerprint: hashIdentity.fingerprint!);
      expect(profileMatchesAudioIdentity(profile, plainIdentity), isTrue);
      expect(profileMatchesAudioIdentity(profile, hashIdentity), isTrue);
      await dir.delete(recursive: true);
    });
  });
}
