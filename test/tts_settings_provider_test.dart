import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/local_tts_backend.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/voicebag_config.dart';
import 'package:kikoeru_flutter/src/services/voice_profile_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> pumpLoad() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  test('默认自带 Fish Audio 代理 provider', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(ttsSettingsProvider);
    await pumpLoad();

    final settings = container.read(ttsSettingsProvider);
    expect(
      settings.providers.any((p) => p.id == 'fish-default'),
      isTrue,
    );
    final fish = settings.providers.firstWhere((p) => p.id == 'fish-default');
    expect(fish.protocol, TtsProtocolType.fishAudio);
    expect(fish.baseUrl, 'https://api.fish.audio');
    expect(fish.model, 's3-pro-free');
    expect(fish.apiKey, '');
    expect(fish.proxyToken, '');
    // 默认走端内本地 Pokka Mini 克隆配音。
    expect(settings.useLocalEngine, isTrue);
    expect(settings.localBackend, LocalTtsBackend.pokkaMini);
  });

  test('provider 增删与激活切换持久化到 prefs', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();

    const custom = TtsProviderConfig(
      id: 'custom-1',
      name: '自定义接口',
      protocol: TtsProtocolType.customHttp,
      baseUrl: 'https://example.com/tts',
      model: 'm1',
    );
    await notifier.upsertProvider(custom);
    await notifier.setActiveProvider('custom-1');

    var settings = container.read(ttsSettingsProvider);
    expect(settings.providers.length, 2);
    expect(settings.activeProviderId, 'custom-1');

    await notifier.removeProvider('custom-1');
    settings = container.read(ttsSettingsProvider);
    expect(settings.providers.length, 1);
    expect(settings.activeProviderId, 'fish-default');

    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(TtsSettingsNotifier.preferenceKey);
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map<String, Object?>;
    expect(decoded['activeProviderId'], 'fish-default');
  });

  test('配音开关、压低音量、译文优先、预合成条数、默认音色持久化', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();

    await notifier.setDubbingEnabled(true);
    await notifier.setDuckVolume(0.5);
    await notifier.preferTranslatedText(false);
    await notifier.prefetchAhead(2);
    await notifier.setDefaultVoiceProfile('profile-1');

    final prefs = await SharedPreferences.getInstance();
    final decoded =
        jsonDecode(prefs.getString(TtsSettingsNotifier.preferenceKey)!)
            as Map<String, Object?>;
    expect(decoded['dubbingEnabled'], isTrue);
    expect(decoded['duckVolume'], 0.5);
    expect(decoded['preferTranslatedText'], isFalse);
    expect(decoded['prefetchAhead'], 2);
    expect(decoded['defaultVoiceProfileId'], 'profile-1');

    // 重新加载 notifier，确认从 prefs 恢复。
    final fresh = TtsSettingsNotifier(prefs: prefs);
    await pumpLoad();
    expect(fresh.state.dubbingEnabled, isTrue);
    expect(fresh.state.duckVolume, 0.5);
    expect(fresh.state.preferTranslatedText, isFalse);
    expect(fresh.state.prefetchAhead, 2);
    expect(fresh.state.defaultVoiceProfileId, 'profile-1');
  });

  test('本地克隆引擎开关与兜底后端持久化', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();
    await notifier.setUseLocalEngine(false);
    await notifier.setLocalBackend(LocalTtsBackend.zipVoice);

    final prefs = await SharedPreferences.getInstance();
    final decoded =
        jsonDecode(prefs.getString(TtsSettingsNotifier.preferenceKey)!)
            as Map<String, Object?>;
    expect(decoded['useLocalEngine'], isFalse);
    expect(decoded['localBackend'], 'zipVoice');

    final fresh = TtsSettingsNotifier(prefs: prefs);
    await pumpLoad();
    expect(fresh.state.useLocalEngine, isFalse);
    expect(fresh.state.localBackend, LocalTtsBackend.zipVoice);
  });

  test('VoiceBag 配置持久化往返；默认后端仍为 Pokka Mini', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();

    // 默认链路保持 Pokka Mini，不受 VoiceBag 配置影响。
    expect(
      container.read(ttsSettingsProvider).localBackend,
      LocalTtsBackend.pokkaMini,
    );

    const config = VoiceBagConfig(
      host: '127.0.0.1',
      port: 16580,
      modelId: 'qwen3-0.6b',
      backendId: 'qwen3',
      variant: 'Q4_K_M',
      backend: 'WEBGPU',
      language: 'ja',
    );
    await notifier.setVoicebagConfig(config);

    final prefs = await SharedPreferences.getInstance();
    final decoded =
        jsonDecode(prefs.getString(TtsSettingsNotifier.preferenceKey)!)
            as Map<String, Object?>;
    expect(decoded['localBackend'], 'pokkaMini');
    final stored = decoded['voicebagConfig'] as Map<String, Object?>;
    expect(stored['port'], 16580);
    expect(stored['backend'], 'WEBGPU');
    expect(stored['modelId'], 'qwen3-0.6b');

    final fresh = TtsSettingsNotifier(prefs: prefs);
    await pumpLoad();
    expect(fresh.state.localBackend, LocalTtsBackend.pokkaMini);
    expect(fresh.state.voicebagConfig.modelId, 'qwen3-0.6b');
    expect(fresh.state.voicebagConfig.backend, 'WEBGPU');
  });

  test('依赖服务 Provider 可被读取', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(ttsGatewayProvider), isNotNull);
    expect(container.read(ttsCacheServiceProvider), isNotNull);
    expect(container.read(voiceProfileStoreProvider), isNotNull);
    expect(container.read(dubbingSynthesizerProvider), isNotNull);
  });

  test('音色列表 Provider 初始为空并可异步刷新', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(voiceProfilesProvider.notifier);
    await notifier.reload();
    expect(container.read(voiceProfilesProvider), isEmpty);
  });

  TtsVoiceProfile profile(
    String id,
    String remoteVoiceId, {
    bool isDefault = false,
  }) =>
      TtsVoiceProfile(
        id: id,
        providerId: 'p1',
        remoteVoiceId: remoteVoiceId,
        name: id,
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        isDefault: isDefault,
      );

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
    expect(loaded.any((p) => p.id == 'p-b' && p.isDefault), isFalse);
    expect(
      notifier.state.firstWhere((p) => p.id == 'p-a').isDefault,
      isTrue,
    );
  });

  test('reload 已有可用默认音色时保持原有默认不变', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = VoiceProfileStore(prefs: prefs);
    final notifier = VoiceProfilesNotifier(store);

    await store.upsert(profile('p-default', 'voice-default', isDefault: true));
    await store.upsert(profile('p-a', 'voice-a'));

    await notifier.reload();
    final loaded = await store.loadAll();

    expect(loaded.firstWhere((p) => p.id == 'p-default').isDefault, isTrue);
    expect(loaded.any((p) => p.id == 'p-a' && p.isDefault), isFalse);
  });

  test('reload 空列表不写默认音色', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = VoiceProfileStore(prefs: prefs);
    final notifier = VoiceProfilesNotifier(store);

    await notifier.reload();

    expect(notifier.state, isEmpty);
    expect(await store.loadAll(), isEmpty);
  });

  test('reload 全部 remoteVoiceId 为空时不写默认音色', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = VoiceProfileStore(prefs: prefs);
    final notifier = VoiceProfilesNotifier(store);

    await store.upsert(profile('p-empty-a', '  '));
    await store.upsert(profile('p-empty-b', ''));

    await notifier.reload();
    final loaded = await store.loadAll();

    expect(loaded.length, 2);
    expect(loaded.every((p) => !p.isDefault), isTrue);
  });

  test('参考音高级音频处理默认关闭、可持久化并一键恢复默认', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();

    var settings = container.read(ttsSettingsProvider);
    expect(settings.referenceDenoiseLevel, 0);
    expect(settings.referenceTrimSilence, isFalse);
    expect(settings.referenceProcessingOrder, 'denoise_first');

    await notifier.setReferenceDenoiseLevel(3);
    await notifier.setReferenceTrimSilence(true);
    await notifier.setReferenceProcessingOrder('trim_first');

    final prefs = await SharedPreferences.getInstance();
    final decoded =
        jsonDecode(prefs.getString(TtsSettingsNotifier.preferenceKey)!)
            as Map<String, Object?>;
    expect(decoded['referenceDenoiseLevel'], 3);
    expect(decoded['referenceTrimSilence'], isTrue);
    expect(decoded['referenceProcessingOrder'], 'denoise_first');

    final fresh = TtsSettingsNotifier(prefs: prefs);
    await pumpLoad();
    expect(fresh.state.referenceDenoiseLevel, 3);
    expect(fresh.state.referenceTrimSilence, isTrue);
    expect(fresh.state.referenceProcessingOrder, 'denoise_first');

    await fresh.resetReferenceAudioSettings();
    expect(fresh.state.referenceDenoiseLevel, 0);
    expect(fresh.state.referenceTrimSilence, isFalse);
    expect(fresh.state.referenceProcessingOrder, 'denoise_first');
  });

  test('Pokka 语言模式默认 auto，可持久化、重载并恢复默认', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(ttsSettingsProvider.notifier);
    await pumpLoad();

    expect(container.read(ttsSettingsProvider).pokkaLanguageMode, 'auto');
    expect(
      TtsSettings.fromJson(<String, dynamic>{}).pokkaLanguageMode,
      'auto',
    );
    expect(
      TtsSettings.fromJson(<String, dynamic>{'pokkaLanguageMode': 'fr'})
          .pokkaLanguageMode,
      'auto',
    );

    await notifier.setPokkaLanguageMode('ja');
    final prefs = await SharedPreferences.getInstance();
    final decoded =
        jsonDecode(prefs.getString(TtsSettingsNotifier.preferenceKey)!)
            as Map<String, Object?>;
    expect(decoded['pokkaLanguageMode'], 'ja');

    final fresh = TtsSettingsNotifier(prefs: prefs);
    await pumpLoad();
    expect(fresh.state.pokkaLanguageMode, 'ja');

    await fresh.resetReferenceAudioSettings();
    expect(fresh.state.pokkaLanguageMode, 'auto');
  });

}
