import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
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
}
