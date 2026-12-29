import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/providers/audio_provider.dart';
import 'package:kikoeru_flutter/src/providers/lyric_provider.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/providers/translation_subtitle_coordinator.dart';
import 'package:kikoeru_flutter/src/services/log_service.dart';
import 'package:kikoeru_flutter/src/services/transcription/gemini_batch_transcription_service.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MockTranslationService implements TranslationSubtitleServiceBase {
  final List<AudioTrack> submitted = <AudioTrack>[];
  final List<SubtitleGenerationStage> stages = <SubtitleGenerationStage>[];
  GeneratedSubtitle? result;
  Object? error;
  Completer<GeneratedSubtitle?>? pending;

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
    void Function(SubtitleGenerationStage)? onStage,
  }) async {
    submitted.add(track);
    for (final stage in <SubtitleGenerationStage>[
      SubtitleGenerationStage.preparingAudio,
      SubtitleGenerationStage.uploadingAudio,
      SubtitleGenerationStage.transcribing,
      SubtitleGenerationStage.translating,
    ]) {
      if (isAlive != null && !isAlive()) return null;
      stages.add(stage);
      onStage?.call(stage);
      await Future<void>.delayed(Duration.zero);
    }
    if (isAlive != null && !isAlive()) return null;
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
          startTime: Duration.zero,
          endTime: const Duration(seconds: 4),
          text: text,
        ),
      ],
      transcriptionOnly: transcriptionOnly,
    );

Future<void> _configureGoogle(ProviderContainer container) async {
  final settings = container.read(
    transcriptionSubtitleSettingsProvider.notifier,
  );
  await Future<void>.delayed(const Duration(milliseconds: 30));
  await settings.setSource(TranscriptionSubtitleSource.googleLive);
  await settings.updateGoogle(
    apiKey: 'test-key',
    googleModel: 'gemini-transcribe-1',
  );
  await settings.setAiTranslationEnabled(true);
  await Future<void>.delayed(const Duration(milliseconds: 20));
}

Future<void> _addTrack(
  ProviderContainer container,
  StreamController<AudioTrack?> changes,
  AudioTrack track,
) async {
  container.read(currentTrackProvider);
  changes.add(track);
  for (var i = 0; i < 100; i++) {
    final current = container.read(currentTrackProvider).value;
    if (current?.id == track.id) return;
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  fail('track did not become current: ${track.id}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('手动触发生成成功、经历完整步骤并刷新当前歌词', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..result = _subtitle('第一句', transcriptionOnly: true);
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);

    final track = _track('track-1');
    await _addTrack(container, trackChanges, track);
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(mock.submitted.single.id, 'track-1');
    expect(mock.stages, <SubtitleGenerationStage>[
      SubtitleGenerationStage.preparingAudio,
      SubtitleGenerationStage.uploadingAudio,
      SubtitleGenerationStage.transcribing,
      SubtitleGenerationStage.translating,
    ]);
    final lyricState = container.read(lyricControllerProvider);
    expect(lyricState.lyrics.single.text, '第一句');
    expect(lyricState.transcriptionOnly, isTrue);
    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.stage, TranslationSubtitleStage.completed);
    expect(coordinator.state.stepIndex, 5);
    expect(coordinator.state.matchesTrack(track), isTrue);
  });

  test('配置不完整时显示中文失败原因且不调用服务', () async {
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

    final settings = container.read(
      transcriptionSubtitleSettingsProvider.notifier,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await settings.setAiTranslationEnabled(true);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    container.read(currentTrackProvider);
    final track = _track('track-1');
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(mock.submitted, isEmpty);
    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.stage, TranslationSubtitleStage.failed);
    expect(coordinator.state.errorMessage, contains('无法生成字幕'));
    expect(coordinator.state.matchesTrack(track), isTrue);
    final logs = LogService.instance.logs
        .map((entry) => entry.message)
        .join('\n');
    expect(logs, isNot(contains('demo-password')));
  });

  test('服务异常时卡片显示中文失败原因并释放锁', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..error = const TranslationSubtitleException('网络连接失败');
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);

    container.read(currentTrackProvider);
    final track = _track('track-1');
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(mock.submitted.single.id, 'track-1');
    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.stage, TranslationSubtitleStage.failed);
    expect(coordinator.state.errorMessage, '网络连接失败，请检查服务地址');
    expect(coordinator.state.matchesTrack(track), isTrue);
    final logs = LogService.instance.logs
        .map((entry) => entry.message)
        .join('\n');
    expect(logs, contains('生成失败'));
    expect(logs, isNot(contains('test-key')));
    expect(logs, contains('detail=网络连接失败'));
  });

  test('切歌不会自动触发、不会取消任务、不会并发，也不会把结果串到别的曲目', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..pending = Completer<GeneratedSubtitle?>();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);

    final first = _track('track-1');
    final second = _track('track-2');
    await _addTrack(container, trackChanges, first);
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(first);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 任务进行中：重复手动触发第二首应被全局单飞锁直接忽略。
    await coordinator.startFor(second);
    // 切歌：不自动触发、不取消、不并发。
    await _addTrack(container, trackChanges, second);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(mock.submitted.map((t) => t.id), ['track-1']);
    expect(coordinator.state.busy, isTrue);
    expect(coordinator.state.matchesTrack(first), isTrue);
    expect(coordinator.state.matchesTrack(second), isFalse);
    expect(coordinator.state.stage, TranslationSubtitleStage.translating);
    expect(container.read(lyricControllerProvider).lyrics, isEmpty);

    // 完成原曲任务：当前已是第二首，不应覆盖第二首歌词。
    mock.pending!.complete(_subtitle('第一首中文字幕', transcriptionOnly: true));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.stage, TranslationSubtitleStage.completed);
    expect(coordinator.state.matchesTrack(first), isTrue);
    expect(coordinator.state.matchesTrack(second), isFalse);
    expect(container.read(lyricControllerProvider).lyrics, isEmpty);
    expect(mock.submitted.map((t) => t.id), ['track-1']);

    // 锁释放后，才允许对当前曲目再次手动发起。
    mock.pending = null;
    mock.result = _subtitle('第二首中文字幕', transcriptionOnly: true);
    await coordinator.startFor(second);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(mock.submitted.map((t) => t.id), ['track-1', 'track-2']);
    expect(
      container.read(lyricControllerProvider).lyrics.single.text,
      '第二首中文字幕',
    );
  });

  test('切换曲目但不点击时绝不会自动调用翻译服务', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);
    container.read(translationSubtitleCoordinatorProvider);
    await _addTrack(container, trackChanges, _track('track-1'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await _addTrack(container, trackChanges, _track('track-2'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(mock.submitted, isEmpty);
    expect(
      container.read(translationSubtitleCoordinatorProvider).busy,
      isFalse,
    );
  });

  test('取消后保持锁到请求返回，释放后才允许下一次手动任务', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..pending = Completer<GeneratedSubtitle?>();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);

    final first = _track('track-1');
    final second = _track('track-2');
    await _addTrack(container, trackChanges, first);
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(first);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(coordinator.state.busy, isTrue);

    coordinator.cancelCurrent();
    expect(coordinator.state.busy, isTrue);
    expect(coordinator.state.cancelling, isTrue);
    // 取消中仍忽略手动触发。
    await coordinator.startFor(second);
    expect(mock.submitted.map((t) => t.id), ['track-1']);

    mock.pending!.complete(null);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.stage, TranslationSubtitleStage.cancelled);
    expect(coordinator.state.cancelling, isFalse);

    mock.pending = null;
    mock.result = _subtitle('重试成功', transcriptionOnly: true);
    await coordinator.startFor(second);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(mock.submitted.map((t) => t.id), ['track-1', 'track-2']);
    expect(coordinator.state.stage, TranslationSubtitleStage.completed);
  });

  test('翻译失败显示明确失败原因且不写入来源语言字幕', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..error = const TranslationSubtitleException(
        '翻译失败',
        message: 'HTTP 500：rate limited',
      );
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);

    final track = _track('track-g');
    await _addTrack(container, trackChanges, track);
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(coordinator.state.busy, isFalse);
    expect(coordinator.state.errorMessage, contains('字幕翻译失败：HTTP 500'));
    expect(container.read(lyricControllerProvider).lyrics, isEmpty);
  });

  test('收起进行中卡片不取消不释放锁，重开不重复发起；完成后自动收起', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..pending = Completer<GeneratedSubtitle?>();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);

    final track = _track('track-hide');
    await _addTrack(container, trackChanges, track);
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(coordinator.state.busy, isTrue);
    expect(coordinator.state.cardHidden, isFalse);

    coordinator.hideCard();
    expect(coordinator.state.cardHidden, isTrue);
    expect(coordinator.state.busy, isTrue);
    expect(coordinator.state.stage, TranslationSubtitleStage.translating);

    // 收起后任务锁仍在：重复触发被忽略，不会再次提交。
    await coordinator.startFor(track);
    expect(mock.submitted, hasLength(1));
    expect(coordinator.state.busy, isTrue);

    coordinator.showCard();
    expect(coordinator.state.cardHidden, isFalse);
    expect(mock.submitted, hasLength(1));

    mock.pending!.complete(_subtitle('自动收起', transcriptionOnly: true));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(coordinator.state.stage, TranslationSubtitleStage.completed);
    expect(coordinator.state.cardHidden, isFalse);
    expect(container.read(lyricControllerProvider).lyrics.single.text, '自动收起');

    await Future<void>.delayed(const Duration(milliseconds: 1900));
    expect(coordinator.state.stage, TranslationSubtitleStage.completed);
    expect(coordinator.state.cardHidden, isTrue);
    expect(coordinator.state.busy, isFalse);
  });

  test('失败不自动收起，关闭失败卡片后释放锁可重新发起', () async {
    SharedPreferences.setMockInitialValues({});
    final trackChanges = StreamController<AudioTrack?>();
    final mock = MockTranslationService()
      ..error = const TranslationSubtitleException('网络连接失败');
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await trackChanges.close();
    });
    await _configureGoogle(container);

    final track = _track('track-fail-close');
    await _addTrack(container, trackChanges, track);
    final coordinator = container.read(
      translationSubtitleCoordinatorProvider.notifier,
    );
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(coordinator.state.stage, TranslationSubtitleStage.failed);
    expect(coordinator.state.errorMessage, '网络连接失败，请检查服务地址');
    expect(coordinator.state.cardHidden, isFalse);

    // 失败不会自动收起。
    await Future<void>.delayed(const Duration(milliseconds: 1900));
    expect(coordinator.state.stage, TranslationSubtitleStage.failed);
    expect(coordinator.state.cardHidden, isFalse);

    coordinator.hideCard();
    expect(coordinator.state.cardHidden, isTrue);
    expect(coordinator.state.busy, isFalse);

    mock.error = null;
    mock.result = _subtitle('重试成功', transcriptionOnly: true);
    await coordinator.startFor(track);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(mock.submitted, hasLength(2));
    expect(coordinator.state.cardHidden, isFalse);
    expect(coordinator.state.stage, TranslationSubtitleStage.completed);
  });
}
