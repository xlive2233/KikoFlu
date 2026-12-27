// TTS 合成音频文件缓存（方案 §2.3 TtsCacheService）。
// 独立目录、独立 meta 前缀、独立扩展名，避免与流媒体曲目/下载音频缓存混淆。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/tts_provider.dart';

class TtsCacheService {
  TtsCacheService({
    SharedPreferences? prefs,
    Future<Directory> Function()? dirProvider,
  })  : _prefs = prefs,
        _dirProvider = dirProvider;

  static const String _cacheSubDir = 'kikoeru_tts_cache';
  static const String _metaPrefix = 'tts_audio_cache_meta_';
  static const Duration ttl = Duration(days: 30);

  final SharedPreferences? _prefs;
  final Future<Directory> Function()? _dirProvider;

  Future<SharedPreferences> _getPrefs() async =>
      _prefs ?? await SharedPreferences.getInstance();

  Future<Directory> _cacheDirectory() async {
    Directory base;
    if (_dirProvider != null) {
      base = await _dirProvider();
    } else {
      try {
        base = await getApplicationCacheDirectory();
      } catch (_) {
        base = await getTemporaryDirectory();
      }
    }
    final dir = Directory(p.join(base.path, _cacheSubDir));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 缓存身份键：sha256({protocol, baseUrl, model, remoteVoiceId, text, format, speed, extra})。
  String computeKey({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
    Map<String, Object?>? extra,
  }) {
    final identity = <String, Object?>{
      'protocol': config.protocol.preferenceValue,
      'baseUrl': config.baseUrl,
      'model': config.model,
      'remoteVoiceId': remoteVoiceId,
      'text': text,
      'format': format,
      'speed': speed,
      'extra': extra,
    };
    final digest = sha256.convert(utf8.encode(jsonEncode(identity)));
    return digest.toString();
  }

  String _metaKey(String key) => '$_metaPrefix$key';

  Future<File?> get(String key) async {
    final prefs = await _getPrefs();
    final metaTime = prefs.getInt(_metaKey(key));
    final dir = await _cacheDirectory();
    // 文件名含扩展名，get 时先按已知扩展名扫描；meta 记录扩展名。
    final ext = prefs.getString('${_metaPrefix}ext_$key');
    final candidates = ext != null
        ? [File(p.join(dir.path, '$key.tts.$ext'))]
        : await dir
            .list()
            .where((e) => e is File && p.basename(e.path).startsWith('$key.tts.'))
            .map((e) => e as File)
            .toList();

    for (final file in candidates) {
      if (!await file.exists()) continue;
      if (await file.length() == 0) continue;
      if (metaTime != null) {
        final cachedAt = DateTime.fromMillisecondsSinceEpoch(metaTime);
        if (DateTime.now().difference(cachedAt) >= ttl) {
          await file.delete();
          await prefs.remove(_metaKey(key));
          continue;
        }
      }
      return file;
    }
    return null;
  }

  Future<File> putBytes(
    String key,
    Uint8List bytes, {
    required String ext,
  }) async {
    final dir = await _cacheDirectory();
    final file = File(p.join(dir.path, '$key.tts.$ext'));
    await file.writeAsBytes(bytes, flush: true);
    final prefs = await _getPrefs();
    await prefs.setInt(_metaKey(key), DateTime.now().millisecondsSinceEpoch);
    await prefs.setString('${_metaPrefix}ext_$key', ext);
    return file;
  }

  /// 清空全部 TTS 缓存文件与 meta。
  Future<void> clear() async {
    final dir = await _cacheDirectory();
    if (await dir.exists()) {
      await for (final entity in dir.list()) {
        if (entity is File) await entity.delete();
      }
    }
    final prefs = await _getPrefs();
    final keys = prefs.getKeys().where((k) => k.startsWith(_metaPrefix));
    for (final key in keys) {
      await prefs.remove(key);
    }
  }

  /// 删除过期缓存，返回清理条数。
  Future<int> pruneExpired() async {
    final prefs = await _getPrefs();
    final dir = await _cacheDirectory();
    var removed = 0;
    final metaKeys = prefs.getKeys().where((k) => k.startsWith(_metaPrefix));
    for (final metaKey in metaKeys) {
      if (metaKey.contains('ext_')) continue;
      final key = metaKey.substring(_metaPrefix.length);
      final metaTime = prefs.getInt(metaKey);
      if (metaTime == null) continue;
      final cachedAt = DateTime.fromMillisecondsSinceEpoch(metaTime);
      if (DateTime.now().difference(cachedAt) < ttl) continue;

      final ext = prefs.getString('${_metaPrefix}ext_$key');
      final file = ext != null
          ? File(p.join(dir.path, '$key.tts.$ext'))
          : null;
      if (file != null && await file.exists()) await file.delete();
      await prefs.remove(metaKey);
      await prefs.remove('${_metaPrefix}ext_$key');
      removed++;
    }
    return removed;
  }
}
