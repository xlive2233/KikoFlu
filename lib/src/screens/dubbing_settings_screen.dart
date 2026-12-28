import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/local_tts_backend.dart';
import '../models/tts_provider.dart';
import '../providers/audio_provider.dart';
import '../providers/dubbing_provider.dart';
import '../providers/lyric_provider.dart';
import '../providers/tts_settings_provider.dart';
import '../services/cache_service.dart';
import '../services/dubbing/reference_voice_extractor.dart';
import '../services/dubbing/voicebag_config.dart';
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

  bool? _modelInstalled;
  bool _modelBusy = false;
  double? _modelProgress;
  String? _modelMessage;
  bool _fishAdvancedExpanded = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(_refreshModelStatus);
  }

  Future<void> _refreshModelStatus() async {
    try {
      final installed = await ref.read(pokkaModelManagerProvider).isInstalled();
      if (!mounted) return;
      setState(() => _modelInstalled = installed);
    } catch (_) {
      if (!mounted) return;
      setState(() => _modelInstalled = false);
    }
  }

  Future<void> _downloadModel() async {
    if (_modelBusy) return;
    setState(() {
      _modelBusy = true;
      _modelProgress = null;
      _modelMessage = '正在准备下载语音模型…';
    });
    try {
      await ref
          .read(pokkaModelManagerProvider)
          .ensureInstalled(
            onProgress: (progress, message) {
              if (!mounted) return;
              setState(() {
                _modelProgress = progress;
                _modelMessage = message;
              });
            },
          );
      if (!mounted) return;
      setState(() {
        _modelBusy = false;
        _modelInstalled = true;
        _modelProgress = 1.0;
        _modelMessage = '本地语音模型已就绪';
      });
      _showSnackBar('本地语音模型已就绪');
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _modelBusy = false;
        _modelInstalled = false;
        _modelMessage = error.toString();
      });
      _showSnackBar('模型下载失败：$error');
    }
  }

  Future<void> _deleteModel() async {
    if (_modelBusy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除本地语音模型？'),
        content: const Text('删除后下次开启配音会重新下载约 145MB 模型；已克隆的本地音色缓存保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _modelBusy = true;
      _modelMessage = '正在删除本地语音模型…';
    });
    try {
      await ref.read(pokkaModelManagerProvider).deleteInstalled();
      if (!mounted) return;
      setState(() {
        _modelBusy = false;
        _modelInstalled = false;
        _modelProgress = null;
        _modelMessage = null;
      });
      _showSnackBar('已删除本地语音模型');
    } catch (error) {
      if (!mounted) return;
      setState(() => _modelBusy = false);
      _showSnackBar('删除模型失败：$error');
    }
  }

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
      id: existing?.id ?? 'fish-${DateTime.now().millisecondsSinceEpoch}',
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

    return SettingsSubpageScaffold(
      title: '中文配音（TTS）',
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SettingsSectionList(
            children: [
              SettingsSwitchTile(
                icon: Icons.record_voice_over,
                title: '启用中文配音',
                subtitle: '按字幕逐句播放中文配音，原声会自动压低',
                value: settings.dubbingEnabled,
                onChanged: (enabled) => ref
                    .read(ttsSettingsProvider.notifier)
                    .setDubbingEnabled(enabled),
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
                  const Row(
                    children: [
                      Icon(Icons.bolt, color: Colors.deepOrange),
                      SizedBox(width: 8),
                      Text(
                        '本地配音',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '首次自动下载约 145MB 模型；同一音频只克隆一次并复用；切歌会自动继续。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    '配音方式',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  for (final backend in LocalTtsBackend.values) ...[
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        settings.localBackend == backend
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        color: settings.localBackend == backend
                            ? Theme.of(context).colorScheme.primary
                            : null,
                      ),
                      title: Text(backend.displayName),
                      subtitle: Text(backend.description),
                      onTap: () => ref
                          .read(ttsSettingsProvider.notifier)
                          .setLocalBackend(backend),
                    ),
                  ],
                  if (settings.localBackend == LocalTtsBackend.voicebag) ...[
                    const SizedBox(height: 8),
                    _VoiceBagConfigFields(
                      config: settings.voicebagConfig,
                      onChanged: (next) => ref
                          .read(ttsSettingsProvider.notifier)
                          .setVoicebagConfig(next),
                    ),
                  ],
                  if (settings.localBackend == LocalTtsBackend.pokkaMini) ...[
                    const SettingsDivider(),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(
                          _modelInstalled == true
                              ? Icons.check_circle_outline
                              : Icons.cloud_download_outlined,
                          size: 20,
                          color: _modelInstalled == true
                              ? Colors.green
                              : Colors.orange,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _modelInstalled == null
                                ? '正在检查模型状态…'
                                : (_modelInstalled == true
                                      ? '模型已就绪（约 145MB）'
                                      : '模型未下载，首次开启配音时自动下载'),
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                    if (_modelBusy || _modelMessage != null) ...[
                      const SizedBox(height: 8),
                      if (_modelBusy)
                        LinearProgressIndicator(
                          value: _modelProgress,
                          color: Colors.orange,
                        ),
                      const SizedBox(height: 4),
                      Text(
                        _modelMessage ?? '',
                        style: const TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                      if (_modelProgress != null)
                        Text(
                          '${(_modelProgress! * 100).round()}%',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.orange,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                    ],
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextButton.icon(
                            onPressed: _modelBusy ? null : _downloadModel,
                            icon: const Icon(Icons.download),
                            label: Text(
                              _modelInstalled == true ? '校验/重新下载模型' : '立即下载模型',
                            ),
                          ),
                        ),
                        if (_modelInstalled == true)
                          Expanded(
                            child: TextButton.icon(
                              onPressed: _modelBusy ? null : _deleteModel,
                              icon: const Icon(Icons.delete_outline),
                              label: const Text('删除模型'),
                            ),
                          ),
                      ],
                    ),
                  ],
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
                    '0% 不压低；100% 配音播放期间原声静音；关闭配音或出错时恢复原声。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            ),
          ),
          if (settings.localBackend == LocalTtsBackend.pokkaMini) ...[
            const SizedBox(height: 16),
            SettingsSectionCard(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.graphic_eq, color: Colors.blueGrey),
                        SizedBox(width: 8),
                        Text(
                          '高级音频处理（参考音）',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '仅处理克隆音色所用的参考音，不影响合成朗读；默认关闭降噪和首尾静音裁剪，保留中间自然停顿。',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: settings.pokkaLanguageMode,
                      decoration: const InputDecoration(labelText: '配音语言（Pokka）'),
                      items: const [
                        DropdownMenuItem(value: 'auto', child: Text('自动（推荐）')),
                        DropdownMenuItem(value: 'zh', child: Text('中文')),
                        DropdownMenuItem(value: 'ja', child: Text('日语')),
                      ],
                      onChanged: (value) => ref
                          .read(ttsSettingsProvider.notifier)
                          .setPokkaLanguageMode(value ?? 'auto'),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '自动按字幕文本判断：含假名/日文则使用日语，否则使用中文；手动选择可强制覆盖。',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int>(
                      initialValue: settings.referenceDenoiseLevel,
                      decoration: const InputDecoration(labelText: '底噪消除'),
                      items: const [
                        DropdownMenuItem(value: 0, child: Text('关')),
                        DropdownMenuItem(value: 1, child: Text('轻度（1 遍）')),
                        DropdownMenuItem(value: 2, child: Text('标准（2 遍）')),
                        DropdownMenuItem(value: 3, child: Text('强力（3 遍）')),
                      ],
                      onChanged: (value) => ref
                          .read(ttsSettingsProvider.notifier)
                          .setReferenceDenoiseLevel(value ?? 0),
                    ),
                    const SizedBox(height: 8),
                    SettingsSwitchTile(
                      icon: Icons.content_cut,
                      title: '首尾静音裁剪',
                      subtitle: '去除首尾空白静音，保留中间自然停顿，减少无效特征帧。',
                      value: settings.referenceTrimSilence,
                      onChanged: (enabled) => ref
                          .read(ttsSettingsProvider.notifier)
                          .setReferenceTrimSilence(enabled),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '先消除底噪，再裁剪静音。有底噪时建议先降噪再裁剪效果更佳。',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: () => ref
                            .read(ttsSettingsProvider.notifier)
                            .resetReferenceAudioSettings(),
                        icon: const Icon(Icons.restart_alt),
                        label: const Text('恢复默认'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 16),
          SettingsSectionCard(
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => setState(
                () => _fishAdvancedExpanded = !_fishAdvancedExpanded,
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    const Icon(Icons.tune, color: Colors.blueGrey),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '高级设置（Fish Audio 备用）',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          const Text(
                            '本地配音无需设置，需要云端 Fish Audio 时再展开',
                            style: TextStyle(fontSize: 12, color: Colors.grey),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      _fishAdvancedExpanded ? '收起' : '展开',
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    Icon(
                      _fishAdvancedExpanded
                          ? Icons.expand_less
                          : Icons.expand_more,
                      color: Colors.grey,
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_fishAdvancedExpanded) ...[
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
                          'Fish Audio 服务',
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
                            '${_protocolLabel(provider.protocol)} · ${provider.model}'
                            '${provider.id == settings.activeProviderId ? ' · 当前服务' : ''}',
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '编辑',
                              icon: const Icon(Icons.edit_outlined),
                              onPressed: () =>
                                  _openProviderEditor(existing: provider),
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
                          'Fish Audio 音色（备用）',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          '仅在关闭本地配音、使用 Fish Audio 时生效。',
                          style: TextStyle(fontSize: 12, color: Colors.grey),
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
                                      final profilesNotifier = ref.read(
                                        voiceProfilesProvider.notifier,
                                      );
                                      final settingsNotifier = ref.read(
                                        ttsSettingsProvider.notifier,
                                      );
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
                                    final profilesNotifier = ref.read(
                                      voiceProfilesProvider.notifier,
                                    );
                                    final settingsNotifier = ref.read(
                                      ttsSettingsProvider.notifier,
                                    );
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
                            child: Text('还没有音色，可从当前曲目或本地音频生成。'),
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
                      'Fish Audio 测试合成',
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
        ],
      ),
    );
  }
}

/// VoiceBag 本机 HTTP 引擎配置表单：端点、模型标识、量化变体、推理后端与语言。
class _VoiceBagConfigFields extends StatefulWidget {
  const _VoiceBagConfigFields({
    required this.config,
    required this.onChanged,
  });

  final VoiceBagConfig config;
  final ValueChanged<VoiceBagConfig> onChanged;

  @override
  State<_VoiceBagConfigFields> createState() => _VoiceBagConfigFieldsState();
}

class _VoiceBagConfigFieldsState extends State<_VoiceBagConfigFields> {
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _modelId;
  late final TextEditingController _backendId;
  late final TextEditingController _variant;
  late final TextEditingController _language;
  late String _backend;

  @override
  void initState() {
    super.initState();
    final config = widget.config;
    _host = TextEditingController(text: config.host);
    _port = TextEditingController(text: '${config.port}');
    _modelId = TextEditingController(text: config.modelId);
    _backendId = TextEditingController(text: config.backendId);
    _variant = TextEditingController(text: config.variant);
    _language = TextEditingController(text: config.language);
    _backend = config.backend;
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _modelId.dispose();
    _backendId.dispose();
    _variant.dispose();
    _language.dispose();
    super.dispose();
  }

  void _emit() {
    final port = int.tryParse(_port.text.trim()) ?? widget.config.port;
    widget.onChanged(
      widget.config.copyWith(
        host: _host.text,
        port: port,
        modelId: _modelId.text,
        backendId: _backendId.text,
        variant: _variant.text,
        backend: _backend,
        language: _language.text,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '本机 VoiceBag 服务需在 App 内开启本地 HTTP API；模型与音色由 VoiceBag 管理，本应用不打包模型。',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _host,
                decoration: const InputDecoration(
                  labelText: '地址',
                  hintText: '127.0.0.1',
                  isDense: true,
                ),
                onChanged: (_) => _emit(),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _port,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '端口',
                  hintText: '16580',
                  isDense: true,
                ),
                onChanged: (_) => _emit(),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _modelId,
          decoration: const InputDecoration(
            labelText: '模型标识（留空用默认模型）',
            isDense: true,
          ),
          onChanged: (_) => _emit(),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _backendId,
                decoration: const InputDecoration(
                  labelText: '后端标识',
                  hintText: 'qwen3',
                  isDense: true,
                ),
                onChanged: (_) => _emit(),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _variant,
                decoration: const InputDecoration(
                  labelText: '量化变体',
                  hintText: 'Q4_K_M',
                  isDense: true,
                ),
                onChanged: (_) => _emit(),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                value: _backend,
                decoration: const InputDecoration(
                  labelText: '推理后端',
                  isDense: true,
                ),
                items: const ['CPU', 'WEBGPU']
                    .map((b) => DropdownMenuItem<String>(
                          value: b,
                          child: Text(b),
                        ))
                    .toList(),
                onChanged: (value) {
                  if (value == null) return;
                  setState(() => _backend = value);
                  _emit();
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _language,
                decoration: const InputDecoration(
                  labelText: '语言',
                  hintText: 'zh',
                  isDense: true,
                ),
                onChanged: (_) => _emit(),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
