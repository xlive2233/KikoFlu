import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/services/voice_profile_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('初始为空列表；upsert 后可读取', () async {
    final prefs = await SharedPreferences.getInstance();
    final tempDir = await Directory.systemTemp.createTemp('tts-profile');
    final store = VoiceProfileStore(
      prefs: prefs,
      documentsDirProvider: () async => tempDir,
    );

    expect(await store.loadAll(), isEmpty);

    final profile = TtsVoiceProfile(
      id: 'profile-1',
      providerId: 'fish-default',
      remoteVoiceId: 'voice-abc',
      name: '测试音色',
      createdAt: DateTime(2026, 12, 27),
    );
    await store.upsert(profile);

    final all = await store.loadAll();
    expect(all.length, 1);
    expect(all.first.remoteVoiceId, 'voice-abc');
    await tempDir.delete(recursive: true);
  });

  test('createSampleFile 写入样本字节；delete 级联删除样本文件', () async {
    final prefs = await SharedPreferences.getInstance();
    final tempDir = await Directory.systemTemp.createTemp('tts-profile-file');
    final store = VoiceProfileStore(
      prefs: prefs,
      documentsDirProvider: () async => tempDir,
    );

    final bytes = Uint8List.fromList([1, 3, 5, 7]);
    final sampleFile =
        await store.createSampleFile('profile-2', bytes, 'wav');
    expect(await sampleFile.exists(), isTrue);
    expect(await sampleFile.readAsBytes(), bytes);

    final profile = TtsVoiceProfile(
      id: 'profile-2',
      providerId: 'fish-default',
      remoteVoiceId: 'voice-xyz',
      name: '级联删除音色',
      samplePath: sampleFile.path,
      createdAt: DateTime(2026, 12, 27),
    );
    await store.upsert(profile);
    await store.delete('profile-2');

    expect(await store.loadAll(), isEmpty);
    expect(await sampleFile.exists(), isFalse);
    await tempDir.delete(recursive: true);
  });

  test('默认音色唯一：新默认会取消旧默认标记', () async {
    final prefs = await SharedPreferences.getInstance();
    final tempDir = await Directory.systemTemp.createTemp('tts-profile-default');
    final store = VoiceProfileStore(
      prefs: prefs,
      documentsDirProvider: () async => tempDir,
    );

    final first = TtsVoiceProfile(
      id: 'p1',
      providerId: 'fish-default',
      remoteVoiceId: 'v1',
      name: '音色一',
      isDefault: true,
      createdAt: DateTime(2026, 12, 27),
    );
    final second = TtsVoiceProfile(
      id: 'p2',
      providerId: 'fish-default',
      remoteVoiceId: 'v2',
      name: '音色二',
      isDefault: true,
      createdAt: DateTime(2026, 12, 27),
    );
    await store.upsert(first);
    await store.upsert(second);

    final all = await store.loadAll();
    expect(all.where((p) => p.isDefault).length, 1);
    final defaultProfile = await store.defaultProfile();
    expect(defaultProfile?.id, 'p2');
    await tempDir.delete(recursive: true);
  });
}
