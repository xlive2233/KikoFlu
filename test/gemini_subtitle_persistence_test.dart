import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/providers/audio_provider.dart';
import 'package:kikoeru_flutter/src/providers/lyric_provider.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/providers/translation_subtitle_coordinator.dart';
import 'package:kikoeru_flutter/src/services/log_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';
import 'package:kikoeru_flutter/src/services/transcription/gemini_batch_transcription_service.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Documents extends PathProviderPlatform {
  _Documents(this.directory);
  final String directory;
  @override
  Future<String?> getApplicationDocumentsPath() async => directory;
}

class _MockService implements TranslationSubtitleServiceBase {
  final List<AudioTrack> submitted = <AudioTrack>[];
  GeneratedSubtitle? result;

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
    void Function(SubtitleGenerationStage)? onStage,
  }) async {
    submitted.add(track);
    return result;
  }
}

AudioTrack _track() => const AudioTrack(
      id: 'song-hash',
      title: 'song.mp3',
      url: 'https://media.example.com/song.mp3',
      hash: 'song-hash',
      workId: 42,
      sourcePath: 'Disc/song.mp3',
    );

GeneratedSubtitle _chineseSubtitle() => GeneratedSubtitle(
      content: '[00:00.00]你好\n[00:02.00]今天天气真好',
      fileName: 'song.lrc',
      lines: <LyricLine>[
        LyricLine(
          startTime: Duration.zero,
          endTime: Duration(seconds: 2),
          text: '你好',
        ),
        LyricLine(
          startTime: Duration(seconds: 2),
          endTime: Duration(seconds: 4),
          text: '今天天气真好',
        ),
      ],
      transcriptionOnly: true,
    );

Future<void> _enableGoogleLive(ProviderContainer container) async {
  final settings =
      container.read(transcriptionSubtitleSettingsProvider.notifier);
  await Future<void>.delayed(const Duration(milliseconds: 30));
  await settings.setSource(TranscriptionSubtitleSource.googleLive);
  await settings.updateGoogle(
    apiKey: 'test-key',
    googleModel: 'gemini-transcribe-1',
  );
  await settings.setAiTranslationEnabled(true);
  await Future<void>.delayed(const Duration(milliseconds: 20));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test('生成中文字幕按 RJ/workId 与原目录保存，下次播放直接复用不重复调用', () async {
    final temp =
        await Directory.systemTemp.createTemp('kiko-gemini-persist-');
    final provider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Documents(temp.path);
    databaseFactory = databaseFactoryFfi;
    Hive.init('${temp.path}/hive');
    final downloads = await Directory('${temp.path}/external').create();
    SharedPreferences.setMockInitialValues({
      'custom_download_path': downloads.path,
    });
    await StorageService.init();
    await SubtitleLibraryService.ensureInitialized();
    addTearDown(() async {
      await (await SubtitleDatabase.instance.database).close();
      await Hive.close();
      PathProviderPlatform.instance = provider;
      await temp.delete(recursive: true);
    });

    final mock = _MockService()..result = _chineseSubtitle();
    final track = _track();
    final trackChanges = StreamController<AudioTrack?>();
    final container = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => trackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      container.dispose();
      trackChanges.close();
    });
    await _enableGoogleLive(container);

    final currentTrack = container.read(currentTrackProvider.future);
    trackChanges.add(track);
    await currentTrack;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await container
        .read(translationSubtitleCoordinatorProvider.notifier)
        .startFor(track);
    for (var i = 0;
        i < 300 && container.read(lyricControllerProvider).lyrics.isEmpty;
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    final state = container.read(lyricControllerProvider);
    expect(state.lyrics.map((line) => line.text), ['你好', '今天天气真好']);
    expect(state.transcriptionOnly, isTrue);
    expect(mock.submitted, hasLength(1));

    final root = await SubtitleLibraryService.getSubtitleLibraryDirectory();
    final expectedRelative = '已解析/RJ42/Disc/song.lrc';
    final savedFile = File('${root.path}/$expectedRelative');
    expect(await savedFile.exists(), isTrue);
    final savedContent = await savedFile.readAsString();
    expect(savedContent, contains('你好'));
    expect(savedContent, isNot(contains('こんにちは')));
    expect(savedContent, isNot(contains('Hello')));

    final records = await SubtitleDatabase.instance.getFilesByWorkId(42);
    final saved =
        records.where((r) => r.relativePath == expectedRelative).toList();
    expect(saved, hasLength(1));
    expect(saved.single.fileName, 'song.lrc');
    expect(saved.single.workId, 42);
    expect(
      LogService.instance.logs.map((e) => e.message).join('\n'),
      contains('生成字幕已保存到字幕库'),
    );

    // 同一曲目再次播放：应直接命中字幕库，不再启动 Gemini/Index 生成。
    mock.submitted.clear();
    final nextTrackChanges = StreamController<AudioTrack?>();
    final nextContainer = ProviderContainer(
      overrides: [
        currentTrackProvider.overrideWith((ref) => nextTrackChanges.stream),
        translationSubtitleServiceProvider.overrideWithValue(mock),
        geminiTranscriptionServiceProvider.overrideWithValue(mock),
      ],
    );
    addTearDown(() async {
      nextContainer.dispose();
      nextTrackChanges.close();
    });
    await _enableGoogleLive(nextContainer);
    nextTrackChanges.add(track);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await nextContainer
        .read(lyricControllerProvider.notifier)
        .loadLyricForTrack(track, const []);
    for (var i = 0;
        i < 300 && nextContainer.read(lyricControllerProvider).lyrics.isEmpty;
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    final reloaded = nextContainer.read(lyricControllerProvider);
    expect(reloaded.lyrics.map((line) => line.text), ['你好', '今天天气真好']);
    expect(mock.submitted, isEmpty);
    expect(
      LogService.instance.logs.map((e) => e.message).join('\n'),
      contains('从字幕库加载'),
    );
  });
}
