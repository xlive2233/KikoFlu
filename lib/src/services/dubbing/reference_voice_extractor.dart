import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/lyric/lyric_line.dart';

/// 参考音选段结果（纯字幕启发式，不依赖能量分析）。
class ReferenceVoiceSegment {
  const ReferenceVoiceSegment({
    required this.startMs,
    required this.endMs,
    required this.texts,
  });

  /// 段首时间（毫秒，取自首行 startTime）。
  final int startMs;

  /// 段尾时间（毫秒，取自末行 endTime）。
  final int endMs;

  /// 段内各行文本（按时间顺序）。
  final List<String> texts;

  int get durationMs => endMs - startMs;
}

/// 参考音样本落盘结果。
class ReferenceSampleResult {
  const ReferenceSampleResult({
    required this.file,
    required this.sizeBytes,
    required this.durationMs,
    required this.sampleHash,
  });

  final File file;
  final int sizeBytes;
  final int durationMs;
  final String sampleHash;
}

/// 文件选择器选中的本地音频样本。
class FilePickerSample {
  const FilePickerSample({
    required this.file,
    required this.sizeBytes,
    required this.fileName,
  });

  final File file;
  final int sizeBytes;
  final String fileName;
}

/// 原生切片能力不可用（平台未注册插件、非 Android、解码失败等）时抛出。
/// UI 捕获后回退为「选择本地音频文件」流程。
class ReferenceExtractionUnsupportedException implements Exception {
  ReferenceExtractionUnsupportedException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 判断字幕行是否为有效配音 / 选段文本：
/// 过滤空行、占位行 `♪ - ♪` 与纯标点 / 符号行。
bool isValidLyricText(String raw) {
  final text = raw.trim();
  if (text.isEmpty || text == '♪ - ♪') return false;
  // 去掉空白、标点与符号后，若仍剩字母 / 数字 / 汉字，则视为有效文本。
  final meaningful = text.replaceAll(
    RegExp(r'[\s\p{P}\p{S}]', unicode: true),
    '',
  );
  return meaningful.isNotEmpty;
}

/// 从字幕行中选出时长接近 [targetMs]（默认 10 秒）的连续片段候选。
///
/// 规则（方案 §4 / 调研报告 §7.3）：
/// 1. 过滤空行、占位行、纯标点行；
/// 2. 段内不得跨行尾到下一行开头 >1 秒的间隙；
/// 3. 候选时长落在 [minMs, maxMs] 区间；
/// 4. 多候选按「时长最接近目标 > 行数完整」打分，返回最优在前。
List<ReferenceVoiceSegment> findReferenceSegments(
  List<LyricLine> lines, {
  int targetMs = 10000,
  int minMs = 8000,
  int maxMs = 15000,
}) {
  final validIndexes = <int>[];
  for (var i = 0; i < lines.length; i++) {
    if (isValidLyricText(lines[i].text)) validIndexes.add(i);
  }

  // 按 ≤1 秒间隙把有效行分组为连续片段。
  final runs = <List<int>>[];
  List<int>? currentRun;
  for (final idx in validIndexes) {
    if (currentRun == null) {
      currentRun = [idx];
      runs.add(currentRun);
      continue;
    }
    final prevIdx = currentRun.last;
    final gap = lines[idx].startTime - lines[prevIdx].endTime;
    if (gap <= const Duration(seconds: 1)) {
      currentRun.add(idx);
    } else {
      currentRun = [idx];
      runs.add(currentRun);
    }
  }

  final segments = <ReferenceVoiceSegment>[];
  for (final run in runs) {
    for (var a = 0; a < run.length; a++) {
      var b = a;
      while (b < run.length) {
        final startMs = lines[run[a]].startTime.inMilliseconds;
        final endMs = lines[run[b]].endTime.inMilliseconds;
        final durationMs = endMs - startMs;
        if (durationMs >= minMs) {
          segments.add(
            ReferenceVoiceSegment(
              startMs: startMs,
              endMs: endMs,
              texts: [
                for (var j = a; j <= b; j++) lines[run[j]].text.trim(),
              ],
            ),
          );
        }
        if (durationMs >= maxMs) break;
        b++;
      }
    }
  }

  double score(ReferenceVoiceSegment segment) {
    final closeness = (segment.durationMs - targetMs).abs().toDouble();
    // 行数完整度作为次级加分，避免只取到半句话。
    final lineBonus = segment.texts.length.toDouble() * 0.5;
    return lineBonus - closeness;
  }

  segments.sort((x, y) => score(y).compareTo(score(x)));
  return segments;
}

/// 进程执行器签名：默认走 `Process.run`，测试可注入假执行器避免依赖本机 ffmpeg。
typedef ProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Encoding? stdoutEncoding,
});

/// 参考音抽取：字幕选段 + 平台切片（Android 原生通道 / Linux ffmpeg CLI）+ 样本落盘。
///
/// 纯选段逻辑 [findReferenceSegments] 为共享 Dart 层，不依赖任何平台实现。
class ReferenceVoiceExtractor {
  ReferenceVoiceExtractor({
    MethodChannel? channel,
    Future<Directory> Function()? documentsDirProvider,
    ProcessRunner? processRunner,
    String? ffmpegExecutable,
  })  : _channel = channel ?? _defaultChannel,
        _documentsDirProvider = documentsDirProvider ?? getApplicationDocumentsDirectory,
        _processRunner = processRunner ?? _defaultProcessRunner,
        _ffmpegExecutable = ffmpegExecutable ?? 'ffmpeg';

  static Future<ProcessResult> _defaultProcessRunner(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Encoding? stdoutEncoding,
  }) =>
      Process.run(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        stdoutEncoding: stdoutEncoding,
      );

  static const MethodChannel _defaultChannel = MethodChannel(
    'com.meteor.kikoeruflutter/audio_dubbing',
  );

  final MethodChannel _channel;
  final Future<Directory> Function() _documentsDirProvider;
  final ProcessRunner _processRunner;
  final String _ffmpegExecutable;

  /// 切片允许的最大样本体积：30MB。
  static const int maxSampleSizeBytes = 30 * 1024 * 1024;

  /// 把本地音频 [localAudioPath] 的 [startMs]–[endMs] 区间切片为 16bit PCM
  /// RIFF WAV，写入 documents/voice_samples。
  ///
  /// - Android：走 MethodChannel `sliceAudioToWav`（原生 MediaExtractor/MediaCodec）；
  /// - Linux：走 ffmpeg CLI 回退（just_audio 在 Linux 经 media_kit 复用，切片无原生插件）；
  /// - 其他平台：抛出中文提示，UI 回退「选择本地音频」手动挑选。
  Future<ReferenceSampleResult> extract({
    required String trackHash,
    required List<LyricLine> lines,
    String? localAudioPath,
    required int startMs,
    required int endMs,
  }) async {
    final path = localAudioPath?.trim();
    if (path == null || path.isEmpty) {
      throw ReferenceExtractionUnsupportedException(
        '当前曲目没有本地音频文件，请先下载或等待缓存完成后重试',
      );
    }

    final hashInput = utf8.encode('$trackHash-$startMs-$endMs');
    final sampleHash = sha256.convert(hashInput).toString();

    final documentsDir = await _documentsDirProvider();
    final sampleDir = Directory(p.join(documentsDir.path, 'voice_samples'));
    await sampleDir.create(recursive: true);
    final sampleFile = File(p.join(sampleDir.path, '$sampleHash.wav'));

    final Uint8List wavBytes;
    if (Platform.isAndroid) {
      wavBytes = await _sliceViaChannel(path, startMs, endMs);
    } else if (Platform.isLinux) {
      wavBytes = await _sliceViaFfmpeg(path, startMs, endMs);
    } else {
      throw ReferenceExtractionUnsupportedException(
        '当前平台不支持音频切片，请改用本地音频文件作为参考音',
      );
    }

    await sampleFile.writeAsBytes(wavBytes, flush: true);

    return ReferenceSampleResult(
      file: sampleFile,
      sizeBytes: wavBytes.length,
      durationMs: endMs - startMs,
      sampleHash: sampleHash,
    );
  }

  /// 抽取 24kHz 单声道 Float32 PCM（little-endian 字节格式），供 Pokka Mini
  /// 自动克隆使用；不落盘，调用方直接拿到样本数组。
  ///
  /// - Android：走 MethodChannel `sliceAudioToPcm24k`（原生解码、静音裁剪）；
  /// - Linux：走 ffmpeg CLI 回退（`-ac 1 -ar 24000 -f f32le -`）。
  Future<Float32List> extractPcm24k({
    required String localAudioPath,
    required int startMs,
    required int endMs,
  }) async {
    final path = localAudioPath.trim();
    if (path.isEmpty) {
      throw ReferenceExtractionUnsupportedException('当前曲目没有本地音频文件');
    }
    if (endMs <= startMs) {
      throw ReferenceExtractionUnsupportedException('参考音切片区间无效');
    }
    final Uint8List bytes;
    if (Platform.isAndroid) {
      bytes = await _slicePcmViaChannel(path: path, startMs: startMs, endMs: endMs);
    } else if (Platform.isLinux) {
      bytes = await _slicePcmViaFfmpeg(path, startMs, endMs);
    } else {
      throw ReferenceExtractionUnsupportedException(
        '当前平台不支持端内配音切片，请改用 Android 版',
      );
    }
    return _decodePcm24k(bytes);
  }

  /// 直接从远程音频 URL 截取目标区间：Android 原生层把 URL 交给 MediaExtractor
  /// 按需读取 HTTP Range，只取参考音附近的数据，不等待整首音频下载完成。
  Future<Float32List> extractPcm24kRemote({
    required String url,
    Map<String, String> headers = const <String, String>{},
    required int startMs,
    required int endMs,
  }) async {
    final remote = url.trim();
    if (remote.isEmpty) {
      throw ReferenceExtractionUnsupportedException('当前曲目没有可用的音频地址');
    }
    if (endMs <= startMs) {
      throw ReferenceExtractionUnsupportedException('参考音切片区间无效');
    }
    final Uint8List bytes;
    if (Platform.isAndroid) {
      bytes = await _slicePcmViaChannel(
        url: remote,
        headers: headers,
        startMs: startMs,
        endMs: endMs,
      );
    } else if (Platform.isLinux) {
      bytes = await _slicePcmViaFfmpeg(remote, startMs, endMs);
    } else {
      throw ReferenceExtractionUnsupportedException(
        '当前平台不支持端内配音切片，请改用 Android 版',
      );
    }
    return _decodePcm24k(bytes);
  }

  Float32List _decodePcm24k(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length % 4 != 0) {
      throw ReferenceExtractionUnsupportedException('参考音切片未产出有效 PCM 数据');
    }
    final data = ByteData.sublistView(bytes);
    final samples = Float32List(bytes.length ~/ 4);
    for (var i = 0; i < samples.length; i++) {
      samples[i] = data.getFloat32(i * 4, Endian.little);
    }
    return samples;
  }

  Future<Uint8List> _slicePcmViaChannel({
    String? path,
    String? url,
    Map<String, String> headers = const <String, String>{},
    required int startMs,
    required int endMs,
  }) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'sliceAudioToPcm24k',
        <String, Object?>{
          if (path != null) 'path': path,
          if (url != null) 'url': url,
          if (url != null) 'headers': headers,
          'startMs': startMs,
          'endMs': endMs,
        },
      );
      if (raw is ByteData) {
        return raw.buffer.asUint8List(raw.offsetInBytes, raw.lengthInBytes);
      }
      if (raw is Uint8List) return raw;
      if (raw is List<int>) return Uint8List.fromList(raw);
      throw ReferenceExtractionUnsupportedException('原生切片未返回 PCM 数据');
    } on MissingPluginException {
      throw ReferenceExtractionUnsupportedException('当前平台不支持原生音频切片');
    } on PlatformException catch (error) {
      throw ReferenceExtractionUnsupportedException(
        '参考音切片失败：${error.message ?? error.code}',
      );
    }
  }

  Future<Uint8List> _slicePcmViaFfmpeg(
    String inputPath,
    int startMs,
    int endMs,
  ) async {
    final startSec = (startMs / 1000).toStringAsFixed(3);
    final endSec = (endMs / 1000).toStringAsFixed(3);
    final arguments = <String>[
      '-y',
      '-i', inputPath,
      '-ss', startSec,
      '-to', endSec,
      '-ac', '1',
      '-ar', '24000',
      '-c:a', 'pcm_f32le',
      '-f', 'f32le',
      '-',
    ];
    final ProcessResult result;
    try {
      result = await _processRunner(
        _ffmpegExecutable,
        arguments,
        stdoutEncoding: null,
      );
    } on ProcessException catch (error) {
      throw ReferenceExtractionUnsupportedException(
        '未找到 ffmpeg，无法在本机切片参考音（${error.message}）',
      );
    }
    if (result.exitCode != 0) {
      final stderr = result.stderr?.toString() ?? '';
      throw ReferenceExtractionUnsupportedException(
        'ffmpeg 切片失败（退出码 ${result.exitCode}）：$stderr',
      );
    }
    final raw = result.stdout;
    final bytes = raw is List<int>
        ? Uint8List.fromList(raw)
        : Uint8List.fromList(raw.toString().codeUnits);
    if (bytes.length < 4) {
      throw ReferenceExtractionUnsupportedException('ffmpeg 未产出有效 PCM 数据');
    }
    return bytes;
  }

  /// Android 原生通道切片。
  Future<Uint8List> _sliceViaChannel(
    String path,
    int startMs,
    int endMs,
  ) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'sliceAudioToWav',
        <String, Object?>{
          'path': path,
          'startMs': startMs,
          'endMs': endMs,
        },
      );
      if (raw is ByteData) {
        return raw.buffer.asUint8List(
          raw.offsetInBytes,
          raw.lengthInBytes,
        );
      }
      if (raw is Uint8List) {
        return raw;
      }
      throw ReferenceExtractionUnsupportedException(
        '原生切片未返回音频数据',
      );
    } on MissingPluginException {
      throw ReferenceExtractionUnsupportedException(
        '当前平台不支持原生音频切片，请改用本地音频文件作为参考音',
      );
    } on PlatformException catch (error) {
      throw ReferenceExtractionUnsupportedException(
        '音频切片失败：${error.message ?? error.code}',
      );
    }
  }

  /// Linux ffmpeg CLI 回退：解码指定区间为 16bit PCM WAV，输出到进程标准输出，
  /// 避免先落盘再回读时的文件可见性竞争；样本字节由 [extract] 统一写入样本目录。
  Future<Uint8List> _sliceViaFfmpeg(
    String inputPath,
    int startMs,
    int endMs,
  ) async {
    final startSec = (startMs / 1000).toStringAsFixed(3);
    final endSec = (endMs / 1000).toStringAsFixed(3);
    final arguments = <String>[
      '-y',
      '-i', inputPath,
      '-ss', startSec,
      '-to', endSec,
      '-ac', '2',
      '-ar', '44100',
      '-c:a', 'pcm_s16le',
      '-f', 'wav',
      '-',
    ];

    final ProcessResult result;
    try {
      result = await _processRunner(
        _ffmpegExecutable,
        arguments,
        stdoutEncoding: null,
      );
    } on ProcessException catch (error) {
      throw ReferenceExtractionUnsupportedException(
        '未找到 ffmpeg，无法在本机切片参考音，请改用「选择本地音频」手动挑选（${error.message}）',
      );
    }

    if (result.exitCode != 0) {
      final stderr = result.stderr?.toString() ?? '';
      throw ReferenceExtractionUnsupportedException(
        'ffmpeg 切片失败（退出码 ${result.exitCode}），请改用「选择本地音频」手动挑选；$stderr',
      );
    }

    final raw = result.stdout;
    final bytes = raw is List<int>
        ? Uint8List.fromList(raw)
        : Uint8List.fromList(raw.toString().codeUnits);
    if (bytes.length < 12) {
      throw ReferenceExtractionUnsupportedException(
        'ffmpeg 切片未产出有效 WAV 数据，请改用「选择本地音频」手动挑选',
      );
    }
    return bytes;
  }

  /// 通过文件选择器读取用户自选的本地音频作为参考音。
  /// 仅校验体积（≤30MB）；时长建议 10–30 秒，超长由用户自行处理。
  Future<FilePickerSample?> pickLocalAudioFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.audio,
      withData: true,
    );
    if (result == null || result.files.isEmpty) return null;

    final picked = result.files.first;
    final path = picked.path;
    if (path == null) {
      throw ReferenceExtractionUnsupportedException('无法读取所选音频文件路径');
    }
    final file = File(path);
    final sizeBytes = await file.length();
    if (sizeBytes > maxSampleSizeBytes) {
      throw ReferenceExtractionUnsupportedException(
        '参考音文件超过 30MB，请选择 10–30 秒的音频片段',
      );
    }
    return FilePickerSample(
      file: file,
      sizeBytes: sizeBytes,
      fileName: picked.name,
    );
  }
}
