import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/auto_voice_provisioner.dart';
import 'package:kikoeru_flutter/src/services/dubbing/reference_voice_extractor.dart';
import 'package:kikoeru_flutter/src/services/dubbing/tts_gateway.dart';
import 'package:kikoeru_flutter/src/services/voice_profile_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeGateway implements TtsGateway {
  FakeGateway({this.cloneFail, this.throwException});

  int cloneCalls = 0;
  TtsException? throwException;
  TtsException? cloneFail;

  @override
  TtsProviderCapabilities capabilitiesFor(TtsProviderConfig config) =>
      TtsProviderCapabilities(
        supportsVoiceClone: config.protocol == TtsProtocolType.fishAudio,
      );

  @override
  Future<TtsCloneResult> cloneVoice({
    required TtsProviderConfig config,
    required String samplePath,
    required String title,
    String? description,
  }) async {
    cloneCalls++;
    if (throwException != null) throw throwException!;
    if (cloneFail != null) throw cloneFail!;
    return TtsCloneResult(remoteVoiceId: 'remote-$cloneCalls');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeExtractor implements ReferenceVoiceExtractor {
  FakeExtractor({this.extractFail});

  int extractCalls = 0;
  Object? extractFail;

  @override
  Future<ReferenceSampleResult> extract({
    required String trackHash,
    required List<LyricLine> lines,
    String? localAudioPath,
    required int startMs,
    required int endMs,
  }) async {
    extractCalls++;
    if (extractFail != null) throw extractFail!;
    final dir = await Directory.systemTemp.createTemp('fake-sample');
    final file = File('${dir.path}/sample.wav');
    await file.writeAsBytes(Uint8List.fromList([1, 2, 3, 4]));
    return ReferenceSampleResult(
      file: file,
      sizeBytes: 4,
      durationMs: endMs - startMs,
      sampleHash: 'sample-hash-$extractCalls',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

LyricLine _line(int startMs, int endMs, String text) => LyricLine(
      startTime: Duration(milliseconds: startMs),
      endTime: Duration(milliseconds: endMs),
      text: text,
    );

const fishConfig = TtsProviderConfig(
  id: 'fish-default',
  name: 'Fish Audio',
  protocol: TtsProtocolType.fishAudio,
  baseUrl: 'https://api.fish.audio',
  model: 's3-pro-free',
  apiKey: 'test-key',
);

AudioTrack _track({
  String id = 't1',
  String? hash,
  int? workId,
  String title = '测试曲目',
}) =>
    AudioTrack(
      id: id,
      title: title,
      url: 'https://example.com/$id.mp3',
      workId: workId,
      hash: hash,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<VoiceProfileStore> makeStore() async {
    final prefs = await SharedPreferences.getInstance();
    final tempDir = await Directory.systemTemp.createTemp('provisioner-store');
    return VoiceProfileStore(
      prefs: prefs,
      documentsDirProvider: () async => tempDir,
    );
  }

  test('首次克隆保存 profile：sourceKey 正确、确定性 id、不覆盖已有默认音色', () async {
    final store = await makeStore();
    // 预置一条默认音色，确保新克隆不夺默认。
    await store.upsert(TtsVoiceProfile(
      id: 'default-old',
      providerId: 'fish-default',
      remoteVoiceId: 'remote-old',
      name: '旧默认',
      createdAt: DateTime.fromMillisecondsSinceEpoch(1),
      isDefault: true,
    ));

    final gateway = FakeGateway();
    final extractor = FakeExtractor();
    String? localPath;
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: gateway,
      extractor: extractor,
      ensureLocalAudio: (track) async => localPath ??= '/tmp/local-${track.id}.mp3',
    );

    final lyrics = [
      _line(0, 4000, '第一段人声歌词内容'),
      _line(4200, 8000, '第二段人声歌词内容'),
      _line(8300, 12000, '第三段人声歌词内容'),
    ];
    final track = _track(hash: 'HASH-ONE');

    final result = await provisioner.ensureVoice(
      track: track,
      lyrics: lyrics,
      config: fishConfig,
    );

    expect(result.reused, isFalse);
    expect(result.cloned, isTrue);
    expect(gateway.cloneCalls, 1);
    expect(result.profile.sourceKey, 'hash:hash-one');
    expect(result.profile.isDefault, isFalse);

    final all = await store.loadAll();
    expect(all.length, 2);
    final saved = all.firstWhere((p) => p.id == result.profile.id);
    expect(saved.sourceKey, 'hash:hash-one');
    expect(saved.audioFingerprint, '');
    expect(saved.remoteVoiceId, 'remote-1');

    final defaultProfile = await store.defaultProfile();
    expect(defaultProfile?.id, 'default-old');

    // 确定性 id：同一 provider + sourceKey 重算应一致。
    final expectedId = autoProfileIdFor('fish-default', 'hash:hash-one');
    expect(result.profile.id, expectedId);
  });

  test('同一音频第二次直接复用，clone 调用次数仍为 1', () async {
    final store = await makeStore();
    final gateway = FakeGateway();
    final extractor = FakeExtractor();
    var ensureCalls = 0;
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: gateway,
      extractor: extractor,
      ensureLocalAudio: (track) async {
        ensureCalls++;
        return '/tmp/local-${track.id}.mp3';
      },
    );
    final lyrics = [
      _line(0, 5000, '第一段人声歌词内容'),
      _line(5300, 10000, '第二段人声歌词内容'),
    ];
    final track = _track(hash: 'SAME-HASH');

    final first = await provisioner.ensureVoice(
      track: track,
      lyrics: lyrics,
      config: fishConfig,
    );
    final second = await provisioner.ensureVoice(
      track: track,
      lyrics: lyrics,
      config: fishConfig,
    );

    expect(gateway.cloneCalls, 1);
    expect(second.reused, isTrue);
    expect(second.cloned, isFalse);
    expect(second.profile.id, first.profile.id);
    // 第二次命中快速复用，不再调用本地音频获取。
    expect(ensureCalls, 1);
  });

  test('同一作品不同 hash 分别克隆（2 次）', () async {
    final store = await makeStore();
    final gateway = FakeGateway();
    final extractor = FakeExtractor();
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: gateway,
      extractor: extractor,
      ensureLocalAudio: (track) async => '/tmp/local-${track.id}.mp3',
    );
    final lyrics = [
      _line(0, 5000, '人声歌词第一段内容'),
      _line(5300, 10000, '人声歌词第二段内容'),
    ];

    final t1 = _track(id: 'ta', hash: 'WORK-HASH-A', workId: 11);
    final t2 = _track(id: 'tb', hash: 'WORK-HASH-B', workId: 11);

    await provisioner.ensureVoice(track: t1, lyrics: lyrics, config: fishConfig);
    await provisioner.ensureVoice(track: t2, lyrics: lyrics, config: fishConfig);

    expect(gateway.cloneCalls, 2);
    final profiles = await store.loadAll();
    expect(profiles.length, 2);
  });

  test('无 hash 的同一文件第二次靠指纹命中复用', () async {
    final store = await makeStore();
    final gateway = FakeGateway();
    final extractor = FakeExtractor();

    final dir = await Directory.systemTemp.createTemp('provisioner-local');
    final file = File('${dir.path}/same.mp3');
    await file.writeAsBytes(Uint8List.fromList([7, 7, 7, 7]));

    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: gateway,
      extractor: extractor,
      ensureLocalAudio: (track) async => file.path,
    );
    final lyrics = [
      _line(0, 5000, '人声歌词第一段内容'),
      _line(5300, 10000, '人声歌词第二段内容'),
    ];

    final first = await provisioner.ensureVoice(
      track: _track(id: 'na1'),
      lyrics: lyrics,
      config: fishConfig,
    );
    final second = await provisioner.ensureVoice(
      track: _track(id: 'na2'),
      lyrics: lyrics,
      config: fishConfig,
    );

    expect(gateway.cloneCalls, 1);
    expect(second.reused, isTrue);
    expect(second.profile.id, first.profile.id);
    await dir.delete(recursive: true);
  });

  test('缺 Fish API Key 抛 missingApiKey；不支持克隆协议抛 unsupportedProvider',
      () async {
    final store = await makeStore();
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: FakeGateway(),
      extractor: FakeExtractor(),
      ensureLocalAudio: (track) async => '/tmp/x.mp3',
    );
    final lyrics = [_line(0, 5000, '人声歌词第一段内容')];

    const noKey = TtsProviderConfig(
      id: 'fish-default',
      name: 'Fish Audio',
      protocol: TtsProtocolType.fishAudio,
      apiKey: '',
      proxyToken: '',
    );
    VoiceProvisionException? missingKey;
    try {
      await provisioner.ensureVoice(track: _track(), lyrics: lyrics, config: noKey);
    } catch (e) {
      missingKey = e is VoiceProvisionException ? e : null;
    }
    expect(missingKey, isNotNull);
    expect(missingKey!.code, VoiceProvisionErrorCode.missingApiKey);
    expect(missingKey.message, '配音未配置 Fish Audio API Key');

    const custom = TtsProviderConfig(
      id: 'custom-http',
      name: '自定义',
      protocol: TtsProtocolType.customHttp,
    );
    VoiceProvisionException? unsupported;
    try {
      await provisioner.ensureVoice(track: _track(), lyrics: lyrics, config: custom);
    } catch (e) {
      unsupported = e is VoiceProvisionException ? e : null;
    }
    expect(unsupported, isNotNull);
    expect(unsupported!.code, VoiceProvisionErrorCode.unsupportedProvider);
    expect(unsupported.message, '当前配音服务不支持音色克隆');
  });

  test('无法获取本地音频抛 missingAudioFile，文案不含“请先下载”', () async {
    final store = await makeStore();
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: FakeGateway(),
      extractor: FakeExtractor(),
      ensureLocalAudio: (track) async => null,
    );
    final lyrics = [_line(0, 5000, '人声歌词第一段内容')];
    VoiceProvisionException? error;
    try {
      await provisioner.ensureVoice(track: _track(), lyrics: lyrics, config: fishConfig);
    } catch (e) {
      error = e is VoiceProvisionException ? e : null;
    }
    expect(error, isNotNull);
    final ve = error!;
    expect(ve.code, VoiceProvisionErrorCode.missingAudioFile);
    expect(ve.message, '无法获取当前音频文件，请检查网络后重试');
    expect(ve.message.contains('下载'), isFalse);
  });

  test('无可用参考段抛 noReferenceSegment；切片失败抛 extractionFailed', () async {
    final store = await makeStore();

    final noSegmentProvisioner = AutoVoiceProvisioner(
      store: store,
      gateway: FakeGateway(),
      extractor: FakeExtractor(),
      ensureLocalAudio: (track) async => '/tmp/x.mp3',
    );
    final emptyLyrics = <LyricLine>[];
    VoiceProvisionException? noSegment;
    try {
      await noSegmentProvisioner.ensureVoice(
          track: _track(), lyrics: emptyLyrics, config: fishConfig);
    } catch (e) {
      noSegment = e is VoiceProvisionException ? e : null;
    }
    expect(noSegment, isNotNull);
    expect(noSegment!.code, VoiceProvisionErrorCode.noReferenceSegment);
    expect(noSegment.message, '无可用人声片段，无法克隆音色');

    final failingExtractor = FakeExtractor(extractFail: Exception('slice boom'));
    final extractionProvisioner = AutoVoiceProvisioner(
      store: store,
      gateway: FakeGateway(),
      extractor: failingExtractor,
      ensureLocalAudio: (track) async => '/tmp/x.mp3',
    );
    VoiceProvisionException? extractionError;
    try {
      await extractionProvisioner.ensureVoice(
          track: _track(),
          lyrics: [_line(0, 5000, '人声歌词第一段内容')],
          config: fishConfig);
    } catch (e) {
      extractionError = e is VoiceProvisionException ? e : null;
    }
    expect(extractionError, isNotNull);
    final ve = extractionError!;
    expect(ve.code, VoiceProvisionErrorCode.extractionFailed);
    expect(ve.message, '参考人声切片失败，请稍后重试');
    expect(ve.cause, isNotNull);
  });

  test('克隆异常按 HTTP 状态映射中文文案；401/402/429 与其他 providerMessage',
      () async {
    Future<VoiceProvisionException> run(TtsException ttsError) async {
      final store = await makeStore();
      final gateway = FakeGateway(throwException: ttsError);
      final provisioner = AutoVoiceProvisioner(
        store: store,
        gateway: gateway,
        extractor: FakeExtractor(),
        ensureLocalAudio: (track) async => '/tmp/x.mp3',
      );
      VoiceProvisionException? error;
      try {
        await provisioner.ensureVoice(
            track: _track(),
            lyrics: [_line(0, 5000, '人声歌词第一段内容')],
            config: fishConfig);
      } catch (e) {
        error = e is VoiceProvisionException ? e : null;
      }
      return error!;
    }

    final unauthorized = await run(const TtsException(
      message: 'x',
      statusCode: 401,
    ));
    expect(unauthorized.code, VoiceProvisionErrorCode.cloneFailed);
    expect(unauthorized.message, 'API Key 无效或已过期');

    final payment = await run(const TtsException(
      message: 'x',
      statusCode: 402,
    ));
    expect(payment.message, '配音额度不足，请稍后重试');

    final rate = await run(const TtsException(
      message: 'x',
      statusCode: 429,
    ));
    expect(rate.message, '请求过于频繁，请稍后重试');

    final longMessage = await run(TtsException(
      message: 'x',
      statusCode: 500,
      providerMessage: 'A' * 60,
    ));
    expect(longMessage.message.length, lessThanOrEqualTo(41));
    expect(longMessage.message, endsWith('…'));

    final plain = await run(const TtsException(message: 'x', statusCode: 503));
    expect(plain.message, '音色克隆失败，请稍后重试');
  });

  test('克隆失败不写 profile；失败后允许重试', () async {
    final store = await makeStore();
    final gateway = FakeGateway(
      throwException: const TtsException(message: 'boom', statusCode: 500),
    );
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: gateway,
      extractor: FakeExtractor(),
      ensureLocalAudio: (track) async => '/tmp/x.mp3',
    );
    final lyrics = [_line(0, 5000, '人声歌词第一段内容')];

    VoiceProvisionException? failed;
    try {
      await provisioner.ensureVoice(
          track: _track(hash: 'RETRY'), lyrics: lyrics, config: fishConfig);
    } catch (e) {
      failed = e is VoiceProvisionException ? e : null;
    }
    expect(failed, isNotNull);
    expect(await store.loadAll(), isEmpty);

    // 重试：网关恢复后克隆成功。
    gateway.throwException = null;
    final retry = await provisioner.ensureVoice(
      track: _track(hash: 'RETRY'),
      lyrics: lyrics,
      config: fishConfig,
    );
    expect(retry.cloned, isTrue);
    expect((await store.loadAll()).length, 1);
  });

  test('并发同音频 single-flight 只克隆一次', () async {
    final store = await makeStore();
    final gateway = FakeGateway();
    final extractor = FakeExtractor();
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: gateway,
      extractor: extractor,
      ensureLocalAudio: (track) async => '/tmp/local-${track.id}.mp3',
    );
    final lyrics = [
      _line(0, 5000, '人声歌词第一段内容'),
      _line(5300, 10000, '人声歌词第二段内容'),
    ];
    final track = _track(hash: 'CONCURRENT');

    final futures = List.generate(
      4,
      (_) => provisioner.ensureVoice(track: track, lyrics: lyrics, config: fishConfig),
    );
    final results = await Future.wait(futures);

    expect(gateway.cloneCalls, 1);
    expect(results.every((r) => r.profile.id == results.first.profile.id), isTrue);
    expect(results.every((r) => r.cloned || r.reused), isTrue);
  });

  test('宽松兜底：短字幕分组后命中 2–30s 连续片段', () async {
    final store = await makeStore();
    final gateway = FakeGateway();
    final extractor = FakeExtractor();
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: gateway,
      extractor: extractor,
      ensureLocalAudio: (track) async => '/tmp/x.mp3',
    );
    // 各行都短，总时长落在兜底区间；主选段（8–15s）为空时走兜底分组。
    final shortLyrics = [
      _line(0, 1500, '短句一'),
      _line(1600, 3000, '短句二'),
      _line(3100, 4500, '短句三'),
    ];
    final result = await provisioner.ensureVoice(
      track: _track(hash: 'FALLBACK'),
      lyrics: shortLyrics,
      config: fishConfig,
    );
    expect(result.cloned, isTrue);
    expect(gateway.cloneCalls, 1);
  });

  test('findReusableProfile 不下载不克隆；store 查询按身份与 providerId 过滤',
      () async {
    final store = await makeStore();
    await store.upsert(TtsVoiceProfile(
      id: 'p-match',
      providerId: 'fish-default',
      remoteVoiceId: 'remote-match',
      name: '匹配',
      createdAt: DateTime.fromMillisecondsSinceEpoch(1),
      sourceKey: 'hash:store-hash',
    ));
    await store.upsert(TtsVoiceProfile(
      id: 'p-other-provider',
      providerId: 'eleven-labs',
      remoteVoiceId: 'remote-other',
      name: '其他厂商',
      createdAt: DateTime.fromMillisecondsSinceEpoch(1),
      sourceKey: 'hash:store-hash',
    ));

    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: FakeGateway(),
      extractor: FakeExtractor(),
      ensureLocalAudio: (track) async => throw StateError('不应调用本地音频获取'),
    );

    final reused = await provisioner.findReusableProfile(
      track: _track(hash: 'STORE-HASH'),
      config: fishConfig,
    );
    expect(reused, isNotNull);
    expect(reused!.id, 'p-match');
  });

  test('旧数据 providerId 为空串时兼容视为同厂商匹配', () async {
    final store = await makeStore();
    await store.upsert(TtsVoiceProfile(
      id: 'p-legacy-provider',
      providerId: '',
      remoteVoiceId: 'remote-legacy',
      name: '旧数据',
      createdAt: DateTime.fromMillisecondsSinceEpoch(1),
      sourceKey: 'hash:legacy-hash',
    ));
    final provisioner = AutoVoiceProvisioner(
      store: store,
      gateway: FakeGateway(),
      extractor: FakeExtractor(),
      ensureLocalAudio: (track) async => throw StateError('不应调用'),
    );
    final hit = await provisioner.findReusableProfile(
      track: _track(hash: 'LEGACY-HASH'),
      config: fishConfig,
    );
    expect(hit?.id, 'p-legacy-provider');
  });
}
