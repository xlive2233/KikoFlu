import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/services/dubbing/audio_source_identity.dart';
import 'package:kikoeru_flutter/src/services/dubbing/local_voice_cache.dart';
import 'package:kikoeru_flutter/src/services/dubbing/local_voice_provisioner.dart';
import 'package:kikoeru_flutter/src/services/dubbing/pokka_model_manager.dart';
import 'package:kikoeru_flutter/src/services/dubbing/reference_voice_extractor.dart';
import 'package:path/path.dart' as p;

class _FakeExtractor extends ReferenceVoiceExtractor {
  _FakeExtractor(this.samples)
      : super(documentsDirProvider: () async => Directory.systemTemp);

  final Float32List samples;
  int calls = 0;
  final List<String> ranges = [];

  @override
  Future<Float32List> extractPcm24k({
    required String localAudioPath,
    required int startMs,
    required int endMs,
  }) async {
    calls++;
    ranges.add('$startMs-$endMs');
    return samples;
  }
}

LyricLine _line(String text, int startMs, int endMs) => LyricLine(
      text: text,
      startTime: Duration(milliseconds: startMs),
      endTime: Duration(milliseconds: endMs),
    );

AudioTrack _track({String id = 't1', String? hash = 'abc', int workId = 7}) =>
    AudioTrack(
      id: id,
      title: '曲目 $id',
      url: 'https://example.com/$id.mp3',
      hash: hash,
      workId: workId,
    );

Uint8List _pkvoice() =>
    Uint8List.fromList(<int>[0x50, 0x4B, 0x56, 0x31, 0, 0, 0, 0, 1, 2, 3, 4]);

void main() {
  test('本地音色缓存：按音频身份复用，损坏文件自动清理', () async {
    final dir = await Directory.systemTemp.createTemp('local-voice-cache');
    final cache = LocalVoiceCache(documentsDirProvider: () async => dir);
    const identity = AudioSourceIdentity(
      sourceKey: 'hash:abc',
      fingerprint: 'fp123',
    );
    expect(await cache.findByIdentity(identity), isNull);

    final saved = await cache.save(
      sourceKey: 'hash:abc',
      fingerprint: 'fp123',
      voiceBytes: _pkvoice(),
      referenceStartMs: 1000,
      referenceEndMs: 7000,
      referenceDurationMs: 6000,
    );
    expect(File(saved.voiceFile).existsSync(), isTrue);

    final hit = await cache.findByIdentity(identity);
    expect(hit, isNotNull);
    expect(await cache.readVoiceBytes(hit!), _pkvoice());

    // 不同入口但同一音频指纹（work/track 临时键 → 本地文件内容指纹）也能命中。
    const byFingerprint = AudioSourceIdentity(
      sourceKey: 'fp:fp123',
      fingerprint: 'fp123',
    );
    expect(await cache.findByIdentity(byFingerprint), isNotNull);
    // 不同音频（不同 hash 且不同指纹）不能命中。
    const other = AudioSourceIdentity(
      sourceKey: 'hash:def',
      fingerprint: 'fp456',
    );
    expect(await cache.findByIdentity(other), isNull);

    // 破坏缓存文件后应视为未命中并清理记录。
    await File(saved.voiceFile).writeAsBytes(<int>[1, 2, 3]);
    expect(await cache.findByIdentity(identity), isNull);
    await dir.delete(recursive: true);
  });

  test('自动切片克隆：首次克隆并缓存，同一音频复用，同一作品不同音频分别克隆', () async {
    final dir = await Directory.systemTemp.createTemp('local-voice-provision');
    final cache = LocalVoiceCache(documentsDirProvider: () async => dir);
    final samples = Float32List(6 * 24000);
    for (var i = 0; i < samples.length; i++) {
      samples[i] = 0.01;
    }
    final extractor = _FakeExtractor(samples);
    var encodeCalls = 0;
    final lyrics = [
      _line('第一句', 0, 2000),
      _line('第二句', 2000, 4000),
      _line('第三句', 4000, 6000),
    ];
    final provisioner = LocalVoiceProvisioner(
      cache: cache,
      extractor: extractor,
      ensureLocalAudio: (_) async => '/tmp/fake-audio.mp3',
      encodeVoice: (data) async {
        encodeCalls++;
        expect(data.length, samples.length);
        return _pkvoice();
      },
    );

    final progress = <String>[];
    final first = await provisioner.provision(
      track: _track(id: 't1', hash: 'abc', workId: 7),
      lyrics: lyrics,
      onProgress: (_, message) => progress.add(message),
    );
    expect(first.reused, isFalse);
    expect(first.sourceKey, 'hash:abc');
    expect(first.voiceBytes, _pkvoice());
    expect(File(first.voicePath).existsSync(), isTrue);
    expect(extractor.calls, 1);
    expect(encodeCalls, 1);
    expect(progress.any((m) => m.contains('克隆')), isTrue);
    expect(progress.last, '本地音色已就绪');

    final second = await provisioner.provision(
      track: _track(id: 't1', hash: 'abc', workId: 7),
      lyrics: lyrics,
    );
    expect(second.reused, isTrue);
    expect(second.voiceKey, first.voiceKey);
    expect(second.voiceBytes, _pkvoice());
    expect(extractor.calls, 1);
    expect(encodeCalls, 1);

    // 同一作品内不同音频（不同 hash）必须分别克隆。
    final otherAudio = await provisioner.provision(
      track: _track(id: 't2', hash: 'def', workId: 7),
      lyrics: lyrics,
    );
    expect(otherAudio.reused, isFalse);
    expect(otherAudio.sourceKey, 'hash:def');
    expect(otherAudio.voiceKey, isNot(first.voiceKey));
    expect(extractor.calls, 2);
    expect(encodeCalls, 2);
    await dir.delete(recursive: true);
  });

  test('并发准备同一音频 single-flight，只克隆一次', () async {
    final dir = await Directory.systemTemp.createTemp('local-voice-flight');
    final cache = LocalVoiceCache(documentsDirProvider: () async => dir);
    final gate = Completer<void>();
    var encodeCalls = 0;
    final extractor = _FakeExtractor(Float32List(4 * 24000));
    final provisioner = LocalVoiceProvisioner(
      cache: cache,
      extractor: extractor,
      ensureLocalAudio: (_) async => '/tmp/audio.mp3',
      encodeVoice: (data) async {
        encodeCalls++;
        await gate.future;
        return _pkvoice();
      },
    );
    final t1 = provisioner.provision(
      track: _track(hash: 'same'),
      lyrics: [_line('一句', 0, 4000)],
    );
    final t2 = provisioner.provision(
      track: _track(hash: 'same'),
      lyrics: [_line('一句', 0, 4000)],
    );
    gate.complete();
    final results = await Future.wait([t1, t2]);
    expect(encodeCalls, 1);
    expect(identical(results[0], results[1]), isTrue);
    await dir.delete(recursive: true);
  });

  test('Pokka 模型管理器：已校验目录直接复用，删除后状态清除', () async {
    final dir = await Directory.systemTemp.createTemp('pokka-model-test');
    final manager = PokkaModelManager(documentsDirProvider: () async => dir);
    expect(await manager.isInstalled(), isFalse);
    final bundle = await manager.modelDirectory();
    await bundle.create(recursive: true);
    await File(p.join(bundle.path, 'config.json')).writeAsString('{}');
    await File(p.join(bundle.path, 'tokenizer-v5.json')).writeAsString('{}');
    await File(p.join(bundle.path, 'frontend-pin.json')).writeAsString('{}');
    final modelFile = File(p.join(bundle.path, 'model.safetensors'));
    final raf = await modelFile.open(mode: FileMode.write);
    await raf.truncate(PokkaModelConfig.expectedModelSize);
    await raf.close();
    await File(p.join(bundle.path, '.verified')).writeAsString(
      PokkaModelConfig.expectedModelSha256,
    );

    expect(await manager.isInstalled(), isTrue);
    final ready = await manager.ensureInstalled(onProgress: (_, __) {});
    expect(ready.path, bundle.path);
    await manager.deleteInstalled();
    expect(await manager.isInstalled(), isFalse);
    await dir.delete(recursive: true);
  });

  test('流式曲目未下载整首时：直接在线只切参考音片段并克隆，不等待整首缓存', () async {
    final dir = await Directory.systemTemp.createTemp('local-voice-remote');
    final cache = LocalVoiceCache(documentsDirProvider: () async => dir);
    final samples = Float32List(5 * 24000);
    for (var i = 0; i < samples.length; i++) {
      samples[i] = 0.02;
    }
    final extractor = _FakeExtractor(samples);
    var remoteSliceCalls = 0;
    final progress = <String>[];
    final provisioner = LocalVoiceProvisioner(
      cache: cache,
      extractor: extractor,
      // 模拟当前曲目仍处于流式播放，没有完整本地文件/整首缓存。
      ensureLocalAudio: (_) async => null,
      sliceRemoteAudio: ({
        required AudioTrack track,
        required int startMs,
        required int endMs,
      }) async {
        remoteSliceCalls++;
        expect(track.url, startsWith('https://'));
        expect(endMs - startMs, inInclusiveRange(3000, 8000));
        return samples;
      },
      encodeVoice: (data) async => _pkvoice(),
    );

    final handle = await provisioner.provision(
      track: _track(id: 'stream1', hash: 'stream-hash', workId: 9),
      lyrics: [_line('开头一句', 0, 6000), _line('第二句', 6000, 12000)],
      onProgress: (_, message) => progress.add(message),
    );
    expect(remoteSliceCalls, 1);
    expect(extractor.calls, 0);
    expect(handle.reused, isFalse);
    expect(handle.sourceKey, 'hash:stream-hash');
    expect(progress.any((m) => m.contains('无需等整首下载')), isTrue);
    await dir.delete(recursive: true);
  });
}

