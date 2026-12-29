import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/audio_track.dart';
import '../translation_subtitle/translation_subtitle_service.dart';

/// 曲目音频解码为 16 kHz 单声道 PCM16 LE（s16le）字节流的抽象。
///
/// Google Live 转录按 100 ms 分片（3200 字节）实时发送；解码在服务内按分段
/// 串行调用，不在内存保留整曲 PCM。
abstract class TrackAudioDecoder {
  Future<Uint8List> decodePcm16k({
    required AudioTrack track,
    required Map<String, String> headers,
    required int startMs,
    required int endMs,
  });
}

/// Android 走 MethodChannel 原生 MediaExtractor/MediaCodec 解码；
/// 非 Android 平台尝试 ffmpeg CLI，缺少 ffmpeg 或输入不支持时抛出清晰错误。
class ChannelTrackAudioDecoder implements TrackAudioDecoder {
  ChannelTrackAudioDecoder({
    MethodChannel? channel,
    this.ffmpegExecutable = 'ffmpeg',
    this.processRunner = Process.run,
  }) : _channel = channel ?? _defaultChannel;

  static const MethodChannel _defaultChannel = MethodChannel(
    'com.meteor.kikoeruflutter/audio_dubbing',
  );

  final MethodChannel _channel;
  final String ffmpegExecutable;
  final Future<ProcessResult> Function(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    bool runInShell,
    Encoding? stdoutEncoding,
    Encoding? stderrEncoding,
  }) processRunner;

  @override
  Future<Uint8List> decodePcm16k({
    required AudioTrack track,
    required Map<String, String> headers,
    required int startMs,
    required int endMs,
  }) async {
    final url = track.url.trim();
    final remote = url.startsWith('http://') || url.startsWith('https://');
    final localPath = _localPath(track);

    if (remote && localPath == null) {
      if (!Platform.isAndroid) {
        throw const TranslationSubtitleException(
          '音频不可用',
          message: '当前平台不支持远程音频解码，请使用本地文件',
        );
      }
      return _decodeViaChannel(
        url: url,
        path: null,
        headers: headers,
        startMs: startMs,
        endMs: endMs,
      );
    }

    final path = localPath;
    if (path == null) {
      throw const TranslationSubtitleException(
        '音频不可用',
        message: '缺少可解码的音频地址',
      );
    }
    final file = File(path);
    if (!file.existsSync()) {
      throw const TranslationSubtitleException(
        '音频不可用',
        message: '本地音频文件不存在',
      );
    }

    if (Platform.isAndroid) {
      return _decodeViaChannel(
        url: remote ? url : null,
        path: remote ? null : path,
        headers: headers,
        startMs: startMs,
        endMs: endMs,
      );
    }
    return _decodeViaFfmpeg(path, startMs, endMs);
  }

  Future<Uint8List> _decodeViaChannel({
    String? url,
    String? path,
    required Map<String, String> headers,
    required int startMs,
    required int endMs,
  }) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'decodeAudioToPcm16kMono',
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
      throw const TranslationSubtitleException(
        '音频不可用',
        message: '原生解码未返回 PCM 数据',
      );
    } on MissingPluginException {
      throw const TranslationSubtitleException(
        '音频不可用',
        message: '当前平台不支持原生音频解码',
      );
    } on PlatformException catch (error) {
      throw TranslationSubtitleException(
        '音频不可用',
        message: '音频解码失败：${error.message ?? error.code}',
      );
    }
  }

  Future<Uint8List> _decodeViaFfmpeg(String inputPath, int startMs, int endMs) async {
    final arguments = <String>[
      '-y',
      '-ss', (startMs / 1000).toStringAsFixed(3),
      if (endMs > 0) '-to', (endMs / 1000).toStringAsFixed(3),
      '-i', inputPath,
      '-vn',
      '-ac', '1',
      '-ar', '16000',
      '-c:a', 'pcm_s16le',
      '-f', 's16le',
      '-',
    ];
    final ProcessResult result;
    try {
      result = await processRunner(
        ffmpegExecutable,
        arguments,
        stdoutEncoding: null,
      );
    } on ProcessException catch (error) {
      throw TranslationSubtitleException(
        '音频不可用',
        message: '未找到 ffmpeg，无法解码音频（${error.message}）',
      );
    }
    if (result.exitCode != 0) {
      final stderr = result.stderr?.toString() ?? '';
      throw TranslationSubtitleException(
        '音频不可用',
        message: 'ffmpeg 解码失败（退出码 ${result.exitCode}）：$stderr',
      );
    }
    final bytes = result.stdout;
    final data = bytes is List<int>
        ? Uint8List.fromList(bytes)
        : Uint8List.fromList(bytes.toString().codeUnits);
    if (data.isEmpty) {
      throw const TranslationSubtitleException(
        '音频不可用',
        message: 'ffmpeg 未产出有效 PCM 数据',
      );
    }
    return data;
  }

  String? _localPath(AudioTrack track) {
    final url = track.url.trim();
    if (url.startsWith('file://')) {
      final uri = Uri.tryParse(url);
      if (uri != null && uri.isScheme('file')) return uri.toFilePath();
    }
    final source = track.sourcePath?.trim();
    if (source != null && source.isNotEmpty) return source;
    return null;
  }
}

/// 解码实现 Provider；测试可覆盖注入 FakeDecoder。
final trackAudioDecoderProvider = Provider<TrackAudioDecoder>((ref) {
  return ChannelTrackAudioDecoder();
});
