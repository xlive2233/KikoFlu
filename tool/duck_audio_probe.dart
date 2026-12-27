// Linux 真实音频输出静音实测探针（duck / setVolume 验证）。
//
// 运行方式（远端，xvfb 下，PulseAudio null-sink 作为默认输出）：
//   xvfb-run -a bash -lc 'source /home/ubuntu/kikoflu-build-env.sh; \
//     cd /home/ubuntu/projects/KikoFlu && flutter run -d linux -t tool/duck_audio_probe.dart'
//
// 探针直接构造真实 [AudioPlayerService]（复用生产代码路径：setVolume /
// updateAudioGain / setDuckVolume / restoreDuckVolume / _applyOutputLevel），
// 底层 just_audio 在 Linux 上走 just_audio_media_kit + media_kit(libmpv)。
// 每个阶段在 PulseAudio null-sink 的 monitor 上用 parec 录音，主控进程用
// ffmpeg 计算 RMS（线性有效值）、峰值与 dBFS，判定 duck 0.0 是否精确静音。
//
// 边界说明：本探针不启动 AudioService（系统通知栏集成），不触碰 dubbing 层；
// 音量链路与生产播放器完全一致。

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/services/audio_player_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/utils/local_file_url.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  JustAudioMediaKit.ensureInitialized();

  // 探针需要初始化本地存储，避免服务读取会话归属键时 LateInitialization。
  await Hive.initFlutter();
  await StorageService.init();

  final artifacts = Directory('/home/ubuntu/kikoflu-artifacts/duck_probe');
  if (!await artifacts.exists()) {
    await artifacts.create(recursive: true);
  }
  final recordDir = Directory('${artifacts.path}/recordings');
  if (!await recordDir.exists()) await recordDir.create(recursive: true);

  final logLines = <String>[];
  void log(String line) {
    stdout.writeln(line);
    logLines.add(line);
  }

  // 1. 生成真实可播放的 440 Hz 正弦波（8 秒，双声道，44.1 kHz）。
  final tempDir = await Directory.systemTemp.createTemp('kikoflu-duck-');
  final sourceWav = File('${tempDir.path}/tone_440.wav');
  final gen = await Process.run('ffmpeg', [
    '-y',
    '-f', 'lavfi',
    '-i', 'sine=frequency=440:duration=8',
    '-ac', '2',
    '-ar', '44100',
    sourceWav.path,
  ]);
  if (gen.exitCode != 0) {
    stderr.writeln('ffmpeg 生成音源失败: ${gen.stderr}');
    exit(1);
  }
  log('SOURCE: ${sourceWav.path}');

  // 2. PulseAudio：确认 null-sink 存在并设为默认输出。
  Future<void> pactl(List<String> args) async {
    final r = await Process.run('pactl', args);
    if (r.exitCode != 0) {
      log('pactl ${args.join(' ')} failed: ${r.stderr}');
    }
  }

  final sinks = await Process.run('pactl', ['list', 'short', 'sinks']);
  log('SINKS:\n${sinks.stdout}');
  final sinkOut = sinks.stdout.toString();
  const nullSink = 'kikoflu_null';
  if (!sinkOut.contains(nullSink)) {
    await pactl([
      'load-module',
      'module-null-sink',
      'sink_name=$nullSink',
      'sink_properties=device.description=KikoFluNull',
    ]);
  }
  await pactl(['set-default-sink', nullSink]);

  // 3. 构造真实服务并加载本地音源。
  final service = AudioPlayerService.instance;
  final track = AudioTrack(
    id: 'probe-1',
    title: '440 Hz probe',
    url: LocalFileUrl.fromPath(sourceWav.path),
  );
  await service.playQueue([track]);
  await Future.delayed(const Duration(milliseconds: 600));

  // 录音助手：从 null-sink monitor 采集一段 PCM-WAV，落盘后用 ffmpeg 统计。
  Future<StageResult> recordStage(
    String name,
    File wavFile,
    Future<void> Function() applyBeforePlay,
  ) async {
    await applyBeforePlay();
    await service.play();
    await Future.delayed(const Duration(milliseconds: 300));

    final recorder = await Process.start('parec', [
      '-d', '$nullSink.monitor',
      '--format=s16le',
      '--rate=44100',
      '--channels=2',
      '--file-format=wav',
      wavFile.path,
    ]);
    await Future.delayed(const Duration(milliseconds: 1800));
    recorder.kill(ProcessSignal.sigterm);
    await recorder.exitCode;

    await service.pause();

    final stats = await _analyzeWav(wavFile.path);
    log('STAGE [$name] rms=${stats.rms.toStringAsFixed(4)} '
        'peak=${stats.peak.toStringAsFixed(4)} '
        'rmsDbfs=${stats.rmsDbfs.toStringAsFixed(2)}dBFS '
        'peakDbfs=${stats.peakDbfs.toStringAsFixed(2)}dBFS');
    return stats;
  }

  final results = <String, StageResult>{};

  // 阶段 A：正常音量（duck=1.0，用户音量 1.0），应有明显声音。
  final aFile = File('${recordDir.path}/stage_a_normal.wav');
  results['A_normal'] = await recordStage('A normal', aFile, () async {
    service.restoreDuckVolume();
    await service.setVolume(1.0);
    await service.flushOutputLevel();
  });

  // 阶段 B：duck 0.0（原声压低 100%），输出应为精确静音。
  final bFile = File('${recordDir.path}/stage_b_duck0.wav');
  results['B_duck0'] = await recordStage('B duck=0.0', bFile, () async {
    service.setDuckVolume(0.0);
    await service.flushOutputLevel();
  });

  // 阶段 C：restoreDuckVolume() 恢复，应重新有声音。
  final cFile = File('${recordDir.path}/stage_c_restore.wav');
  results['C_restore'] = await recordStage('C restore duck', cFile, () async {
    service.restoreDuckVolume();
    await service.flushOutputLevel();
  });

  // 阶段 D：setVolume(0.0)，用户音量静音，应同样静音。
  final dFile = File('${recordDir.path}/stage_d_uservolume0.wav');
  results['D_userVolume0'] = await recordStage('D setVolume=0', dFile, () async {
    service.restoreDuckVolume();
    await service.setVolume(0.0);
    await service.flushOutputLevel();
  });

  // 阶段 E：duck 0.0 叠加 +6 dB 增益（桌面平台增益乘法链），仍须静音。
  final eFile = File('${recordDir.path}/stage_e_duck0_gain.wav');
  results['E_duck0_gain6'] = await recordStage('E duck=0 +6dB', eFile, () async {
    await service.updateAudioGain(6);
    service.setDuckVolume(0.0);
    await service.flushOutputLevel();
  });

  // 判定：B/D/E RMS 接近本底噪声；A/C 应显著高于静音阶段。
  bool silent(StageResult r) =>
      r.rms < 0.02 || r.rmsDbfs < -48; // 线性 RMS 阈值与 dBFS 双判据

  final verdict = <String, bool>{
    'A_normal_has_sound': !silent(results['A_normal']!),
    'B_duck0_silent': silent(results['B_duck0']!),
    'C_restore_has_sound': !silent(results['C_restore']!),
    'D_userVolume0_silent': silent(results['D_userVolume0']!),
    'E_duck0_with_gain_silent': silent(results['E_duck0_gain6']!),
  };

  log('');
  log('==== VERDICT ====');
  verdict.forEach((k, v) => log('${v ? 'PASS' : 'FAIL'} $k'));

  await service.stop();
  await service.dispose();

  final summary = File('${artifacts.path}/probe_summary.txt');
  final buf = StringBuffer()
    ..writeln('KikoFlu Linux duck/volume probe summary')
    ..writeln('time: ${DateTime.now().toIso8601String()}');
  results.forEach((k, r) {
    buf.writeln('$k rms=${r.rms.toStringAsFixed(6)} '
        'peak=${r.peak.toStringAsFixed(6)} '
        'rmsDbfs=${r.rmsDbfs.toStringAsFixed(2)} '
        'peakDbfs=${r.peakDbfs.toStringAsFixed(2)}');
  });
  verdict.forEach((k, v) => buf.writeln('${v ? 'PASS' : 'FAIL'} $k'));
  await summary.writeAsString(buf.toString());

  await File('${artifacts.path}/probe_run.log').writeAsString(logLines.join('\n'));

  final allPass = verdict.values.every((ok) => ok);
  log('OVERALL: ${allPass ? 'PASS' : 'FAIL'}');
  exit(allPass ? 0 : 2);
}

class StageResult {
  StageResult({
    required this.rms,
    required this.peak,
    required this.rmsDbfs,
    required this.peakDbfs,
  });
  final double rms;
  final double peak;
  final double rmsDbfs;
  final double peakDbfs;
}

// 用 ffmpeg astats 解析一段 WAV 的 RMS / Peak（线性 0..1 与 dBFS）。
Future<StageResult> _analyzeWav(String path) async {
  final r = await Process.run('ffmpeg', [
    '-hide_banner',
    '-i', path,
    '-af', 'astats=metadata=1:reset=0',
    '-f', 'null',
    '-',
  ]);
  final text = r.stderr.toString();
  double rms = 0;
  double peak = 0;
  double rmsDbfs = double.negativeInfinity;
  double peakDbfs = double.negativeInfinity;
  for (final line in text.split('\n')) {
    if (line.contains('RMS level dB:')) {
      rmsDbfs = double.tryParse(line.split(':').last.trim()) ?? double.negativeInfinity;
    } else if (line.contains('Peak level dB:')) {
      peakDbfs = double.tryParse(line.split(':').last.trim()) ?? double.negativeInfinity;
    }
  }
  // dBFS -> 线性幅值；RMS 线性 = 10^(db/20)，Peak 同理。
  double lin(double db) => db.isFinite ? math.pow(10, db / 20).toDouble() : 0;
  rms = lin(rmsDbfs);
  peak = lin(peakDbfs);
  return StageResult(
    rms: rms,
    peak: peak,
    rmsDbfs: rmsDbfs,
    peakDbfs: peakDbfs,
  );
}
