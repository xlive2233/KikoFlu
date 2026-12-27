// 临时 Linux 端到端验证入口（M1 收尾）。
// 运行方式（远端，xvfb 下）：
//   xvfb-run -a bash -lc 'source /home/ubuntu/kikoflu-build-env.sh; \
//     cd /home/ubuntu/projects/KikoFlu && flutter run -d linux -t tool/e2e_linux_check.dart'
//
// 本脚本只使用合成的非私密语音样本；Fish API Key 仅从本机文件读取，
// 不打印、不写入文件、不进入命令行参数或日志。
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_controller.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_player.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_synthesizer.dart';
import 'package:kikoeru_flutter/src/services/dubbing/reference_voice_extractor.dart';
import 'package:kikoeru_flutter/src/services/dubbing/tts_gateway.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/tts_cache_service.dart';

Future<double?> _probeDuration(String path) async {
  final result = await Process.run('ffprobe', [
    '-v', 'error',
    '-show_entries', 'format=duration',
    '-of', 'default=noprint_wrappers=1:nokey=1',
    path,
  ]);
  return double.tryParse(result.stdout.toString().trim());
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  JustAudioMediaKit.ensureInitialized();

  final records = <String, bool>{};
  final lines = <String>[];

  void record(String step, bool passed, [String detail = '']) {
    records[step] = passed;
    lines.add('${passed ? 'PASS' : 'FAIL'} [$step]${detail.isEmpty ? '' : ' — $detail'}');
  }

  Directory? tempDir;
  File? sampleFile;
  String? voiceId;
  File? mp3File;
  var cacheHit = false;
  var secondFromCache = false;
  var playing = false;
  var probePlaying = false;
  final positionSamples = <int>[];
  Duration? position;
  double? sampleDurationSec;
  double? mp3DurationSec;

  try {
    tempDir = await Directory.systemTemp.createTemp('kikoflu-e2e-');

    // 1. ffmpeg flite 生成合成英语语音（非私密样本）。
    const fliteText =
        'Hello everyone this is an end to end test of voice cloning. '
        'The weather is nice today and we verify the reference sample slice. '
        'We continue with another sentence so the recording lasts long enough '
        'for the cloning request to accept this synthetic reference voice.';
    final source = File('${tempDir.path}/source.wav');
    final gen = await Process.run('ffmpeg', [
      '-y',
      '-f', 'lavfi',
      '-i', 'flite=text=$fliteText',
      '-ac', '1',
      '-ar', '44100',
      source.path,
    ]);
    if (gen.exitCode != 0) {
      throw Exception('ffmpeg 生成参考源失败: ${gen.stderr}');
    }

    final lyricLines = [
      LyricLine(
        text: 'Hello everyone this is the first reference sentence',
        startTime: Duration.zero,
        endTime: const Duration(seconds: 7),
      ),
      LyricLine(
        text: 'Second reference sentence for the voice sample slice',
        startTime: const Duration(seconds: 7),
        endTime: const Duration(seconds: 13),
      ),
    ];
    final segments = findReferenceSegments(
      lyricLines,
      minMs: 8000,
      maxMs: 15000,
    );
    if (segments.isEmpty) {
      record('reference-sample', false, 'findReferenceSegments 未返回候选');
    } else {
      final segment = segments.first;
      ProcessResult? ffmpegResult;
      List<String>? ffmpegArgs;
      final extractor = ReferenceVoiceExtractor(
        documentsDirProvider: () async => tempDir!,
        processRunner: (executable, args,
                {workingDirectory, stdoutEncoding}) async {
          ffmpegArgs = List<String>.from(args);
          final result = await Process.run(
            executable,
            args,
            workingDirectory: workingDirectory,
            stdoutEncoding: stdoutEncoding,
          );
          ffmpegResult = result;
          return result;
        },
      );
      final sample = await extractor.extract(
        trackHash: 'e2e',
        lines: lyricLines,
        localAudioPath: source.path,
        startMs: segment.startMs,
        endMs: segment.endMs,
      );
      sampleFile = sample.file;
      final bytes = await sampleFile.readAsBytes();
      final onDiskBytes = await sampleFile.length();
      final riffOk = bytes.length >= 12 &&
          bytes[0] == 0x52 && // R
          bytes[1] == 0x49 && // I
          bytes[2] == 0x46 && // F
          bytes[3] == 0x46 && // F
          bytes[8] == 0x57 && // W
          bytes[9] == 0x41 && // A
          bytes[10] == 0x56 && // V
          bytes[11] == 0x45; // E
      sampleDurationSec = sample.durationMs / 1000.0;
      final ffmpegStderr = ffmpegResult?.stderr?.toString().trim() ?? '';
      record(
        'reference-sample',
        riffOk && onDiskBytes > 10240,
        'duration=${sample.durationMs}ms bytes=${sample.sizeBytes} '
        'onDisk=$onDiskBytes riff=$riffOk ffmpegExit=${ffmpegResult?.exitCode} '
        'args=$ffmpegArgs stderr=${ffmpegStderr.length > 120 ? ffmpegStderr.substring(0, 120) : ffmpegStderr}',
      );
    }

    // 2. 读取本机保存的 Fish API Key（不打印内容）。
    var apiKey = '';
    final keyFile = File('/home/ubuntu/.config/kikoflu/fish_api_key');
    if (await keyFile.exists()) {
      apiKey = (await keyFile.readAsString()).trim();
    }
    record(
      'key-loaded',
      apiKey.isNotEmpty,
      apiKey.isEmpty ? 'key 文件缺失或为空' : 'key 已读取（脱敏）',
    );

    final config = TtsProviderConfig(
      id: 'e2e-fish',
      name: 'Fish Audio E2E',
      protocol: TtsProtocolType.fishAudio,
      baseUrl: 'https://api.fish.audio',
      model: 's3-pro-free',
      apiKey: apiKey,
    );
    final gateway = TtsGateway();

    // 2.5 控制器状态分支与 duck=0.0 检查（本地状态，不发网络请求）。
    final controllerPlayer = DubbingPlayer();
    final e2eDuckValues = <double>[];
    var controllerRestoreCalls = 0;
    final controller = DubbingController(
      player: controllerPlayer,
      duckOriginalVolume: e2eDuckValues.add,
      restoreOriginalVolume: () => controllerRestoreCalls++,
    );
    final controllerLine = LyricLine(
      text: '中文配音控制器状态检查句',
      startTime: Duration.zero,
      endTime: const Duration(seconds: 5),
    );
    final emptyKeyConfig = config.copyWith(apiKey: '');
    controller.updateSettings(
      TtsSettings(
        dubbingEnabled: true,
        activeProviderId: config.id,
        providers: [emptyKeyConfig],
        duckVolume: 0.0,
      ),
      remoteVoiceId: voiceId,
    );
    controller.onLyricsChanged([controllerLine], null, true);
    record(
      'controller-missing-key',
      controller.blockReason == DubbingBlockReason.missingApiKey,
      'reason=${controller.blockReason} message=${controller.blockMessage}',
    );

    controller.updateSettings(
      TtsSettings(
        dubbingEnabled: true,
        activeProviderId: config.id,
        providers: [config],
        duckVolume: 0.0,
      ),
    );
    controller.applyProfiles(const <TtsVoiceProfile>[]);
    controller.onLyricsChanged([controllerLine], null, true);
    record(
      'controller-missing-voice',
      controller.blockReason == DubbingBlockReason.missingVoice,
      'reason=${controller.blockReason} message=${controller.blockMessage}',
    );

    controller.onLyricsChanged(const [], null, true);
    record(
      'controller-missing-lyrics',
      controller.blockReason == DubbingBlockReason.missingLyrics,
      'reason=${controller.blockReason} message=${controller.blockMessage}',
    );

    const localVoiceId = 'e2e-local-voice';
    controller.updateSettings(
      TtsSettings(
        dubbingEnabled: true,
        activeProviderId: config.id,
        providers: [config],
        duckVolume: 0.0,
      ),
      remoteVoiceId: localVoiceId,
    );
    controller.applyProfiles([
      TtsVoiceProfile(
        id: 'e2e-profile',
        providerId: config.id,
        remoteVoiceId: localVoiceId,
        name: 'E2E 合成音色',
        createdAt: DateTime.now(),
        isDefault: true,
      ),
    ]);
    controller.onLyricsChanged([controllerLine], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    record(
      'controller-duck-zero',
      e2eDuckValues.contains(0.0),
      'status=${controller.status} reason=${controller.blockReason} '
      'message=${controller.blockMessage} duckValues=$e2eDuckValues '
      'restoreCalls=$controllerRestoreCalls',
    );
    await controllerPlayer.dispose();

    // 3. 真实克隆音色。
    if (sampleFile != null && apiKey.isNotEmpty) {
      try {
        final clone = await gateway.cloneVoice(
          config: config,
          samplePath: sampleFile.path,
          title: 'KikoFlu E2E 合成音色',
        );
        voiceId = clone.remoteVoiceId;
        final tail = voiceId.length <= 4
            ? voiceId
            : voiceId.substring(voiceId.length - 4);
        record('voice-clone', true, 'voiceId=...$tail len=${voiceId.length}');
      } on TtsException catch (e) {
        record(
          'voice-clone',
          false,
          'status=${e.statusCode} message=${e.message} provider=${e.providerMessage}',
        );
      } on DioException catch (e) {
        final raw = e.response?.data;
        final body = raw is List<int>
            ? String.fromCharCodes(raw)
            : raw?.toString();
        record(
          'voice-clone',
          false,
          'status=${e.response?.statusCode} type=${e.type} '
          'body=${body == null ? '' : body.substring(0, body.length > 200 ? 200 : body.length)}',
        );
      } catch (e) {
        record('voice-clone', false, '$e');
      }
    } else {
      record('voice-clone', false, '缺少样本文件或 API Key，跳过克隆');
    }

    // 4. 真实合成 + 缓存命中校验（临时缓存目录，不污染用户数据）。
    if (voiceId != null) {
      final cacheDir =
          await Directory.systemTemp.createTemp('kikoflu-e2e-cache-');
      final cache = TtsCacheService(dirProvider: () async => cacheDir);
      final synthesizer = DubbingSynthesizer(gateway: gateway, cache: cache);
      const synthText =
          '大家好，这是 KikoFlu 中文配音的端到端测试。'
          '今天是十二月二十七日，天气不错。';
      try {
        mp3File = await synthesizer.synthesizeToFile(
          config: config,
          remoteVoiceId: voiceId,
          text: synthText,
        );
        final size = await mp3File.length();
        mp3DurationSec = await _probeDuration(mp3File.path);
        final cached = await synthesizer.cachedFile(
          config: config,
          remoteVoiceId: voiceId,
          text: synthText,
        );
        cacheHit = cached != null && cached.path == mp3File.path;
        final second = await synthesizer.synthesizeToFile(
          config: config,
          remoteVoiceId: voiceId,
          text: synthText,
        );
        secondFromCache = second.path == mp3File.path;
        record(
          'synthesize',
          mp3File.existsSync() &&
              size > 5120 &&
              (mp3DurationSec ?? 0) > 1,
          'bytes=$size duration=${mp3DurationSec}s cacheHit=$cacheHit '
          'secondFromCache=$secondFromCache',
        );
      } catch (e) {
        record('synthesize', false, '$e');
      }
    } else {
      record('synthesize', false, '未取得 remoteVoiceId，跳过合成');
    }

    // 5. 真实播放（just_audio / media_kit），多次采样位置确认持续推进。
    if (mp3File != null) {
      final player = DubbingPlayer();
      // DubbingPlayer 不暴露 position；临时另建 just_audio 实例读取位置推进。
      final probe = AudioPlayer();
      try {
        await player.playFile(mp3File, volume: 1.0);
        await probe.setFilePath(mp3File.path);
        var latestProbePosition = Duration.zero;
        final positionSub = probe.positionStream.listen((p) {
          latestProbePosition = p;
        });
        await probe.play();
        positionSamples.clear();
        for (var i = 0; i < 10; i++) {
          await Future.delayed(const Duration(milliseconds: 500));
          final sample = probe.position.inMilliseconds;
          latestProbePosition = probe.position;
          positionSamples.add(sample);
        }
        playing = await player.playing;
        probePlaying = probe.playing;
        position = Duration(
          milliseconds: positionSamples.reduce(math.max),
        );
        final probeDuration = probe.duration;
        record(
          'playback',
          playing &&
              probePlaying &&
              position.inMilliseconds > 0 &&
              latestProbePosition.inMilliseconds > 0,
          'mainPlaying=$playing probePlaying=$probePlaying '
          'position=${position.inMilliseconds}ms latest=${latestProbePosition.inMilliseconds}ms '
          'duration=${probeDuration?.inMilliseconds ?? -1}ms '
          'processingState=${probe.processingState.name} '
          'samples=$positionSamples',
        );
        await positionSub.cancel();
      } catch (e) {
        record('playback', false, '$e');
      } finally {
        await probe.dispose();
        await player.stop();
        await player.dispose();
      }
    } else {
      record('playback', false, '无合成音频文件，跳过播放');
    }
  } catch (e, st) {
    record('setup', false, '$e\n$st');
  }

  stdout.writeln('----- KikoFlu E2E 明细 -----');
  for (final line in lines) {
    stdout.writeln(line);
  }
  stdout.writeln('sampleDurationSec=$sampleDurationSec '
      'mp3DurationSec=$mp3DurationSec cacheHit=$cacheHit '
      'secondFromCache=$secondFromCache playing=$playing '
      'probePlaying=$probePlaying '
      'positionMs=${position?.inMilliseconds ?? 0} '
      'positionSamples=$positionSamples');

  final allPass = records.values.every((passed) => passed);
  stdout.writeln('E2E_RESULT: ${allPass ? 'PASS' : 'FAIL'}');
  exit(allPass ? 0 : 1);
}
