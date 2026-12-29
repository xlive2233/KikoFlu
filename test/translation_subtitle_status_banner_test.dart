import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/providers/audio_provider.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/providers/translation_subtitle_coordinator.dart';
import 'package:kikoeru_flutter/src/services/transcription/gemini_batch_transcription_service.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';
import 'package:kikoeru_flutter/src/widgets/player/translation_subtitle_status_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BannerMockService implements TranslationSubtitleServiceBase {
  final List<AudioTrack> submitted = <AudioTrack>[];
  Completer<GeneratedSubtitle?>? pending;
  Object? error;

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
    void Function(SubtitleGenerationStage)? onStage,
  }) async {
    submitted.add(track);
    onStage?.call(SubtitleGenerationStage.preparingAudio);
    await Future<void>.delayed(Duration.zero);
    onStage?.call(SubtitleGenerationStage.uploadingAudio);
    await Future<void>.delayed(Duration.zero);
    onStage?.call(SubtitleGenerationStage.transcribing);
    await Future<void>.delayed(Duration.zero);
    onStage?.call(SubtitleGenerationStage.translating);
    await Future<void>.delayed(Duration.zero);
    if (error != null) throw error!;
    if (pending != null) return pending!.future;
    return null;
  }
}

AudioTrack _track(String id) => AudioTrack(
  id: id,
  title: "$id.mp3",
  url: "https://media.example.com/$id.mp3",
  hash: "hash-$id",
  workId: 42,
  sourcePath: "Disc/$id.mp3",
);

GeneratedSubtitle _subtitle(String text) => GeneratedSubtitle(
  content: "[00:01.00]$text",
  fileName: "song.lrc",
  lines: <LyricLine>[
    LyricLine(
      startTime: Duration.zero,
      endTime: const Duration(seconds: 4),
      text: text,
    ),
  ],
  transcriptionOnly: true,
);

Future<void> _configureGoogle(
  ProviderContainer container, {
  bool enableAi = true,
}) async {
  final settings = container.read(
    transcriptionSubtitleSettingsProvider.notifier,
  );
  await Future<void>.delayed(const Duration(milliseconds: 30));
  await settings.setSource(TranscriptionSubtitleSource.googleLive);
  await settings.updateGoogle(
    apiKey: "test-key",
    googleModel: "gemini-transcribe-1",
  );
  if (enableAi) {
    await settings.setAiTranslationEnabled(true);
  }
  await Future<void>.delayed(const Duration(milliseconds: 20));
}

Future<ProviderContainer> _pumpBanner(
  WidgetTester tester,
  AudioTrack track,
  _BannerMockService mock, {
  bool enableAi = true,
}) async {
  final container = ProviderContainer(
    overrides: [
      currentTrackProvider.overrideWith(
        (ref) => Stream<AudioTrack?>.value(track),
      ),
      translationSubtitleServiceProvider.overrideWithValue(mock),
      geminiTranscriptionServiceProvider.overrideWithValue(mock),
    ],
  );
  addTearDown(container.dispose);
  await tester.runAsync(
    () => _configureGoogle(container, enableAi: enableAi),
  );
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Center(child: TranslationSubtitleStatusBanner()),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 20));
  return container;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets("收起进行中卡片后显示查看进度，重开不重复发起", (tester) async {
    SharedPreferences.setMockInitialValues({});
    final mock = _BannerMockService()
      ..pending = Completer<GeneratedSubtitle?>();
    final track = _track("track-ui-1");
    final container = await _pumpBanner(tester, track, mock);

    expect(find.text("当前曲目还没有字幕"), findsOneWidget);
    await tester.tap(find.text("AI 翻译字幕"));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(mock.submitted, hasLength(1));
    expect(find.text("正在生成字幕"), findsOneWidget);

    // 明确的“后台运行”按钮：收起卡片、后台继续且不释放单任务锁。
    await tester.tap(find.text("后台运行"));
    await tester.pump();
    expect(find.text("正在生成字幕"), findsNothing);
    expect(find.text("后台翻译中 · 查看进度"), findsOneWidget);
    expect(container.read(translationSubtitleCoordinatorProvider).busy, isTrue);

    await tester.tap(find.text("后台翻译中 · 查看进度"));
    await tester.pump();
    expect(find.text("正在生成字幕"), findsOneWidget);
    expect(mock.submitted, hasLength(1));
    expect(container.read(translationSubtitleCoordinatorProvider).busy, isTrue);

    // 右上角关闭按钮同样只是收起，重开后仍不重复发起。
    await tester.tap(find.byTooltip("收起卡片（后台继续）"));
    await tester.pump();
    expect(find.text("正在生成字幕"), findsNothing);
    expect(find.text("后台翻译中 · 查看进度"), findsOneWidget);
    await tester.tap(find.text("后台翻译中 · 查看进度"));
    await tester.pump();
    expect(find.text("正在生成字幕"), findsOneWidget);
    expect(mock.submitted, hasLength(1));

    await tester.runAsync(() async {
      mock.pending!.complete(_subtitle("界面完成"));
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pump();
    expect(find.text("字幕已生成"), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1900));
    expect(find.text("字幕已生成"), findsNothing);
  });

  testWidgets("失败不自动收起，关闭失败卡片后可重新发起", (tester) async {
    SharedPreferences.setMockInitialValues({});
    final mock = _BannerMockService()
      ..error = const TranslationSubtitleException("翻译失败", message: "HTTP 500");
    final track = _track("track-ui-2");
    await _pumpBanner(tester, track, mock);

    await tester.tap(find.text("AI 翻译字幕"));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text("字幕生成失败"), findsOneWidget);
    expect(find.textContaining("字幕翻译失败：HTTP 500"), findsOneWidget);
    expect(find.text("重试"), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 1900));
    expect(find.text("字幕生成失败"), findsOneWidget);
    expect(find.text("重试"), findsOneWidget);

    await tester.tap(find.byTooltip("收起状态卡片"));
    await tester.pump();
    expect(find.text("字幕生成失败"), findsNothing);
    expect(find.text("AI 翻译字幕"), findsOneWidget);

    mock.error = null;
    mock.pending = Completer<GeneratedSubtitle?>();
    await tester.tap(find.text("AI 翻译字幕"));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(mock.submitted, hasLength(2));
    expect(find.text("正在生成字幕"), findsOneWidget);
    await tester.runAsync(() async {
      mock.pending!.complete(null);
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pump();
  });

  testWidgets("AI 翻译总开关关闭时播放页不显示入口且不能发起", (tester) async {
    SharedPreferences.setMockInitialValues({});
    final mock = _BannerMockService()
      ..pending = Completer<GeneratedSubtitle?>();
    final track = _track("track-ui-off");
    final container = await _pumpBanner(tester, track, mock, enableAi: false);

    expect(find.text("当前曲目还没有字幕"), findsNothing);
    expect(find.text("AI 翻译字幕"), findsNothing);
    expect(find.text("后台翻译中 · 查看进度"), findsNothing);
    // 即使绕过 UI 直接调用，关闭状态下也不会发起请求。
    await container
        .read(translationSubtitleCoordinatorProvider.notifier)
        .startFor(track);
    await tester.pump();
    expect(mock.submitted, isEmpty);
    expect(
      container.read(translationSubtitleCoordinatorProvider).busy,
      isFalse,
    );
  });
}
