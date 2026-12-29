import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('默认关闭 AI 翻译，只注册 Gemini 整批转录 + Index 中文翻译工作流', () async {
    final notifier = TranscriptionSubtitleSettingsNotifier();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    final settings = notifier.state;
    expect(settings.baseUrl, isEmpty);
    expect(settings.sourceLang, 'ja');
    expect(settings.targetLang, 'zh-cn');
    expect(settings.aiTranslationEnabled, isFalse);
    expect(settings.workflowId, kDefaultSubtitleWorkflowId);
    expect(settings.canStartAiTranslation, isFalse);
    expect(kSubtitleTranslationWorkflows.map((w) => w.id), [
      'gemini_batch_index_zh',
    ]);
    expect(
      kSubtitleTranslationWorkflows.single.name,
      'Gemini 整批转录 + Index 中文翻译',
    );
    final json = settings.toJson();
    expect(json.containsKey('enabled'), isFalse);
    expect(json['aiTranslationEnabled'], isFalse);
    expect(json['workflowId'], kDefaultSubtitleWorkflowId);
  });

  test('模型选项仅保留官方整批转录 gemini-transcribe-1', () async {
    expect(kGoogleTranscriptionModels, ['gemini-transcribe-1']);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      TranscriptionSubtitleSettingsNotifier.preferenceKey,
      jsonEncode(<String, dynamic>{
        'enabled': true,
        'source': 'googleLive',
        'googleApiKey': 'secret-key',
        'googleModel': 'gemini-transcribe-live-1',
      }),
    );
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(notifier.state.googleModel, 'gemini-transcribe-1');
    // 旧配置里的 enabled 不再控制自动运行；新总开关默认关闭。
    expect(notifier.state.aiTranslationEnabled, isFalse);
    expect(notifier.state.toJson().containsKey('enabled'), isFalse);
    expect(notifier.state.canSubmit, isTrue);
    expect(notifier.state.canStartAiTranslation, isFalse);

    await notifier.setAiTranslationEnabled(true);
    expect(notifier.state.canStartAiTranslation, isTrue);
    await notifier.updateGoogle(googleModel: 'gemini-3.5-transcribe-live');
    expect(notifier.state.canSubmit, isFalse);
    expect(notifier.state.canStartAiTranslation, isFalse);
  });

  test('开启总开关后才可提交，并可按工作流列表选择保存', () async {
    final prefs = await SharedPreferences.getInstance();
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await notifier.updateGoogle(
      apiKey: 'secret-key',
      googleModel: 'gemini-transcribe-1',
    );
    expect(notifier.state.canSubmit, isTrue);
    expect(notifier.state.canStartAiTranslation, isFalse);

    await notifier.setAiTranslationEnabled(true);
    expect(notifier.state.aiTranslationEnabled, isTrue);
    expect(notifier.state.isGoogleLive, isTrue);
    expect(notifier.state.canStartAiTranslation, isTrue);

    await notifier.setWorkflow('not-exists');
    expect(notifier.state.workflowId, kDefaultSubtitleWorkflowId);
    await notifier.setWorkflow(kDefaultSubtitleWorkflowId);
    expect(notifier.state.workflowId, kDefaultSubtitleWorkflowId);

    final raw1 = prefs.getString(
      TranscriptionSubtitleSettingsNotifier.preferenceKey,
    );
    final decoded1 = jsonDecode(raw1!) as Map<String, dynamic>;
    expect(decoded1['aiTranslationEnabled'], isTrue);
    expect(decoded1['workflowId'], kDefaultSubtitleWorkflowId);

    await notifier.setAiTranslationEnabled(false);
    expect(notifier.state.aiTranslationEnabled, isFalse);
    expect(notifier.state.canStartAiTranslation, isFalse);
    final raw2 = prefs.getString(
      TranscriptionSubtitleSettingsNotifier.preferenceKey,
    );
    expect(
      (jsonDecode(raw2!) as Map<String, dynamic>)['aiTranslationEnabled'],
      isFalse,
    );
  });

  test('旧配置无新字段时默认关闭 AI 翻译并回退默认工作流', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      TranscriptionSubtitleSettingsNotifier.preferenceKey,
      jsonEncode(<String, dynamic>{
        'enabled': true,
        'baseUrl': 'http://old.example:2370',
        'username': 'old-user',
        'password': 'old-password',
        'sourceLang': 'ja',
        'targetLang': 'zh-cn',
      }),
    );
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(notifier.state.aiTranslationEnabled, isFalse);
    expect(notifier.state.workflowId, kDefaultSubtitleWorkflowId);
    expect(notifier.state.googleModel, 'gemini-transcribe-1');
    expect(notifier.state.googleApiKey, isEmpty);
    expect(notifier.state.canStartAiTranslation, isFalse);
  });

  test('恢复默认同时关闭 AI 翻译、清空 Google Key 与模型并回退工作流', () async {
    final prefs = await SharedPreferences.getInstance();
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await notifier.updateGoogle(apiKey: 'secret-key');
    await notifier.setAiTranslationEnabled(true);

    await notifier.resetDefaults();
    expect(notifier.state.aiTranslationEnabled, isFalse);
    expect(notifier.state.workflowId, kDefaultSubtitleWorkflowId);
    expect(notifier.state.googleApiKey, isEmpty);
    expect(notifier.state.googleModel, 'gemini-transcribe-1');
    expect(notifier.state.canStartAiTranslation, isFalse);
  });

  test('开关、工作流、连接信息和语言本地持久化', () async {
    final prefs = await SharedPreferences.getInstance();
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await notifier.updateGoogle(apiKey: 'secret-key');
    await notifier.setLanguages(sourceLang: 'ja', targetLang: 'zh-cn');
    await notifier.setAiTranslationEnabled(true);
    await notifier.setWorkflow(kDefaultSubtitleWorkflowId);

    final raw = prefs.getString(
      TranscriptionSubtitleSettingsNotifier.preferenceKey,
    );
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map<String, dynamic>;
    expect(decoded.containsKey('enabled'), isFalse);
    expect(decoded['aiTranslationEnabled'], isTrue);
    expect(decoded['workflowId'], kDefaultSubtitleWorkflowId);
    expect(decoded['googleApiKey'], 'secret-key');
    expect(decoded['sourceLang'], 'ja');

    final reloaded = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(reloaded.state.aiTranslationEnabled, isTrue);
    expect(reloaded.state.workflowId, kDefaultSubtitleWorkflowId);
    expect(reloaded.state.canStartAiTranslation, isTrue);
  });
}
