import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/providers/audio_provider.dart';
import 'package:kikoeru_flutter/src/providers/lyric_provider.dart';
import 'package:kikoeru_flutter/src/providers/translation_subtitle_coordinator.dart';
import 'package:kikoeru_flutter/src/services/log_service.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/transcription/gemini_live_transcription_service.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MockTranslationService implements TranslationSubtitleServiceBase {
  final List<AudioTrack> submitted = <AudioTrack>[];
  GeneratedSubtitle? result;
  Object? error;
  Completer<GeneratedSubtitle?>? pending;

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
  }) async {
    submitted.add(track);
    if (error != null) throw error!;
    if (pending != null) return pending!.future;
    return result;
  }
}

AudioTrack _track(String id) => AudioTrack(
      id: id,
      title: '$id.mp3',
      url: 'https://media.example.com/$id.mp3',
      hash: 'hash-$id',
      workId: 42,
      sourcePath: 'Disc/$id.mp3',
    );

GeneratedSubtitle _subtitle(String text, {bool transcriptionOnly = false}) =>
    GeneratedSubtitle(
      content: '[00:01.00]$text',
      fileName: 'song.lrc',
      lines: <LyricLine>[
        LyricLine(
          startTime: const Duration(seconds: 1),
          endTime: const Duration(seconds: 4),
          text: text,
        ),
      ],
      transcriptionOnly: transcriptionOnly,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('配置开启后成功生成字幕并刷新播放页歌词流', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()..result = _subtitle('第一句');
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });

    final settings = container.read(transcriptionSubtitleSettingsProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await settings.setEnabled(true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await settings.updateConnection(
      baseUrl: 'http://transl.example:2370',
      username: 'demo-user',
      password: 'demo-password',
    );

    final track = _track('track-1');
    trackChanges.add(track);
    final coordinator = container.read(translationSubtitleCoordinatorProvider.notifier);
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(container.read(lyricControllerProvider).lyrics.single.text, '第一句');
    expect(coordinator.state.busy, isFalse);
    expect(mock.submitted.single.id, 'track-1');
  });

  test('开关关闭时不调用远端任务服务', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });

    final track = _track('track-1');
    trackChanges.add(track);
    final coordinator = container.read(translationSubtitleCoordinatorProvider.notifier);
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(mock.submitted, isEmpty);
    expect(container.read(lyricControllerProvider).lyrics, isEmpty);
  });

  test('配置不完整时显示未启动提示且不提交任务', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });

    final track = _track('track-1');
    final coordinator = container.read(translationSubtitleCoordinatorProvider.notifier);
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(mock.submitted, isEmpty);
    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.errorMessage, contains('自动字幕未启动'));
    final logs = LogService.instance.logs.map((entry) => entry.message).join('\n');
    expect(logs, contains('自动字幕未启动'));
    expect(logs, isNot(contains('demo-password')));
  });

  test('服务异常时保留失败原因提示', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..error = const TranslationSubtitleException('网络连接失败');
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });

    final settings = container.read(transcriptionSubtitleSettingsProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await settings.setEnabled(true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await settings.updateConnection(
      baseUrl: 'http://transl.example:2370/kikoeta/',
      username: 'demo-user',
      password: 'demo-password',
    );

    final track = _track('track-1');
    final coordinator = container.read(translationSubtitleCoordinatorProvider.notifier);
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(mock.submitted.single.id, 'track-1');
    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.errorMessage, '网络连接失败，请检查服务地址');
    final logs = LogService.instance.logs.map((entry) => entry.message).join('\n');
    expect(logs, contains('生成失败'));
    expect(logs, isNot(contains('demo-password')));
    expect(logs, isNot(contains('demo-user')));
    expect(logs, contains('detail=网络连接失败'));
  });

  test('Google Live 来源选择转录服务，字幕带 transcriptionOnly 标记', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..result = _subtitle('Hello world', transcriptionOnly: true);
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiLiveTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });

    final settings = container.read(transcriptionSubtitleSettingsProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await settings.setEnabled(true);
    await settings.setSource(TranscriptionSubtitleSource.googleLive);
    await settings.updateGoogle(apiKey: 'test-key', googleModel: 'gemini-transcribe-live-1');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final track = _track('track-g');
    trackChanges.add(track);
    final coordinator = container.read(translationSubtitleCoordinatorProvider.notifier);
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(mock.submitted.single.id, 'track-g');
    final lyricState = container.read(lyricControllerProvider);
    expect(lyricState.lyrics.single.text, 'Hello world');
    expect(lyricState.transcriptionOnly, isTrue);
    expect(coordinator.state.busy, isFalse);
  });

  test('Google Live 翻译失败显示明确失败原因且不写入来源语言字幕', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..error = const TranslationSubtitleException('翻译失败', message: 'HTTP 500：rate limited');
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiLiveTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });

    final settings = container.read(transcriptionSubtitleSettingsProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await settings.setEnabled(true);
    await settings.setSource(TranscriptionSubtitleSource.googleLive);
    await settings.updateGoogle(apiKey: 'test-key', googleModel: 'gemini-transcribe-live-1');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final track = _track('track-g');
    trackChanges.add(track);
    final coordinator = container.read(translationSubtitleCoordinatorProvider.notifier);
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.errorMessage, contains('字幕翻译失败：HTTP 500'));
    expect(container.read(lyricControllerProvider).lyrics, isEmpty);
  });

  test('切曲后旧任务代际被取消，协调器回到空闲状态', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()..pending = Completer<GeneratedSubtitle?>();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });

    final settings = container.read(transcriptionSubtitleSettingsProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await settings.setEnabled(true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await settings.updateConnection(
      baseUrl: 'http://transl.example:2370',
      username: 'demo-user',
      password: 'demo-password',
    );

    final first = _track('track-1');
    final second = _track('track-2');
    final coordinator = container.read(translationSubtitleCoordinatorProvider.notifier);
    await coordinator.startFor(first);
    trackChanges.add(second);
    await coordinator.startFor(second);
    mock.pending!.complete(null);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(mock.submitted.map((t) => t.id), ['track-1', 'track-2']);
    expect(coordinator.state.busy, isFalse);
  });
}
