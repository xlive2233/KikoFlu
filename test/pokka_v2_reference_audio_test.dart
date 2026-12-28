
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/dubbing/audio_source_identity.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_controller.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_player.dart';
import 'package:kikoeru_flutter/src/services/dubbing/local_voice_cache.dart';
import 'package:kikoeru_flutter/src/services/dubbing/pokka_model_manager.dart';

class _FakePlayer implements DubbingAudioPort {
  @override
  Future<void> playFile(File file, {double volume = 1.0, double speed = 1.0}) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> pause() async {}

  @override
  Future<void> setSpeed(double speed) async {}
}


Future<Directory> _writeBundle(
  Directory docs,
  String manifestVersion, {
  bool verified = false,
}) async {
  final bundle = Directory(
    '${docs.path}/pokka_models/${PokkaModelConfig.modelDirName}',
  );
  await bundle.create(recursive: true);
  await File('${bundle.path}/config.json').writeAsString('{}');
  final model = File('${bundle.path}/model.safetensors');
  final handle = await model.open(mode: FileMode.write);
  await handle.truncate(PokkaModelConfig.expectedModelSize);
  await handle.close();
  await File('${bundle.path}/tokenizer-v5.json').writeAsString('[]');
  await File('${bundle.path}/manifest.json')
      .writeAsString(jsonEncode(<String, Object?>{'version': manifestVersion}));
  final dict = Directory('${bundle.path}/ja_dict');
  await dict.create(recursive: true);
  await File('${dict.path}/metadata.json').writeAsString('{}');
  if (verified) {
    await File('${bundle.path}/.verified')
        .writeAsString(PokkaModelConfig.expectedModelSha256);
  }
  return bundle;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('日语路由只按假名判定，纯汉字中文保持 zh', () {
    final controller = DubbingController(player: _FakePlayer());
    expect(controller.detectPokkaLanguage('お願いします'), 'ja');
    expect(controller.detectPokkaLanguage('カラオケ'), 'ja');
    expect(controller.detectPokkaLanguage('你好，世界'), 'zh');
    expect(controller.detectPokkaLanguage('机器人 clone voice'), 'zh');
  });

  test('手动 Pokka 语言覆盖强制 zh/ja，auto 沿用文本检测', () {
    final auto = DubbingController(player: _FakePlayer());
    expect(auto.resolvePokkaLanguage('お願いします'), 'ja');
    expect(auto.resolvePokkaLanguage('你好，世界'), 'zh');
    expect(auto.resolvePokkaLanguage('机器人 clone voice'), 'zh');

    final zhController = DubbingController(
      player: _FakePlayer(),
      initialSettings: const TtsSettings(pokkaLanguageMode: 'zh'),
    );
    expect(zhController.resolvePokkaLanguage('お願いします'), 'zh');

    final jaController = DubbingController(
      player: _FakePlayer(),
      initialSettings: const TtsSettings(pokkaLanguageMode: 'ja'),
    );
    expect(jaController.resolvePokkaLanguage('你好，世界'), 'ja');
  });

  test('v2 模型常量使用压缩包大小、v2 哈希与镜像源', () {
    expect(PokkaModelConfig.expectedArchiveSize, 170538463);
    expect(
      PokkaModelConfig.expectedArchiveSha256,
      'df6a9706c4777258cd5bd8a106fec9f5b730c2d69a373d7093cb3150eaaa1385',
    );
    expect(PokkaModelConfig.defaultUrls.first, contains('pokka_mini_v2.zip'));
    expect(PokkaModelConfig.defaultUrls.length, 2);
  });

  test('同一 voiceKey 并发保存只落一条缓存记录且字节可复用', () async {
    final dir = await Directory.systemTemp.createTemp('voice-cache-lock');
    addTearDown(() => dir.delete(recursive: true));
    final cache = LocalVoiceCache(documentsDirProvider: () async => dir);
    const identity = AudioSourceIdentity(sourceKey: 'hash:abc', fingerprint: 'fp-1');
    final bytes = Uint8List.fromList(<int>[0x50, 0x4B, 0x56, 0x31, 1, 2, 3, 4, 5, 6, 7, 8]);

    final saves = List.generate(
      10,
      (_) => cache.save(
        sourceKey: identity.sourceKey,
        fingerprint: identity.fingerprint,
        voiceBytes: bytes,
      ),
    );
    await Future.wait(saves);

    final hit = await cache.findByIdentity(identity);
    expect(hit, isNotNull);
    final cached = await cache.readVoiceBytes(hit!);
    expect(cached, bytes);

    final records = await cache.findRecordsForTest(identity);
    expect(records.length, 1);
  });
  test('v1 manifest 判定未就绪；v2 文件齐全且带校验标记后就绪', () async {
    final docs = await Directory.systemTemp.createTemp('pokka-model-ready');
    addTearDown(() => docs.delete(recursive: true));
    final manager = PokkaModelManager(documentsDirProvider: () async => docs);

    await _writeBundle(docs, 'v1');
    expect(await manager.isInstalled(), isFalse);

    await docs.list().forEach((entity) => entity.delete(recursive: true));
    await _writeBundle(docs, 'v2');
    expect(await manager.isInstalled(), isFalse);

    await _writeBundle(docs, 'v2', verified: true);
    expect(await manager.isInstalled(), isTrue);
  });

}
