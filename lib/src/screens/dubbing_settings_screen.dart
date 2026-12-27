import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/tts_provider.dart';
import '../providers/audio_provider.dart';
import '../providers/lyric_provider.dart';
import '../providers/tts_settings_provider.dart';
import '../services/cache_service.dart';
import '../services/dubbing/reference_voice_extractor.dart';
import '../services/dubbing/tts_gateway.dart';
import '../utils/local_file_url.dart';
import '../widgets/settings_section.dart';

/// 中文配音（TTS）设置子页。
///
/// 文案直接使用中文（MVP 不新增 l10n key，方案 §3 / §6）。
/// 配置持久化、provider 列表、音色 profile 与合成缓存均由协议 / 数据层
/// （B 包）对应 provider 与服务提供，本页只做接线与交互。
class DubbingSettingsScreen extends ConsumerStatefulWidget {
  const DubbingSettingsScreen({super.key});

  @override
  ConsumerState<DubbingSettingsScreen> createState() =>
      _DubbingSettingsScreenState();
}

class _DubbingSettingsScreenState extends ConsumerState<DubbingSettingsScreen> {
  final ReferenceVoiceExtractor _extractor = ReferenceVoiceExtractor();

  // Provider 编辑表单控制器。
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _baseUrlController = TextEditingController();
  final TextEditingController _modelController = TextEditingController();
  final TextEditingController _apiKeyController = TextEditingController();
  final TextEditingController _proxyTokenController = TextEditingController();
  final TextEditingController _voiceIdController = TextEditingController();
  TtsProtocolType _protocol = TtsProtocolType.fishAudio;

  final TextEditingController _testTextController = TextEditingController();

  @override
  void dispose() {
    _nameController.dispose();
    _baseUrlController.dispose();
    _modelController.dispose();
    _apiKeyController.dispose();
    _proxyTokenController.dispose();
    _voiceIdController.dispose();
    _testTextController.dispose();
    super.dispose();
  }

  TtsProviderConfig? _activeConfig(TtsSettings settings) {
    for (final provider in settings.providers) {
      if (provider.id == settings.activeProviderId) return provider;
    }
    return settings.providers.isEmpty ? null : settings.providers.first;
  }

  String _protocolLabel(TtsProtocolType protocol) {
    switch (protocol) {
      case TtsProtocolType.fishAudio:
        return 'Fish Audio';
      case TtsProtocolType.openAiCompatible:
        return 'OpenAI 兼容';
      case TtsProtocolType.elevenLabs:
        return 'ElevenLabs';
      case TtsProtocolType.miniMax:
        return 'MiniMax';
      case TtsProtocolType.customHttp:
        return '自定义 HTTP';
    }
  }

  String _capabilitiesText(TtsProviderConfig config, TtsGateway gateway) {
    final cap = gateway.capabilitiesFor(config);
    final buffer = StringBuffer('能力：');
    buffer.write(cap.supportsVoiceClone ? '支持克隆' : '不支持克隆');
    buffer.write('、');
    buffer.write(cap.supportsPresetVoices ? '预设音色' : '仅克隆音色');
    if (cap.supportedFormats.isNotEmpty) {
      buffer.write('、格式：${cap.supportedFormats.join('/')}');
    }
    if (cap.maxCharsPerRequest > 0) {
      buffer.write('、单次上限 ${cap.maxCharsPerRequest} 字');
    }
    return buffer.toString();
  }

  Future<void> _openProviderEditor({TtsProviderConfig? existing}) async {
    if (existing != null) {
      _nameController.text = existing.name;
      _baseUrlController.text = existing.baseUrl;
      _modelController.text = existing.model;
      _apiKeyController.text = existing.apiKey;
      _proxyTokenController.text = existing.proxyToken;
      _voiceIdController.text = existing.defaultVoiceId;
      _protocol = existing.protocol;
    } else {
      _nameController.clear();
      _baseUrlController.text = 'https://api.fish.audio';
      _modelController.text = 's3-pro-free';
      _apiKeyController.clear();
      _proxyTokenController.clear();
      _voiceIdController.clear();
      _protocol = TtsProtocolType.fishAudio;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(existing == null ? '添加配音服务' : '编辑配音服务'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: _nameController,
                  decoration: const InputDecoration(labelText: '名称'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<TtsProtocolType>(
                  initialValue: _protocol,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '协议'),
                  items: [
                    for (final protocol in TtsProtocolType.values)
                      DropdownMenuItem(
                        value: protocol,
                        child: Text(_protocolLabel(protocol)),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) _protocol = value;
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _baseUrlController,
                  decoration: const InputDecoration(
                    labelText: 'Base URL',
                    hintText: 'https://api.fish.audio',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _modelController,
                  decoration: const InputDecoration(
                    labelText: '模型',
                    hintText: 's3-pro-free（免费档）/ s3-pro（付费）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _apiKeyController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'API Key（直连 Fish Audio 必填；仅自建代理时可留空）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _proxyTokenController,
                  decoration: const InputDecoration(
                    labelText: '代理令牌（X-Kikoflu-Token，可选，仅自建代理时填写）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _voiceIdController,
                  decoration: const InputDecoration(
                    labelText: '默认音色 ID（预设音色或克隆返回的 ID）',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    final notifier = ref.read(ttsSettingsProvider.notifier);
    final config = TtsProviderConfig(
      id: existing?.id ??
          'fish-${DateTime.now().millisecondsSinceEpoch}',
      name: _nameController.text.trim().isEmpty
          ? _protocolLabel(_protocol)
          : _nameController.text.trim(),
      protocol: _protocol,
      baseUrl: _baseUrlController.text.trim(),
      model: _modelController.text.trim(),
      apiKey: _apiKeyController.text.trim(),
      proxyToken: _proxyTokenController.text.trim(),
      defaultVoiceId: _voiceIdController.text.trim(),
      enabled: true,
    );
    await notifier.upsertProvider(config);
  }

  Future<void> _cloneFromCurrentTrack() async {
    final track = ref.read(currentTrackProvider).valueOrNull;
    String? localPath;
    if (track != null) {
      if (track.url.startsWith('file://')) {
        localPath = LocalFileUrl.pathFromUrl(track.url);
      }
      final hash = track.hash;
      if (localPath == null && hash != null) {
        final cached = await CacheService.getCachedAudioFile(hash);
        localPath = cached;
      }
    }

    if (localPath == null || localPath.isEmpty) {
      _showSnackBar('请先下载当前曲目，或等待在线缓存完成后再生成参考音色');
      return;
    }

    final lyrics = ref.read(lyricControllerProvider).displayLyrics;
    final segments = findReferenceSegments(lyrics);
    if (segments.isEmpty) {
      _showSnackBar('字幕中没有可用的人声片段，可改用本地音频文件作为参考音');
      return;
    }
    final segment = segments.first;

    ReferenceSampleResult sample;
    try {
      sample = await _extractor.extract(
        trackHash: track?.hash ?? 'track',
        lines: lyrics,
        localAudioPath: localPath,
        startMs: segment.startMs,
        endMs: segment.endMs,
      );
    } on ReferenceExtractionUnsupportedException catch (error) {
      _showSnackBar(error.message);
      return;
    }

    final settings = ref.read(ttsSettingsProvider);
    final config = _activeConfig(settings);
    if (config == null) {
      _showSnackBar('请先添加并选择一个配音服务');
      return;
    }

    try {
      final gateway = ref.read(ttsGatewayProvider);
      final clone = await gateway.cloneVoice(
        config: config,
        samplePath: sample.file.path,
        title: '当前作品参考音色',
      );
      final profilesNotifier = ref.read(voiceProfilesProvider.notifier);
      final settingsNotifier = ref.read(ttsSettingsProvider.notifier);
      await profilesNotifier.reload();
      final existing = ref.read(voiceProfilesProvider);
      final hasDefault = existing.any((p) => p.isDefault);
      final profile = TtsVoiceProfile(
        id: 'profile-${DateTime.now().millisecondsSinceEpoch}',
        providerId: config.id,
        remoteVoiceId: clone.remoteVoiceId,
        name: '当前作品参考音色',
        samplePath: sample.file.path,
        sampleHash: sample.sampleHash,
        durationMs: sample.durationMs,
        createdAt: DateTime.now(),
        isDefault: !hasDefault,
      );
      await profilesNotifier.upsert(profile);
      if (profile.isDefault) {
        await settingsNotifier.setDefaultVoiceProfile(profile.id);
      }
      if (!mounted) return;
      _showSnackBar(hasDefault ? '音色克隆完成，已保存到音色列表' : '音色克隆完成，已设为默认音色');
      setState(() {});
    } catch (error) {
      if (!mounted) return;
      _showSnackBar('音色克隆失败：$error');
    }
  }

  Future<void> _cloneFromLocalFile() async {
    FilePickerSample? sample;
    try {
      sample = await _extractor.pickLocalAudioFile();
    } on ReferenceExtractionUnsupportedException catch (error) {
      _showSnackBar(error.message);
      return;
    }
    if (sample == null) return;

    final settings = ref.read(ttsSettingsProvider);
    final config = _activeConfig(settings);
    if (config == null) {
      _showSnackBar('请先添加并选择一个配音服务');
      return;
    }

    try {
      final gateway = ref.read(ttsGatewayProvider);
      final clone = await gateway.cloneVoice(
        config: config,
        samplePath: sample.file.path,
        title: '本地音频参考音色',
      );
      final profilesNotifier = ref.read(voiceProfilesProvider.notifier);
      final settingsNotifier = ref.read(ttsSettingsProvider.notifier);
      await profilesNotifier.reload();
      final existing = ref.read(voiceProfilesProvider);
      final hasDefault = existing.any((p) => p.isDefault);
      final profile = TtsVoiceProfile(
        id: 'profile-${DateTime.now().millisecondsSinceEpoch}',
        providerId: config.id,
        remoteVoiceId: clone.remoteVoiceId,
        name: '本地音频参考音色',
        samplePath: sample.file.path,
        sampleHash: '',
        durationMs: sample.sizeBytes,
        createdAt: DateTime.now(),
        isDefault: !hasDefault,
      );
      await profilesNotifier.upsert(profile);
      if (profile.isDefault) {
        await settingsNotifier.setDefaultVoiceProfile(profile.id);
      }
      if (!mounted) return;
      _showSnackBar(hasDefault ? '音色克隆完成，已保存到音色列表' : '音色克隆完成，已设为默认音色');
      setState(() {});
    } catch (error) {
      if (!mounted) return;
      _showSnackBar('音色克隆失败：$error');
    }
  }

  Future<void> _runTestSynthesis() async {
    final text = _testTextController.text.trim();
    if (text.isEmpty) {
      _showSnackBar('请输入一句要测试合成的中文文本');
      return;
    }
    final settings = ref.read(ttsSettingsProvider);
    final config = _activeConfig(settings);
    final store = ref.read(voiceProfileStoreProvider);
    final profiles = await store.loadAll();
    TtsVoiceProfile? profile;
    for (final p in profiles) {
      if (p.isDefault) {
        profile = p;
        break;
      }
    }
    if (config == null || profile == null) {
      _showSnackBar('请先添加配音服务并保存一个默认音色');
      return;
    }
    // 直连 Fish Audio 必须有 API Key；仅自建代理时可留空代理令牌。
    if (config.protocol == TtsProtocolType.fishAudio &&
        config.apiKey.trim().isEmpty &&
        config.proxyToken.trim().isEmpty) {
      _showSnackBar('请先填写 Fish Audio API Key（或在设置中改用自己的代理地址）');
      return;
    }
    try {
      final synthesizer = ref.read(dubbingSynthesizerProvider);
      final file = await synthesizer.synthesizeToFile(
        config: config,
        remoteVoiceId: profile.remoteVoiceId,
        text: text,
      );
      if (!mounted) return;
      _showSnackBar('测试合成完成：${file.path}');
    } catch (error) {
      if (!mounted) return;
      _showSnackBar('测试合成失败：$error');
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(ttsSettingsProvider);
    final gateway = ref.watch(ttsGatewayProvider);

    return SettingsSubpageScaffold(
      title: '中文配音（TTS）',
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const SettingsSectionCard(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.info_outline, color: Colors.orange),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      '默认直连 Fish Audio（api.fish.audio），API Key 只保存在本机设置；'
                      '免费档 s3-pro-free 可能将参考音与文本用于模型改进，测试音色请勿使用私密素材。',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          SettingsSectionList(
            children: [
              SettingsSwitchTile(
                icon: Icons.record_voice_over,
                title: '启用中文配音',
                subtitle: '播放时按字幕时间轴逐句朗读，原声自动压低',
                value: settings.dubbingEnabled,
                onChanged: (enabled) =>
                    ref.read(ttsSettingsProvider.notifier).setDubbingEnabled(enabled),
              ),
            ],
          ),
          const SizedBox(height: 16),
          SettingsSectionCard(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        '配音服务',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () => _openProviderEditor(),
                        icon: const Icon(Icons.add),
                        label: const Text('添加'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  for (final provider in settings.providers) ...[
                    SettingsListTile(
                      icon: Icons.mic_external_on,
                      title: provider.name,
                      subtitle:
                          '${_protocolLabel(provider.protocol)} · ${provider.model}\n'
                          '${_capabilitiesText(provider, gateway)}',
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: '编辑',
                            icon: const Icon(Icons.edit_outlined),
                            onPressed: () => _openProviderEditor(existing: provider),
                          ),
                          IconButton(
                            tooltip: '删除',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => ref
                                .read(ttsSettingsProvider.notifier)
                                .removeProvider(provider.id),
                          ),
                        ],
                      ),
                      onTap: () => ref
                          .read(ttsSettingsProvider.notifier)
                          .setActiveProvider(provider.id),
                    ),
                    const SettingsDivider(),
                  ],
                  if (settings.providers.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text('尚未配置配音服务，点击右上角「添加」新建。'),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          SettingsSectionCard(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '原声压低程度：${TtsSettings.factorToDuckLevel(settings.duckVolume).round()}%',
                    style: const TextStyle(fontSize: 16),
                  ),
                  Slider(
                    value: TtsSettings.factorToDuckLevel(settings.duckVolume),
                    min: 0,
                    max: 100,
                    divisions: 100,
                    label:
                        '${TtsSettings.factorToDuckLevel(settings.duckVolume).round()}%',
                    onChanged: (level) => ref
                        .read(ttsSettingsProvider.notifier)
                        .setDuckVolume(TtsSettings.duckLevelToFactor(level)),
                  ),
                  const Text(
                    '0% 不压低；100% 配音句内原声完全静音，句间隙自动恢复正常音量。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Builder(
            builder: (context) {
              final profiles = ref.watch(voiceProfilesProvider);
              return SettingsSectionCard(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '音色列表',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final profile in profiles) ...[
                        SettingsListTile(
                          icon: Icons.person,
                          title: profile.name,
                          subtitle: profile.isDefault ? '默认音色' : null,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (!profile.isDefault)
                                IconButton(
                                  tooltip: '设为默认',
                                  icon: const Icon(Icons.star_outline),
                                  onPressed: () async {
                                    final profilesNotifier =
                                        ref.read(voiceProfilesProvider.notifier);
                                    final settingsNotifier =
                                        ref.read(ttsSettingsProvider.notifier);
                                    await profilesNotifier.upsert(
                                      profile.copyWith(isDefault: true),
                                    );
                                    await settingsNotifier
                                        .setDefaultVoiceProfile(profile.id);
                                    if (mounted) setState(() {});
                                  },
                                ),
                              IconButton(
                                tooltip: '删除',
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () async {
                                  final profilesNotifier =
                                      ref.read(voiceProfilesProvider.notifier);
                                  final settingsNotifier =
                                      ref.read(ttsSettingsProvider.notifier);
                                  await profilesNotifier.delete(profile.id);
                                  if (settings.defaultVoiceProfileId ==
                                      profile.id) {
                                    await settingsNotifier
                                        .setDefaultVoiceProfile(null);
                                  }
                                  if (mounted) setState(() {});
                                },
                              ),
                            ],
                          ),
                        ),
                        const SettingsDivider(),
                      ],
                      if (profiles.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 12),
                          child: Text('还没有音色，可从当前曲目或本地音频克隆。'),
                        ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextButton.icon(
                              onPressed: _cloneFromCurrentTrack,
                              icon: const Icon(Icons.audio_file_outlined),
                              label: const Text('用当前音轨生成音色'),
                            ),
                          ),
                          Expanded(
                            child: TextButton.icon(
                              onPressed: _cloneFromLocalFile,
                              icon: const Icon(Icons.folder_open),
                              label: const Text('选择本地音频'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 16),
          SettingsSectionCard(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '测试合成',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _testTextController,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      hintText: '输入一句中文，例如：今天天气不错。',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextButton.icon(
                    onPressed: _runTestSynthesis,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('合成并查看缓存路径'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
