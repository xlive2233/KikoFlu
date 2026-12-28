// 本地音色磁盘缓存：严格按“同一音频”维度（sourceKey / 音频内容指纹）复用，
// 同一作品内不同音频分别克隆；不依赖 Fish profile，也不影响旧 Fish 数据结构。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'audio_source_identity.dart';

/// 一条本地音色缓存记录。
class LocalVoiceRecord {
  const LocalVoiceRecord({
    required this.id,
    required this.sourceKey,
    required this.voiceFile,
    required this.createdAtMs,
    this.fingerprint,
    this.referenceStartMs,
    this.referenceEndMs,
    this.referenceDurationMs,
  });

  final String id;
  final String sourceKey;
  final String? fingerprint;
  final String voiceFile;
  final int createdAtMs;
  final int? referenceStartMs;
  final int? referenceEndMs;
  final int? referenceDurationMs;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'sourceKey': sourceKey,
        'fingerprint': fingerprint,
        'voiceFile': voiceFile,
        'createdAtMs': createdAtMs,
        'referenceStartMs': referenceStartMs,
        'referenceEndMs': referenceEndMs,
        'referenceDurationMs': referenceDurationMs,
      };

  static LocalVoiceRecord? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final id = json['id']?.toString().trim() ?? '';
    final sourceKey = json['sourceKey']?.toString().trim() ?? '';
    final voiceFile = json['voiceFile']?.toString().trim() ?? '';
    if (id.isEmpty || sourceKey.isEmpty || voiceFile.isEmpty) return null;
    final createdAt = json['createdAtMs'];
    return LocalVoiceRecord(
      id: id,
      sourceKey: sourceKey,
      fingerprint: json['fingerprint']?.toString(),
      voiceFile: voiceFile,
      createdAtMs: createdAt is num ? createdAt.toInt() : 0,
      referenceStartMs: (json['referenceStartMs'] as num?)?.toInt(),
      referenceEndMs: (json['referenceEndMs'] as num?)?.toInt(),
      referenceDurationMs: (json['referenceDurationMs'] as num?)?.toInt(),
    );
  }
}

/// 本地音色缓存仓库（documents/pokka_voices）。
class LocalVoiceCache {
  LocalVoiceCache({Future<Directory> Function()? documentsDirProvider})
      : _documentsDirProvider =
            documentsDirProvider ?? getApplicationDocumentsDirectory;

  static const String _indexFileName = 'voices.json';

  final Future<Directory> Function() _documentsDirProvider;
  Completer<void>? _mutex;

  /// 串行化索引读写，避免预取/切歌并发时两个 save 互相覆盖尚未落盘的记录。
  Future<T> _withLock<T>(Future<T> Function() action) async {
    final previous = _mutex;
    final current = Completer<void>();
    _mutex = current;
    if (previous != null) await previous.future;
    try {
      return await action();
    } finally {
      current.complete();
    }
  }

  Future<Directory> _cacheDir() async {
    final docs = await _documentsDirProvider();
    final dir = Directory(p.join(docs.path, 'pokka_voices'));
    await dir.create(recursive: true);
    return dir;
  }

  Future<File> _indexFile() async {
    final dir = await _cacheDir();
    return File(p.join(dir.path, _indexFileName));
  }

  Future<List<LocalVoiceRecord>> _loadRecords() async {
    try {
      final file = await _indexFile();
      if (!await file.exists()) return <LocalVoiceRecord>[];
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return <LocalVoiceRecord>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <LocalVoiceRecord>[];
      final records = <LocalVoiceRecord>[];
      for (final item in decoded) {
        if (item is Map) {
          final record = LocalVoiceRecord.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (record != null) records.add(record);
        }
      }
      return records;
    } catch (_) {
      return <LocalVoiceRecord>[];
    }
  }

  Future<void> _saveRecords(List<LocalVoiceRecord> records) async {
    final file = await _indexFile();
    final temp = File('${file.path}.tmp');
    final payload = jsonEncode(records.map((e) => e.toJson()).toList());
    await temp.writeAsString(payload, flush: true);
    if (await file.exists()) {
      await file.delete();
    }
    await temp.rename(file.path);
  }

  Future<String> _absoluteVoicePath(String voiceFile) async {
    if (p.isAbsolute(voiceFile)) return voiceFile;
    final dir = await _cacheDir();
    return p.join(dir.path, voiceFile);
  }

  Future<bool> _isValidVoiceFile(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      final length = await file.length();
      if (length < 12 || length > 4 * 1024 * 1024) return false;
      final raf = await file.open();
      try {
        final header = await raf.read(4);
        return header.length == 4 &&
            header[0] == 0x50 &&
            header[1] == 0x4B &&
            header[2] == 0x56 &&
            header[3] == 0x31; // PKV1
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  bool _recordMatches(LocalVoiceRecord record, AudioSourceIdentity identity) {
    final recordKey = record.sourceKey.trim();
    final identityKey = identity.sourceKey.trim();
    if (recordKey.isNotEmpty &&
        identityKey.isNotEmpty &&
        recordKey == identityKey) {
      return true;
    }
    final recordFp = record.fingerprint?.trim() ?? '';
    final identityFp = identity.fingerprint?.trim() ?? '';
    if (recordFp.isNotEmpty &&
        identityFp.isNotEmpty &&
        recordFp == identityFp) {
      return true;
    }
    if (identityFp.isNotEmpty && recordKey == 'fp:$identityFp') {
      return true;
    }
    return false;
  }

  /// 查找可复用记录；损坏/缺失的缓存文件会自动清理。
  Future<LocalVoiceRecord?> findByIdentity(AudioSourceIdentity identity) {
    return _withLock(() async {
    final records = await _loadRecords();
    LocalVoiceRecord? matched;
    for (final record in records.reversed) {
      if (_recordMatches(record, identity)) {
        matched = record;
        break;
      }
    }
    if (matched == null) return null;
    final absolute = await _absoluteVoicePath(matched.voiceFile);
    if (!await _isValidVoiceFile(absolute)) {
      final remaining =
          records.where((item) => item.id != matched!.id).toList();
      await _saveRecords(remaining);
      return null;
    }
    return LocalVoiceRecord(
      id: matched.id,
      sourceKey: matched.sourceKey,
      fingerprint: matched.fingerprint,
      voiceFile: absolute,
      createdAtMs: matched.createdAtMs,
      referenceStartMs: matched.referenceStartMs,
      referenceEndMs: matched.referenceEndMs,
      referenceDurationMs: matched.referenceDurationMs,
    );
    });
  }

  /// 读取记录对应的 PKV1 字节；文件丢失或无效返回 null。
  Future<Uint8List?> readVoiceBytes(LocalVoiceRecord record) async {
    try {
      final path = await _absoluteVoicePath(record.voiceFile);
      if (!await _isValidVoiceFile(path)) return null;
      return await File(path).readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// 测试辅助：返回当前匹配身份的索引记录，便于并发保存断言。
  Future<List<LocalVoiceRecord>> findRecordsForTest(
      AudioSourceIdentity identity) {
    return _withLock(() async {
      final records = await _loadRecords();
      return records
          .where((record) => _recordMatches(record, identity))
          .toList();
    });
  }

  /// 保存新克隆的音色并更新索引。
  Future<LocalVoiceRecord> save({
    required String sourceKey,
    String? fingerprint,
    required Uint8List voiceBytes,
    int? referenceStartMs,
    int? referenceEndMs,
    int? referenceDurationMs,
    DateTime? now,
  }) {
    return _withLock(() async {
    final dir = await _cacheDir();
    final digest = sha256.convert(utf8.encode(sourceKey)).toString();
    final id = 'pokka_${digest.substring(0, 16)}';
    final fileName = '$id.pkvoice';
    final file = File(p.join(dir.path, fileName));
    await file.writeAsBytes(voiceBytes, flush: true);
    final record = LocalVoiceRecord(
      id: id,
      sourceKey: sourceKey,
      fingerprint: fingerprint,
      voiceFile: fileName,
      createdAtMs: (now ?? DateTime.now()).millisecondsSinceEpoch,
      referenceStartMs: referenceStartMs,
      referenceEndMs: referenceEndMs,
      referenceDurationMs: referenceDurationMs,
    );
    var records = await _loadRecords();
    records = records.where((item) => item.id != id).toList();
    records.add(record);
    await _saveRecords(records);
    return LocalVoiceRecord(
      id: record.id,
      sourceKey: record.sourceKey,
      fingerprint: record.fingerprint,
      voiceFile: file.path,
      createdAtMs: record.createdAtMs,
      referenceStartMs: record.referenceStartMs,
      referenceEndMs: record.referenceEndMs,
      referenceDurationMs: record.referenceDurationMs,
    );
    });
  }
}
