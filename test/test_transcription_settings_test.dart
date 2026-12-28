import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('默认配置全部空白，语言默认日语到中文', () async {
    final notifier = TranscriptionSubtitleSettingsNotifier();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    final settings = notifier.state;
    expect(settings.enabled, isFalse);
    expect(settings.baseUrl, isEmpty);
    expect(settings.username, isEmpty);
    expect(settings.password, isEmpty);
    expect(settings.sourceLang, 'ja');
    expect(settings.targetLang, 'zh-cn');
    expect(settings.canSubmit, isFalse);
  });

  test('连接信息和语言本地持久化，恢复默认后清空', () async {
    final prefs = await SharedPreferences.getInstance();
    final notifier = TranscriptionSubtitleSettingsNotifier(prefs: prefs);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await notifier.setEnabled(true);
    await notifier.updateConnection(
      baseUrl: 'http://transl.example:2370',
      username: 'demo-user',
      password: 'demo-password',
    );
    await notifier.setLanguages(sourceLang: 'ja', targetLang: 'zh-cn');

    final raw = prefs.getString(TranscriptionSubtitleSettingsNotifier.preferenceKey);
    expect(raw, isNotNull);
    final decoded = jsonDecode(raw!) as Map<String, dynamic>;
    expect(decoded['baseUrl'], 'http://transl.example:2370');
    expect(decoded['username'], 'demo-user');
    expect(decoded['password'], 'demo-password');

    await notifier.resetDefaults();
    final reset = notifier.state;
    expect(reset.enabled, isFalse);
    expect(reset.baseUrl, isEmpty);
    expect(reset.username, isEmpty);
    expect(reset.password, isEmpty);
  });

}
