import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/dubbing_provider.dart';
import '../providers/tts_settings_provider.dart';
import '../widgets/settings_section.dart';

/// 中文配音（TTS）设置子页。当前版本只保留端内 Pokka Mini 主线。
class DubbingSettingsScreen extends ConsumerStatefulWidget {
  const DubbingSettingsScreen({super.key});

  @override
  ConsumerState<DubbingSettingsScreen> createState() =>
      _DubbingSettingsScreenState();
}

class _DubbingSettingsScreenState extends ConsumerState<DubbingSettingsScreen> {
  bool? _modelInstalled;
  bool _modelBusy = false;
  double? _modelProgress;
  String? _modelMessage;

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
      await ref.read(pokkaModelManagerProvider).ensureInstalled(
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
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: const Text('删除')),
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

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(ttsSettingsProvider);
    final ttsVolume = (settings.ttsVolume * 100).round();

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
                  const Row(
                    children: [
                      Icon(Icons.bolt, color: Colors.deepOrange),
                      SizedBox(width: 8),
                      Text('本地配音', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '首次自动下载约 145MB 模型；同一音频只克隆一次并复用；切歌会自动继续。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Icon(
                        _modelInstalled == true ? Icons.check_circle_outline : Icons.cloud_download_outlined,
                        size: 20,
                        color: _modelInstalled == true ? Colors.green : Colors.orange,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _modelInstalled == null
                              ? '正在检查模型状态…'
                              : (_modelInstalled == true ? '模型已就绪（约 145MB）' : '模型未下载，首次开启配音时自动下载'),
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                  if (_modelBusy || _modelMessage != null) ...[
                    const SizedBox(height: 8),
                    if (_modelBusy) LinearProgressIndicator(value: _modelProgress, color: Colors.orange),
                    const SizedBox(height: 4),
                    Text(_modelMessage ?? '', style: const TextStyle(fontSize: 12, color: Colors.grey)),
                    if (_modelProgress != null)
                      Text('${(_modelProgress! * 100).round()}%',
                          style: const TextStyle(fontSize: 12, color: Colors.orange, fontWeight: FontWeight.w600)),
                  ],
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextButton.icon(
                          onPressed: _modelBusy ? null : _downloadModel,
                          icon: const Icon(Icons.download),
                          label: Text(_modelInstalled == true ? '校验/重新下载模型' : '立即下载模型'),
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
                  Text('原声压低程度：${TtsSettings.factorToDuckLevel(settings.duckVolume).round()}%',
                      style: const TextStyle(fontSize: 16)),
                  Slider(
                    value: TtsSettings.factorToDuckLevel(settings.duckVolume),
                    min: 0,
                    max: 100,
                    divisions: 100,
                    label: '${TtsSettings.factorToDuckLevel(settings.duckVolume).round()}%',
                    onChanged: (level) => ref
                        .read(ttsSettingsProvider.notifier)
                        .setDuckVolume(TtsSettings.duckLevelToFactor(level)),
                  ),
                  const Text('0% 不压低；100% 配音播放期间原声静音；关闭配音或出错时恢复原声。',
                      style: TextStyle(fontSize: 12, color: Colors.grey)),
                  const SizedBox(height: 12),
                  Text('配音音量：$ttsVolume%', style: const TextStyle(fontSize: 16)),
                  Slider(
                    value: ttsVolume.toDouble(),
                    min: 0,
                    max: 100,
                    divisions: 100,
                    label: '$ttsVolume%',
                    onChanged: (level) => ref.read(ttsSettingsProvider.notifier).setTtsVolume(level / 100.0),
                  ),
                  const Text('只调整 TTS 配音输出音量，不影响视频、歌曲等原声。',
                      style: TextStyle(fontSize: 12, color: Colors.grey)),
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
                  const Row(
                    children: [
                      Icon(Icons.graphic_eq, color: Colors.blueGrey),
                      SizedBox(width: 8),
                      Text('高级音频处理（参考音）', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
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
                    onChanged: (value) =>
                        ref.read(ttsSettingsProvider.notifier).setPokkaLanguageMode(value ?? 'auto'),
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
                    onChanged: (value) =>
                        ref.read(ttsSettingsProvider.notifier).setReferenceDenoiseLevel(value ?? 0),
                  ),
                  const SizedBox(height: 8),
                  SettingsSwitchTile(
                    icon: Icons.content_cut,
                    title: '首尾静音裁剪',
                    subtitle: '去除首尾空白静音，保留中间自然停顿，减少无效特征帧。',
                    value: settings.referenceTrimSilence,
                    onChanged: (enabled) =>
                        ref.read(ttsSettingsProvider.notifier).setReferenceTrimSilence(enabled),
                  ),
                  const SizedBox(height: 8),
                  const Text('先消除底噪，再裁剪静音。有底噪时建议先降噪再裁剪效果更佳。',
                      style: TextStyle(fontSize: 12, color: Colors.grey)),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: () => ref.read(ttsSettingsProvider.notifier).resetReferenceAudioSettings(),
                      icon: const Icon(Icons.restart_alt),
                      label: const Text('恢复默认'),
                    ),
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
