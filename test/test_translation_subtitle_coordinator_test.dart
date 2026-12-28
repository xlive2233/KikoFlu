import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/providers/audio_provider.dart';
import 'package:kikoeru_flutter/src/providers/lyric_provider.dart';
import 'package:kikoeru_flutter/src/providers/translation_subtitle_coordinator.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MockTranslationService implements TranslationSubtitleServiceBase {
  final List<AudioTrack> submitted = <AudioTrack>[];
  GeneratedSubtitle? result;
  Completer<GeneratedSubtitle?>? pending;

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
  }) async {
    submitted.add(track);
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

GeneratedSubtitle _subtitle(String text) => GeneratedSubtitle(
      content: '[00:01.00]$text',
      fileName: 'song.lrc',
      lines: <LyricLine>[
        LyricLine(
          startTime: const Duration(seconds: 1),
          endTime: const Duration(seconds: 4),
          text: text,
        ),
      ],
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
