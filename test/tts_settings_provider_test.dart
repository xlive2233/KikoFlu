import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/voice_profile_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> pumpLoad() async => Future<void>.delayed(const Duration(milliseconds: 100));

  test('配音音量默认 100%，持久化并可恢复默认', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();

    expect(container.read(ttsSettingsProvider).ttsVolume, 1.0);
    await notifier.setTtsVolume(0.65);
    expect(container.read(ttsSettingsProvider).ttsVolume, closeTo(0.65, 1e-9));

    final prefs = await SharedPreferences.getInstance();
    final decoded = jsonDecode(prefs.getString(TtsSettingsNotifier.preferenceKey)!) as Map<String, Object?>;
    expect(decoded['ttsVolume'], closeTo(0.65, 1e-9));

    final fresh = TtsSettingsNotifier(prefs: prefs);
    await pumpLoad();
    expect(fresh.state.ttsVolume, closeTo(0.65, 1e-9));

    await fresh.resetReferenceAudioSettings();
    expect(fresh.state.ttsVolume, 1.0);
  });

  test('语言覆盖、降噪档位、裁剪开关持久化；旧顺序值归一为先降噪', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();

    await notifier.setPokkaLanguageMode('ja');
    await notifier.setReferenceDenoiseLevel(2);
    await notifier.setReferenceTrimSilence(true);
    await notifier.setReferenceProcessingOrder('trim_first');

    final settings = container.read(ttsSettingsProvider);
    expect(settings.pokkaLanguageMode, 'ja');
    expect(settings.referenceDenoiseLevel, 2);
    expect(settings.referenceTrimSilence, isTrue);
    expect(settings.referenceProcessingOrder, 'denoise_first');
  });

  test('依赖服务 Provider 可被读取，音色列表初始为空', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(ttsGatewayProvider), isNotNull);
    expect(container.read(ttsCacheServiceProvider), isNotNull);
    expect(container.read(voiceProfileStoreProvider), isNotNull);
    expect(container.read(dubbingSynthesizerProvider), isNotNull);
    await container.read(voiceProfilesProvider.notifier).reload();
    expect(container.read(voiceProfilesProvider), isEmpty);
  });

  TtsVoiceProfile profile(String id, String remoteVoiceId, {bool isDefault = false}) =>
      TtsVoiceProfile(id: id, providerId: 'p1', remoteVoiceId: remoteVoiceId, name: id,
          createdAt: DateTime.fromMillisecondsSinceEpoch(0), isDefault: isDefault);

  test('reload 兼容旧数据：无默认时首个可用音色持久化为默认', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = VoiceProfileStore(prefs: prefs);
    final notifier = VoiceProfilesNotifier(store);
    await store.upsert(profile('p-empty', '   '));
    await store.upsert(profile('p-a', 'voice-a'));
    await store.upsert(profile('p-b', 'voice-b'));
    await notifier.reload();
    final loaded = await store.loadAll();
    expect(loaded.length, 3);
    expect(loaded.firstWhere((p) => p.id == 'p-a').isDefault, isTrue);
    expect(notifier.state.firstWhere((p) => p.id == 'p-a').isDefault, isTrue);
  });
}
