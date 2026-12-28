// TTS / 配音设置状态（方案 §2.3 TtsSettings + TtsSettingsNotifier）。
// 整块 JSON 落 prefs 键 `tts_settings_v1`；依赖服务通过下方 Provider 暴露给运行时/UI 子任务。
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/local_tts_backend.dart';
import '../models/tts_provider.dart';
import '../services/dubbing/dubbing_synthesizer.dart';
import '../services/dubbing/tts_gateway.dart';
import '../services/dubbing/voicebag_config.dart';
import '../services/tts_cache_service.dart';
import '../services/voice_profile_store.dart';

/// 配音设置数据模型。
class TtsSettings {
  final bool dubbingEnabled;
  final String activeProviderId;
  final List<TtsProviderConfig> providers;
  final String? defaultVoiceProfileId;
  final double duckVolume;
  final bool preferTranslatedText;
  final int prefetchAhead;
  final bool cacheEnabled;

  /// 是否使用端内本地克隆配音（默认开启；关闭后走旧 Fish 云端路径）。
  final bool useLocalEngine;

  /// 端内本地后端：默认 Pokka Mini，标准 ZipVoice 仅作兜底切换位。
  final LocalTtsBackend localBackend;

  /// VoiceBag（本机 HTTP）引擎配置；选择 Pokka / ZipVoice 时不参与合成。
  final VoiceBagConfig voicebagConfig;

  /// 参考音降噪档位：0 关，1 轻度，2 标准，3 强力。仅作用于参考人声编码前。
  final int referenceDenoiseLevel;

  /// 是否裁剪参考音首尾保守静音段；中间停顿保留。
  final bool referenceTrimSilence;

  /// 参考音处理顺序：`denoise_first` 先降噪后裁剪，`trim_first` 反之。
  final String referenceProcessingOrder;

  /// Pokka 配音语言覆盖：`auto` 按文本检测，`zh`/`ja` 强制指定。
  final String pokkaLanguageMode;

  const TtsSettings({
    this.dubbingEnabled = false,
    this.activeProviderId = 'fish-default',
    this.providers = const <TtsProviderConfig>[],
    this.defaultVoiceProfileId,
    this.duckVolume = 0.25,
    this.preferTranslatedText = true,
    this.prefetchAhead = 1,
    this.cacheEnabled = true,
    this.useLocalEngine = true,
    this.localBackend = LocalTtsBackend.pokkaMini,
    this.voicebagConfig = const VoiceBagConfig(),
    this.referenceDenoiseLevel = 0,
    this.referenceTrimSilence = false,
    this.referenceProcessingOrder = 'denoise_first',
    this.pokkaLanguageMode = 'auto',
  });

  /// 默认直连 Fish Audio 的 provider。
  /// baseUrl 可改为自建代理地址；apiKey 存本机设置，由用户填写；
  /// proxyToken 仅在自建代理时填写，可留空。
  static const TtsProviderConfig defaultFishProvider = TtsProviderConfig(
    id: 'fish-default',
    name: 'Fish Audio',
    protocol: TtsProtocolType.fishAudio,
    baseUrl: 'https://api.fish.audio',
    model: 's3-pro-free',
    apiKey: '',
    proxyToken: '',
    enabled: true,
  );

  TtsProviderConfig? get activeProvider {
    for (final provider in providers) {
      if (provider.id == activeProviderId) return provider;
    }
    return null;
  }

  /// UI“原声压低程度”0–100% 换算为原声音量因子：100% → 0.0（完全静音）。
  static double duckLevelToFactor(double level) =>
      1 - level.clamp(0.0, 100.0) / 100.0;

  /// 音量因子换算回 UI 压低程度百分比，兼容旧版本只保存因子的数据。
  static double factorToDuckLevel(double factor) =>
      (1 - factor.clamp(0.0, 1.0)) * 100.0;

  TtsSettings copyWith({
    bool? dubbingEnabled,
    String? activeProviderId,
    List<TtsProviderConfig>? providers,
    String? defaultVoiceProfileId,
    bool clearDefaultVoiceProfileId = false,
    double? duckVolume,
    bool? preferTranslatedText,
    int? prefetchAhead,
    bool? cacheEnabled,
    bool? useLocalEngine,
    LocalTtsBackend? localBackend,
    VoiceBagConfig? voicebagConfig,
    int? referenceDenoiseLevel,
    bool? referenceTrimSilence,
    String? referenceProcessingOrder,
    String? pokkaLanguageMode,
  }) {
    return TtsSettings(
      dubbingEnabled: dubbingEnabled ?? this.dubbingEnabled,
      activeProviderId: activeProviderId ?? this.activeProviderId,
      providers: providers ?? this.providers,
      defaultVoiceProfileId: clearDefaultVoiceProfileId
          ? null
          : (defaultVoiceProfileId ?? this.defaultVoiceProfileId),
      duckVolume: duckVolume ?? this.duckVolume,
      preferTranslatedText: preferTranslatedText ?? this.preferTranslatedText,
      prefetchAhead: prefetchAhead ?? this.prefetchAhead,
      cacheEnabled: cacheEnabled ?? this.cacheEnabled,
      useLocalEngine: useLocalEngine ?? this.useLocalEngine,
      localBackend: localBackend ?? this.localBackend,
      voicebagConfig: voicebagConfig ?? this.voicebagConfig,
      referenceDenoiseLevel: referenceDenoiseLevel ?? this.referenceDenoiseLevel,
      referenceTrimSilence: referenceTrimSilence ?? this.referenceTrimSilence,
      referenceProcessingOrder:
          referenceProcessingOrder ?? this.referenceProcessingOrder,
      pokkaLanguageMode: pokkaLanguageMode ?? this.pokkaLanguageMode,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'dubbingEnabled': dubbingEnabled,
      'activeProviderId': activeProviderId,
      'providers': providers.map((e) => e.toJson()).toList(),
      'defaultVoiceProfileId': defaultVoiceProfileId,
      'duckVolume': duckVolume,
      'preferTranslatedText': preferTranslatedText,
      'prefetchAhead': prefetchAhead,
      'cacheEnabled': cacheEnabled,
      'useLocalEngine': useLocalEngine,
      'localBackend': localBackend.storageKey,
      'voicebagConfig': voicebagConfig.toJson(),
      'referenceDenoiseLevel': referenceDenoiseLevel,
      'referenceTrimSilence': referenceTrimSilence,
      'referenceProcessingOrder': referenceProcessingOrder,
      'pokkaLanguageMode': pokkaLanguageMode,
    };
  }

  factory TtsSettings.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const TtsSettings();
    final rawProviders = json['providers'];
    final providers = <TtsProviderConfig>[];
    if (rawProviders is List) {
      for (final item in rawProviders) {
        if (item is Map<String, Object?>) {
          providers.add(TtsProviderConfig.fromJson(item));
        }
      }
    }
    return TtsSettings(
      dubbingEnabled: json['dubbingEnabled'] == true,
      activeProviderId: json['activeProviderId']?.toString() ?? 'fish-default',
      providers: providers,
      defaultVoiceProfileId: json['defaultVoiceProfileId']?.toString(),
      duckVolume: (json['duckVolume'] as num?)?.toDouble() ?? 0.25,
      preferTranslatedText: json['preferTranslatedText'] != false,
      prefetchAhead: (json['prefetchAhead'] as num?)?.toInt() ?? 1,
      cacheEnabled: json['cacheEnabled'] != false,
      useLocalEngine: json['useLocalEngine'] != false,
      localBackend: LocalTtsBackendInfo.fromStorage(
        json['localBackend']?.toString(),
      ),
      voicebagConfig: VoiceBagConfig.fromJson(
        json['voicebagConfig'] is Map<String, Object?>
            ? json['voicebagConfig'] as Map<String, Object?>
            : null,
      ),
      referenceDenoiseLevel:
          (json['referenceDenoiseLevel'] as num?)?.toInt() ?? 0,
      referenceTrimSilence: json['referenceTrimSilence'] == true,
      referenceProcessingOrder: 'denoise_first',
      pokkaLanguageMode: _normalizePokkaLanguageMode(
        json['pokkaLanguageMode']?.toString(),
      ),
    );
  }
}

String _normalizePokkaLanguageMode(String? mode) =>
    mode == 'zh' || mode == 'ja' ? mode! : 'auto';

class TtsSettingsNotifier extends StateNotifier<TtsSettings> {
  static const String preferenceKey = 'tts_settings_v1';

  TtsSettingsNotifier({SharedPreferences? prefs})
      : _prefs = prefs,
        super(const TtsSettings()) {
    _loadSettings();
  }

  final SharedPreferences? _prefs;

  Future<SharedPreferences> _getPrefs() async =>
      _prefs ?? await SharedPreferences.getInstance();

  Future<void> _loadSettings() async {
    try {
      final prefs = await _getPrefs();
      final raw = prefs.getString(preferenceKey);
      if (raw == null || raw.isEmpty) {
        state = _withDefaultProvider(state);
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) {
        var settings = TtsSettings.fromJson(decoded);
        settings = _withDefaultProvider(settings);
        state = settings;
      }
    } catch (_) {
      // 容错：损坏配置回退默认。
      state = _withDefaultProvider(state);
    }
  }

  TtsSettings _withDefaultProvider(TtsSettings settings) {
    final exists = settings.providers
        .any((p) => p.id == TtsSettings.defaultFishProvider.id);
    if (exists) return settings;
    final providers = [...settings.providers, TtsSettings.defaultFishProvider];
    return settings.copyWith(providers: providers);
  }

  Future<void> _persist(TtsSettings settings) async {
    state = settings;
    try {
      final prefs = await _getPrefs();
      await prefs.setString(preferenceKey, jsonEncode(settings.toJson()));
    } catch (_) {
      // 写入失败不回滚内存状态，沿用现有 LLM 设置容错风格。
    }
  }

  Future<void> updateSettings(TtsSettings settings) => _persist(settings);

  Future<void> upsertProvider(TtsProviderConfig provider) async {
    final providers = [...state.providers];
    final index = providers.indexWhere((p) => p.id == provider.id);
    if (index >= 0) {
      providers[index] = provider;
    } else {
      providers.add(provider);
    }
    var activeId = state.activeProviderId;
    if (activeId.isEmpty || !providers.any((p) => p.id == activeId)) {
      activeId = provider.id;
    }
    await _persist(state.copyWith(providers: providers, activeProviderId: activeId));
  }

  Future<void> removeProvider(String id) async {
    final providers = state.providers.where((p) => p.id != id).toList();
    var activeId = state.activeProviderId;
    if (activeId == id) {
      activeId = providers.isNotEmpty ? providers.first.id : '';
    }
    await _persist(state.copyWith(providers: providers, activeProviderId: activeId));
  }

  Future<void> setActiveProvider(String providerId) =>
      _persist(state.copyWith(activeProviderId: providerId));

  Future<void> setDubbingEnabled(bool enabled) =>
      _persist(state.copyWith(dubbingEnabled: enabled));

  Future<void> setDuckVolume(double volume) =>
      _persist(state.copyWith(duckVolume: volume.clamp(0.0, 1.0)));

  Future<void> preferTranslatedText(bool value) =>
      _persist(state.copyWith(preferTranslatedText: value));

  Future<void> prefetchAhead(int value) =>
      _persist(state.copyWith(prefetchAhead: value < 0 ? 0 : value));

  Future<void> setDefaultVoiceProfile(String? profileId) =>
      _persist(state.copyWith(
        defaultVoiceProfileId: profileId,
        clearDefaultVoiceProfileId: profileId == null,
      ));

  Future<void> setCacheEnabled(bool enabled) =>
      _persist(state.copyWith(cacheEnabled: enabled));

  Future<void> setUseLocalEngine(bool enabled) =>
      _persist(state.copyWith(useLocalEngine: enabled));

  Future<void> setLocalBackend(LocalTtsBackend backend) =>
      _persist(state.copyWith(localBackend: backend));

  Future<void> setVoicebagConfig(VoiceBagConfig config) =>
      _persist(state.copyWith(voicebagConfig: config));

  Future<void> setReferenceDenoiseLevel(int level) => _persist(
        state.copyWith(referenceDenoiseLevel: level.clamp(0, 3)),
      );

  Future<void> setReferenceTrimSilence(bool enabled) =>
      _persist(state.copyWith(referenceTrimSilence: enabled));

  Future<void> setReferenceProcessingOrder(String order) => _persist(
        state.copyWith(referenceProcessingOrder: 'denoise_first'),
      );

  Future<void> setPokkaLanguageMode(String mode) => _persist(
        state.copyWith(
          pokkaLanguageMode: _normalizePokkaLanguageMode(mode),
        ),
      );

  /// 一键恢复参考音高级音频处理与 Pokka 语言覆盖的安全默认值并立即生效。
  Future<void> resetReferenceAudioSettings() => _persist(
        state.copyWith(
          referenceDenoiseLevel: 0,
          referenceTrimSilence: false,
          referenceProcessingOrder: 'denoise_first',
          pokkaLanguageMode: 'auto',
        ),
      );
}

final ttsSettingsProvider =
    StateNotifierProvider<TtsSettingsNotifier, TtsSettings>((ref) {
  return TtsSettingsNotifier();
});

// ---- 依赖服务 Provider（运行时/UI 子任务按这些名字引用）----

final ttsGatewayProvider = Provider<TtsGateway>((ref) => TtsGateway());

final ttsCacheServiceProvider = Provider<TtsCacheService>(
  (ref) => TtsCacheService(),
);

final voiceProfileStoreProvider = Provider<VoiceProfileStore>(
  (ref) => VoiceProfileStore(),
);

/// 音色列表状态通知器：包装 [VoiceProfileStore]，克隆 / 设默认 / 删除后
/// 刷新 Riverpod 状态，让配音控制器立即解析最新默认音色。
class VoiceProfilesNotifier extends StateNotifier<List<TtsVoiceProfile>> {
  VoiceProfilesNotifier(this._store) : super(const <TtsVoiceProfile>[]);

  final VoiceProfileStore _store;

  Future<void> reload() async {
    var profiles = await _store.loadAll();
    final usable = profiles
        .where((p) => p.remoteVoiceId.trim().isNotEmpty)
        .toList();
    final hasUsableDefault = profiles
        .any((p) => p.isDefault && p.remoteVoiceId.trim().isNotEmpty);
    // 兼容旧数据：历史克隆 profile 可能全部未标默认；升级后把首个可用音色
    // 持久化为默认。空列表或没有可用 remoteVoiceId 时不写存储。
    if (profiles.isNotEmpty && usable.isNotEmpty && !hasUsableDefault) {
      await _store.upsert(usable.first.copyWith(isDefault: true));
      profiles = await _store.loadAll();
    }
    state = profiles;
  }

  Future<void> upsert(TtsVoiceProfile profile) async {
    await _store.upsert(profile);
    await reload();
  }

  Future<void> delete(String id) async {
    await _store.delete(id);
    await reload();
  }
}

final voiceProfilesProvider =
    StateNotifierProvider<VoiceProfilesNotifier, List<TtsVoiceProfile>>(
  (ref) {
    final notifier = VoiceProfilesNotifier(ref.watch(voiceProfileStoreProvider));
    notifier.reload();
    return notifier;
  },
);

final dubbingSynthesizerProvider = Provider<DubbingSynthesizer>(
  (ref) => DubbingSynthesizer(
    gateway: ref.read(ttsGatewayProvider),
    cache: ref.read(ttsCacheServiceProvider),
  ),
);
