import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('默认配置空白，无自动翻译开关字段，语言默认日语到中文', () async {
    final notifier = TranscriptionSubtitleSettingsNotifier();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    final settings = notifier.state;
    expect(settings.baseUrl, isEmpty);
    expect(settings.username, isEmpty);
    expect(settings.password, isEmpty);
    expect(settings.sourceLang, 'ja');
    expect(settings.targetLang, 'zh-cn');
    expect(settings.canSubmit, isFalse);
    final json = settings.toJson();
    expect(json.containsKey('enabled'), isFalse);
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
    // 旧配置里的 enabled 不再控制自动运行，也不影响手动提交校验。
    expect(notifier.state.toJson().containsKey('enabled'), isFalse);
    expect(notifier.state.canSubmit, isTrue);

    await notifier.updateGoogle(googleModel: 'gemini-3.5-transcribe-live');
    expect(notifier.state.canSubmit, isFalse);
  });

  test('Google 来源按 Key 与模型校验，自建来源不受影响', () async {
    final prefs = await SharedPreferences.getInstance();
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await notifier.setSource(TranscriptionSubtitleSource.googleLive);
    expect(notifier.state.canSubmit, isFalse);

    await notifier.updateGoogle(apiKey: 'secret-key', googleModel: 'gemini-transcribe-1');
    expect(notifier.state.canSubmit, isTrue);
    expect(notifier.state.isGoogleLive, isTrue);

    await notifier.updateGoogle(googleModel: 'not-allowed-model');
    expect(notifier.state.canSubmit, isFalse);

    await notifier.setSource(TranscriptionSubtitleSource.selfHosted);
    expect(notifier.state.isGoogleLive, isFalse);
    expect(notifier.state.canSubmit, isFalse);
    await notifier.updateConnection(
      baseUrl: 'http://transl.example:2370',
      username: 'demo-user',
      password: 'demo-password',
    );
    expect(notifier.state.canSubmit, isTrue);
  });

  test('旧配置（无 source / googleModel）增量兼容为自建来源与默认模型', () async {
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

    expect(notifier.state.source, TranscriptionSubtitleSource.selfHosted);
    expect(notifier.state.googleModel, 'gemini-transcribe-1');
    expect(notifier.state.googleApiKey, isEmpty);
    expect(notifier.state.canSubmit, isTrue);
  });

  test('恢复默认同时清空 Google Key 与模型', () async {
    final prefs = await SharedPreferences.getInstance();
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await notifier.setSource(TranscriptionSubtitleSource.googleLive);
    await notifier.updateGoogle(apiKey: 'secret-key');

    await notifier.resetDefaults();
    expect(notifier.state.source, TranscriptionSubtitleSource.selfHosted);
    expect(notifier.state.googleApiKey, isEmpty);
    expect(notifier.state.googleModel, 'gemini-transcribe-1');
    expect(notifier.state.canSubmit, isFalse);
  });

  test('连接信息和语言本地持久化，恢复默认后清空', () async {
    final prefs = await SharedPreferences.getInstance();
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await notifier.updateConnection(
      baseUrl: 'http://transl.example:2370',
      username: 'demo-user',
      password: 'demo-password',
    );
    await notifier.setLanguages(sourceLang: 'ja', targetLang: 'zh-cn');

    final raw = prefs.getString(TranscriptionSubtitleSettingsNotifier.preferenceKey);
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map<String, dynamic>;
    expect(decoded.containsKey('enabled'), isFalse);
    expect(decoded['baseUrl'], 'http://transl.example:2370');
    expect(decoded['username'], 'demo-user');
    expect(decoded['password'], 'demo-password');

    await notifier.resetDefaults();
    final reset = notifier.state;
    expect(reset.baseUrl, isEmpty);
    expect(reset.username, isEmpty);
    expect(reset.password, isEmpty);
  });
}
