import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';
import '../../providers/transcription_subtitle_settings_provider.dart';
import '../log_service.dart';
import 'gemini_live_socket.dart';
import 'index_translate_service.dart';
import 'track_audio_decoder.dart';
import '../translation_subtitle/translation_subtitle_service.dart';

/// 单条话轮（语句）在一段音频内的归集结果。
class _Utterance {
  _Utterance({
    required this.startMs,
    required this.text,
    this.endMs,
  });

  int startMs;
  int? endMs;
  String text;
}

/// Gemini Live BidiGenerateContent 纯音频转录服务：只产出原语言字幕，
/// 不调用翻译、不调用朗读/TTS。
class GeminiLiveTranscriptionService implements TranslationSubtitleServiceBase {
  GeminiLiveTranscriptionService({
    required this.socketFactory,
    required this.decoder,
    this.translator,
    this.segmentDuration = const Duration(minutes: 5),
    this.chunkBytes = 3200,
    this.chunkInterval = const Duration(milliseconds: 100),
    this.tailWait = const Duration(seconds: 45),
    this.setupTimeout = const Duration(seconds: 15),
  });

  final GeminiLiveSocketFactory socketFactory;
  final TrackAudioDecoder decoder;
  final SubtitleTextTranslator? translator;
  final Duration segmentDuration;
  final int chunkBytes;
  final Duration chunkInterval;
  final Duration tailWait;
  final Duration setupTimeout;

  static const String _endpointHost =
      'wss://generativelanguage.googleapis.com/ws/'
      'google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent';

  final LogService _log = LogService.instance;

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
  }) async {
    bool stillAlive() => isAlive == null || isAlive();

    final apiKey = settings.googleApiKey.trim();
    final model = settings.googleModel;
    if (apiKey.isEmpty) {
      throw const TranslationSubtitleException('认证失败', message: '未填写 Google API Key');
    }
    if (!kGoogleTranscriptionModels.contains(model)) {
      throw const TranslationSubtitleException('配置不完整', message: '未选择有效的转录模型');
    }

    final totalMs = track.duration?.inMilliseconds ?? 0;
    final utterances = <_Utterance>[];
    var startMs = 0;

    while (true) {
      if (!stillAlive()) return null;
      final segmentMs = segmentDuration.inMilliseconds;
      final endMs = segmentMs > 0 ? startMs + segmentMs : 0;

      final Uint8List pcm;
      try {
        pcm = await decoder.decodePcm16k(
          track: track,
          headers: sourceHeaders,
          startMs: startMs,
          endMs: endMs,
        );
      } on TranslationSubtitleException {
        rethrow;
      } catch (error) {
        throw TranslationSubtitleException('音频不可用', message: _clean(error));
      }
      if (pcm.isEmpty) break;

      final decodedMs = pcm.length ~/ 32; // 16 kHz / mono / s16 → 32 字节/ms
      _log.captureOutput(
          '[GeminiLive] 解码 PCM: bytes=${pcm.length}, ms=$decodedMs, segmentStartMs=$startMs');
      final segmentUtterances = await _transcribeSegment(
        pcm: pcm,
        startMs: startMs,
        settings: settings,
        apiKey: apiKey,
        model: model,
        isAlive: stillAlive,
      );
      _log.captureOutput(
          '[GeminiLive] 分段听写完成: segmentStartMs=$startMs, 话轮数=${segmentUtterances.length}');
      for (final u in segmentUtterances) {
        utterances.add(_Utterance(
          startMs: startMs + u.startMs,
          endMs: u.endMs == null ? null : startMs + u.endMs!,
          text: u.text,
        ));
      }
      startMs += decodedMs;
      final expectedMs = segmentMs > 0 ? segmentMs : decodedMs;
      final reachedEnd =
          decodedMs < expectedMs - 200 || (totalMs > 0 && startMs >= totalMs);
      if (reachedEnd) break;
    }

    final valid = utterances
        .where((u) => _isValidText(u.text))
        .map((u) => LyricLine(
              startTime: Duration(milliseconds: u.startMs),
              endTime: Duration(milliseconds: u.endMs ?? u.startMs),
              text: _cleanText(u.text),
            ))
        .toList();
    valid.sort((a, b) => a.startTime.compareTo(b.startTime));
    _normalizeTimes(valid);

    _log.captureOutput('[GeminiLive] 最终文本条数=${valid.length}');
    if (valid.isEmpty) {
      throw const TranslationSubtitleException(
        '解析失败',
        message: '未识别到有效语音内容',
      );
    }

    final translated = await _translateLines(valid, stillAlive);
    if (translated == null) return null;

    final zhLines = <LyricLine>[];
    for (var i = 0; i < valid.length; i++) {
      final text = _cleanText(translated[i]);
      if (!_isValidText(text)) {
        throw const TranslationSubtitleException('翻译失败', message: '翻译服务返回空译文');
      }
      zhLines.add(LyricLine(
        startTime: valid[i].startTime,
        endTime: valid[i].endTime,
        text: text,
      ));
    }
    _normalizeTimes(zhLines);

    final content = _buildLrc(zhLines);
    final fileName = _buildFileName(track);
    return GeneratedSubtitle(
      content: content,
      fileName: fileName,
      lines: zhLines,
      transcriptionOnly: true,
    );
  }

  /// 听写完成后在 App 内调用 Index-Translate 翻译为中文；保持原话轮时间轴。
  Future<List<String>?> _translateLines(
    List<LyricLine> lines,
    bool Function() isAlive,
  ) async {
    final translator = this.translator ?? IndexTranslateService();
    try {
      final translated = await translator.translateLines(
        lines.map((line) => line.text).toList(growable: false),
        isAlive: isAlive,
      );
      if (!isAlive()) return null;
      if (translated.length != lines.length) {
        throw TranslationSubtitleException('翻译失败', message: '译文行数与听写话轮不一致');
      }
      return translated;
    } on TranslationSubtitleException {
      if (!isAlive()) return null;
      rethrow;
    } catch (error) {
      if (!isAlive()) return null;
      throw TranslationSubtitleException('翻译失败', message: _clean(error));
    }
  }

  Future<List<_Utterance>> _transcribeSegment({
    required Uint8List pcm,
    required int startMs,
    required TranscriptionSubtitleSettings settings,
    required String apiKey,
    required String model,
    required bool Function() isAlive,
  }) async {
    final socket = await _connect(apiKey);
    final setupCompleter = Completer<void>();
    final endCompleter = Completer<void>();
    final utterances = <_Utterance>[];
    final buffer = StringBuffer();
    final fallbackBuffer = StringBuffer();
    int? utteranceStartMs;
    int? utteranceEndMs;
    var lastUtteranceEndMs = 0;
    var setupDone = false;
    var audioEnded = false;
    var sawFinalInputAfterEnd = false;
    var receivedMessageCount = 0;
    Object? segmentError;
    Timer? finalSettleTimer;

    late final StreamSubscription<dynamic> sub;

    void finalizeCurrent({int? endMs}) {
      final inputText = buffer.toString().trim();
      final fallbackText = fallbackBuffer.toString().trim();
      final text = _isValidText(inputText)
          ? inputText
          : (_isValidText(fallbackText) ? fallbackText : '');
      final start = utteranceStartMs ?? lastUtteranceEndMs;
      final resolvedEnd = endMs ?? utteranceEndMs;
      if (_isValidText(text)) {
        utterances.add(_Utterance(
          startMs: start,
          endMs: resolvedEnd,
          text: text,
        ));
        lastUtteranceEndMs = resolvedEnd ?? start;
      }
      buffer.clear();
      fallbackBuffer.clear();
      utteranceStartMs = null;
      utteranceEndMs = null;
    }

    void completeEnd(String signal) {
      if (!audioEnded || endCompleter.isCompleted) return;
      _log.captureOutput('[GeminiLive] 收尾信号: $signal, 已收消息=$receivedMessageCount');
      endCompleter.complete();
    }

    void failSegment(TranslationSubtitleException error) {
      segmentError ??= error;
      if (!setupCompleter.isCompleted) setupCompleter.completeError(error);
      if (!endCompleter.isCompleted) endCompleter.complete();
    }

    sub = socket.messages.listen((raw) {
      if (!isAlive()) {
        if (!endCompleter.isCompleted) endCompleter.complete();
        return;
      }
      Map<String, dynamic>? msg;
      try {
        if (raw is String) {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) msg = decoded;
        }
      } catch (_) {
        _log.captureOutput('[GeminiLive] recv 非 JSON 消息，已忽略: len=${raw.toString().length}');
        return;
      }
      if (msg == null) return;
      receivedMessageCount++;
      _log.captureOutput('[GeminiLive] recv ${_describeMessage(msg)}');

      final error = msg['error'];
      if (error is Map<String, dynamic>) {
        failSegment(_mapError(error));
        return;
      }

      if (msg['setupComplete'] != null) {
        setupDone = true;
        _log.captureOutput('[GeminiLive] setupComplete');
        if (!setupCompleter.isCompleted) setupCompleter.complete();
        return;
      }

      final voice = msg['voiceActivity'];
      if (voice is Map<String, dynamic>) {
        final type = voice['type']?.toString() ?? '';
        final offsetMs = _parseOffset(voice['audioOffset']?.toString());
        if (type == 'ACTIVITY_START') {
          if (utteranceStartMs != null || buffer.isNotEmpty || fallbackBuffer.isNotEmpty) {
            finalizeCurrent();
          }
          utteranceStartMs = offsetMs;
        } else if (type == 'ACTIVITY_END') {
          utteranceEndMs = offsetMs;
          // 不在这里立刻收尾：最终 inputTranscription/turnComplete 可能稍后才到。
        }
      }

      final sc = msg['serverContent'];
      if (sc is Map<String, dynamic>) {
        final interim = sc['interimInputTranscription'];
        if (interim is Map<String, dynamic>) {
          final text = interim['text']?.toString() ?? '';
          if (text.isNotEmpty) _merge(buffer, text);
        }
        final finalTx = sc['inputTranscription'];
        if (finalTx is Map<String, dynamic>) {
          final text = finalTx['text']?.toString() ?? '';
          if (text.isNotEmpty) {
            buffer.clear();
            buffer.write(text);
            if (audioEnded) {
              sawFinalInputAfterEnd = true;
              // 最终 inputTranscription 后通常紧跟 turnComplete/close；短暂等待避免过早截断时间轴。
              finalSettleTimer?.cancel();
              finalSettleTimer = Timer(const Duration(milliseconds: 250), () {
                completeEnd('inputTranscription');
              });
            }
          }
        }
        final outputTx = sc['outputTranscription'];
        if (outputTx is Map<String, dynamic>) {
          final text = outputTx['text']?.toString() ?? '';
          if (text.isNotEmpty) _merge(fallbackBuffer, text);
        }
        final modelTurn = sc['modelTurn'];
        if (modelTurn is Map<String, dynamic>) {
          final parts = modelTurn['parts'];
          if (parts is List) {
            for (final part in parts) {
              if (part is Map<String, dynamic>) {
                final text = part['text']?.toString() ?? '';
                if (text.isNotEmpty) _merge(fallbackBuffer, text);
              }
            }
          }
        }
        if (sc['turnComplete'] == true) {
          finalizeCurrent();
          finalSettleTimer?.cancel();
          completeEnd('turnComplete');
        }
      }
    }, onError: (Object error) {
      _log.captureOutput('[GeminiLive] onError: ${_clean(error)}');
      failSegment(TranslationSubtitleException('连接失败', message: _clean(error)));
    }, onDone: () {
      final code = socket.closeCode;
      final reason = socket.closeReason;
      _log.captureOutput(
          '[GeminiLive] onDone code=${code ?? 'unknown'}, reason=${reason ?? ''}, setup=$setupDone, audioEnded=$audioEnded, recv=$receivedMessageCount');
      if (!endCompleter.isCompleted) endCompleter.complete();
      if (!setupCompleter.isCompleted) {
        final detail = '连接在 setupComplete 前关闭 code=${code ?? 'unknown'}'
            '${reason != null && reason.isNotEmpty ? ' reason=${_clean(reason)}' : ''}';
        final err = TranslationSubtitleException('连接中断', message: detail);
        segmentError ??= err;
        setupCompleter.completeError(err);
        return;
      }
      if (code != null && code != 1000) {
        final detail = '连接关闭 code=$code'
            '${reason != null && reason.isNotEmpty ? ' reason=${_clean(reason)}' : ''}';
        final err = TranslationSubtitleException('连接中断', message: detail);
        segmentError ??= err;
      } else if (!audioEnded && !setupDone) {
        segmentError ??= const TranslationSubtitleException('连接中断', message: '连接提前关闭');
      }
    });

    try {
      socket.sendText(jsonEncode(<String, dynamic>{
        'setup': <String, dynamic>{
          'model': 'models/$model',
          'systemInstruction': <String, dynamic>{
            'parts': <Map<String, String>>[
              <String, String>{
                'text':
                    'You are an audio transcription engine. Transcribe the spoken '
                    'source language verbatim. Do NOT translate, summarize, answer, or '
                    'synthesize speech. Return only transcript text. Preserve original wording.',
              },
            ],
          },
          'generationConfig': <String, dynamic>{
            'responseModalities': <String>['TEXT'],
          },
          'inputAudioTranscription': <String, dynamic>{},
        },
      }));

      try {
        await setupCompleter.future.timeout(setupTimeout, onTimeout: () {
          throw const TranslationSubtitleException('超时', message: '等待转录会话初始化超时');
        });
      } on TranslationSubtitleException {
        rethrow;
      }
      if (segmentError != null) throw segmentError!;
      if (!isAlive()) return <_Utterance>[];

      // 按 100 ms 分片实时发送；每片前检查取消状态。
      final chunkMs = chunkInterval.inMilliseconds;
      var sentBytes = 0;
      final sendStart = DateTime.now();
      while (sentBytes < pcm.length) {
        if (!isAlive()) return <_Utterance>[];
        final end = (sentBytes + chunkBytes).clamp(0, pcm.length);
        final slice = pcm.sublist(sentBytes, end);
        socket.sendText(jsonEncode(<String, dynamic>{
          'realtimeInput': <String, dynamic>{
            'audio': <String, dynamic>{
              'data': base64Encode(slice),
              'mimeType': 'audio/pcm;rate=16000',
            },
          },
        }));
        sentBytes = end;
        final targetElapsed = Duration(milliseconds: (sentBytes ~/ chunkBytes) * chunkMs);
        final elapsed = DateTime.now().difference(sendStart);
        final wait = targetElapsed - elapsed;
        if (wait > Duration.zero) await Future<void>.delayed(wait);
      }

      socket.sendText(jsonEncode(<String, dynamic>{
        'realtimeInput': <String, dynamic>{'audioStreamEnd': true},
      }));
      audioEnded = true;
      _log.captureOutput(
          '[GeminiLive] 已发送 audioStreamEnd=true，等待最终转录（最长 ${tailWait.inMilliseconds}ms）');

      if (!endCompleter.isCompleted) {
        await endCompleter.future.timeout(tailWait, onTimeout: () {
          _log.captureOutput(
              '[GeminiLive] 等待最终转录超时: 已收消息=$receivedMessageCount, 已确认最终文本=$sawFinalInputAfterEnd');
        });
      }
      if (segmentError != null) throw segmentError!;
      finalizeCurrent();
      _log.captureOutput(
          '[GeminiLive] 分段最终文本条数=${utterances.length}, 已收消息=$receivedMessageCount');
      return utterances;
    } finally {
      finalSettleTimer?.cancel();
      await sub.cancel();
      await socket.close();
    }
  }

  static String _describeMessage(Map<String, dynamic> msg) {
    final parts = <String>[];
    if (msg.containsKey('setupComplete')) parts.add('setupComplete');
    if (msg.containsKey('error')) parts.add('error');
    if (msg.containsKey('voiceActivity')) {
      final voice = msg['voiceActivity'];
      if (voice is Map<String, dynamic>) {
        parts.add('voiceActivity:${voice['type'] ?? ''}@${voice['audioOffset'] ?? ''}');
      } else {
        parts.add('voiceActivity');
      }
    }
    final sc = msg['serverContent'];
    if (sc is Map<String, dynamic>) {
      final fields = <String>[];
      void addText(String key) {
        final value = sc[key];
        if (value is Map<String, dynamic>) {
          final text = value['text']?.toString() ?? '';
          if (text.isNotEmpty) fields.add('$key:len=${text.length}');
        }
      }
      addText('interimInputTranscription');
      addText('inputTranscription');
      addText('outputTranscription');
      if (sc['interimInputTranscription'] == null &&
          sc['inputTranscription'] == null &&
          sc['outputTranscription'] == null) {
        fields.add('noTranscriptionField');
      }
      final modelTurn = sc['modelTurn'];
      if (modelTurn is Map<String, dynamic> && modelTurn['parts'] is List) {
        var len = 0;
        var count = 0;
        for (final part in modelTurn['parts'] as List) {
          if (part is Map<String, dynamic>) {
            final text = part['text']?.toString() ?? '';
            if (text.isNotEmpty) {
              len += text.length;
              count++;
            }
          }
        }
        fields.add('modelTurnParts=$count:len=$len');
      }
      fields.add('turnComplete=${sc['turnComplete'] == true}');
      fields.add('generationComplete=${sc['generationComplete'] == true}');
      parts.add('serverContent(${fields.join(',')})');
    }
    if (parts.isEmpty) parts.add('keys=${msg.keys.join(',')}');
    return parts.join(' ');
  }

  Future<GeminiLiveSocket> _connect(String apiKey) async {
    final uri = Uri.parse('$_endpointHost?key=$apiKey');
    try {
      return await socketFactory(uri);
    } catch (error) {
      _log.captureOutput(
        '[GeminiLive] 连接失败: host=generativelanguage.googleapis.com, model=transcribe',
      );
      throw TranslationSubtitleException('连接失败', message: _clean(error));
    }
  }

  TranslationSubtitleException _mapError(Map<String, dynamic> error) {
    final status = error['status']?.toString() ?? '';
    final message = _clean(error['message'] ?? error.toString());
    final code = error['code']?.toString() ?? '';
    final authHits = <String>[
      'API_KEY_INVALID',
      'UNAUTHENTICATED',
      'PERMISSION_DENIED',
      '401',
      '403',
    ];
    final quotaHits = <String>['RESOURCE_EXHAUSTED', '429'];
    final blob = '$status $code $message';
    if (authHits.any(blob.contains)) {
      return TranslationSubtitleException('认证失败', message: 'API Key 无效或无权限');
    }
    if (quotaHits.any(blob.contains)) {
      return TranslationSubtitleException('额度不足', message: '调用额度不足，请稍后再试');
    }
    return TranslationSubtitleException('服务端错误', message: message);
  }

  // ---- 文本合并与清洗 ----

  static void _merge(StringBuffer buffer, String chunk) {
    if (chunk.isEmpty) return;
    final current = buffer.toString();
    final currentLower = current.toLowerCase();
    final chunkLower = chunk.toLowerCase();
    if (chunk.length >= current.length && chunkLower.startsWith(currentLower)) {
      buffer.clear();
      buffer.write(chunk);
    } else if (current.isNotEmpty && currentLower.endsWith(chunkLower)) {
      // 尾部重复片段忽略。
    } else {
      if (_needsJoinSpace(current, chunk)) buffer.write(' ');
      buffer.write(chunk);
    }
  }

  static bool _needsJoinSpace(String left, String right) {
    if (left.isEmpty || right.isEmpty) return false;
    final l = left.codeUnitAt(left.length - 1);
    final r = right.codeUnitAt(0);
    if (_isWhitespaceCode(l) || _isWhitespaceCode(r)) return false;
    if (_isCjk(l) || _isCjk(r)) return false;
    return true;
  }

  static bool _isWhitespaceCode(int c) =>
      c == 0x20 || c == 0xA0 || c == 0x3000;

  static bool _isCjk(int code) {
    return (code >= 0x2E80 && code <= 0x9FFF) ||
        (code >= 0xF900 && code <= 0xFAFF) ||
        (code >= 0xFF00 && code <= 0xFFEF) ||
        (code >= 0xAC00 && code <= 0xD7AF);
  }

  static bool _isValidText(String text) {
    final cleaned = text.trim();
    if (cleaned.isEmpty || cleaned == '♪ - ♪') return false;
    final meaningful = cleaned.replaceAll(
      RegExp(r'[\s\p{P}\p{S}]', unicode: true),
      '',
    );
    return meaningful.isNotEmpty;
  }

  static String _cleanText(String text) {
    final collapsed = text
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return collapsed;
  }

  static int? _parseOffset(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final match = RegExp(r'([0-9]+(?:\.[0-9]+)?)').firstMatch(raw);
    if (match == null) return null;
    final seconds = double.tryParse(match.group(1)!) ?? 0;
    return (seconds * 1000).round();
  }

  static void _normalizeTimes(List<LyricLine> lines) {
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      var end = line.endTime;
      final minEnd = line.startTime + const Duration(milliseconds: 300);
      if (end <= line.startTime) end = minEnd;
      if (i + 1 < lines.length) {
        final nextStart = lines[i + 1].startTime;
        if (end > nextStart) end = nextStart;
      }
      if (end <= line.startTime) end = minEnd;
      lines[i] = LyricLine(
        startTime: line.startTime,
        endTime: end,
        text: line.text,
      );
    }
  }

  static String _buildLrc(List<LyricLine> lines) {
    final buffer = StringBuffer();
    for (final line in lines) {
      buffer.writeln(_formatLrcTime(line.startTime) + _cleanText(line.text));
    }
    return buffer.toString().trim();
  }

  static String _formatLrcTime(Duration d) {
    final minutes = d.inMinutes;
    final seconds = d.inSeconds % 60;
    final centis = (d.inMilliseconds % 1000) ~/ 10;
    final mm = minutes.toString().padLeft(2, '0');
    final ss = seconds.toString().padLeft(2, '0');
    final cc = centis.toString().padLeft(2, '0');
    return '[$mm:$ss.$cc]';
  }

  static String _buildFileName(AudioTrack track) {
    final source = track.sourcePath?.trim();
    String? base;
    if (source != null && source.isNotEmpty) {
      base = source.split('/').last;
    } else {
      base = track.title.trim();
    }
    if (base.isEmpty) base = 'audio';
    final dot = base.lastIndexOf('.');
    if (dot > 0) base = base.substring(0, dot);
    return '$base.lrc';
  }

  String _clean(Object error) {
    final text = error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    final masked = text.replaceAll(RegExp(r'key=[^\s&]+'), 'key=***');
    return masked.length > 300 ? '${masked.substring(0, 300)}…' : masked;
  }
}

/// 生产 Provider：注入原生解码器与 io WebSocket 工厂。
final indexTranslateServiceProvider = Provider<SubtitleTextTranslator>((ref) {
  return IndexTranslateService();
});

final geminiLiveTranscriptionServiceProvider =
    Provider<TranslationSubtitleServiceBase>((ref) {
  return GeminiLiveTranscriptionService(
    socketFactory: ioGeminiLiveSocketFactory,
    decoder: ref.watch(trackAudioDecoderProvider),
    translator: ref.watch(indexTranslateServiceProvider),
  );
});
