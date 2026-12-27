// 音色 profile 持久化（方案 §2.3 VoiceProfileStore）。
// profile 记录存 SharedPreferences JSON 列表；参考样本文件放 documents/voice_samples/<id>.<ext>。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/tts_provider.dart';
import 'dubbing/audio_source_identity.dart';

class VoiceProfileStore {
  VoiceProfileStore({
    SharedPreferences? prefs,
    Future<Directory> Function()? documentsDirProvider,
  })  : _prefs = prefs,
        _documentsDirProvider = documentsDirProvider;

  static const String _prefsKey = 'voice_profiles_v1';
  static const String _sampleSubDir = 'voice_samples';

  final SharedPreferences? _prefs;
  final Future<Directory> Function()? _documentsDirProvider;

  Future<SharedPreferences> _getPrefs() async =>
      _prefs ?? await SharedPreferences.getInstance();

  Future<Directory> _samplesDirectory() async {
    Directory base;
    if (_documentsDirProvider != null) {
      base = await _documentsDirProvider();
    } else {
      base = await getApplicationDocumentsDirectory();
    }
    final dir = Directory(p.join(base.path, _sampleSubDir));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<List<TtsVoiceProfile>> loadAll() async {
    final prefs = await _getPrefs();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const <TtsVoiceProfile>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map<String, Object?>>()
            .map(TtsVoiceProfile.fromJson)
            .where((profile) => profile.id.isNotEmpty)
            .toList();
      }
    } catch (_) {
      // 容错：损坏的 JSON 视为空列表。
    }
    return const <TtsVoiceProfile>[];
  }

  Future<void> _persist(List<TtsVoiceProfile> profiles) async {
    final prefs = await _getPrefs();
    await prefs.setString(
      _prefsKey,
      jsonEncode(profiles.map((e) => e.toJson()).toList()),
    );
  }

  /// 新增或更新；同一时间仅允许一个默认音色。
  Future<void> upsert(TtsVoiceProfile profile) async {
    final profiles = List<TtsVoiceProfile>.from(await loadAll());
    final index = profiles.indexWhere((e) => e.id == profile.id);
    var next = profile;
    if (next.isDefault) {
      profiles.replaceWhereNotDefault();
    }
    if (index >= 0) {
      profiles[index] = next;
    } else {
      profiles.add(next);
    }
    await _persist(profiles);
  }

  /// 删除 profile，并级联删除本地样本文件。
  Future<void> delete(String id) async {
    final profiles = List<TtsVoiceProfile>.from(await loadAll());
    final target = profiles.where((e) => e.id == id).toList();
    profiles.removeWhere((e) => e.id == id);
    await _persist(profiles);

    final dir = await _samplesDirectory();
    for (final profile in target) {
      if (profile.samplePath.isNotEmpty) {
        final file = File(profile.samplePath);
        if (await file.exists()) await file.delete();
      }
      // 兜底：按 id 删除可能遗留的样本文件。
      await for (final entity in dir.list()) {
        if (entity is File && p.basename(entity.path).startsWith('$id.')) {
          await entity.delete();
        }
      }
    }
  }

  /// 在样本目录创建样本文件，返回落盘 File。
  Future<File> createSampleFile(
    String profileId,
    List<int> bytes,
    String ext,
  ) async {
    final dir = await _samplesDirectory();
    final normalizedExt = ext.startsWith('.') ? ext.substring(1) : ext;
    final file = File(p.join(dir.path, '$profileId.$normalizedExt'));
    await file.writeAsBytes(Uint8List.fromList(bytes), flush: true);
    return file;
  }

  /// 取默认音色 profile；没有则返回 null。
  Future<TtsVoiceProfile?> defaultProfile() async {
    final profiles = await loadAll();
    for (final profile in profiles) {
      if (profile.isDefault) return profile;
    }
    return null;
  }

  /// 按音频身份查找可复用的已克隆 profile（只读，不改写存储）。
  ///
  /// 条件：remoteVoiceId 非空、身份匹配、providerId 相同；旧数据 providerId
  /// 为空串时也兼容视为匹配。返回第一条命中的 profile。
  Future<TtsVoiceProfile?> findReusableProfile({
    required AudioSourceIdentity identity,
    required String providerId,
  }) async {
    final profiles = await loadAll();
    for (final profile in profiles) {
      if (profile.remoteVoiceId.trim().isEmpty) continue;
      final profileProviderId = profile.providerId.trim();
      if (profileProviderId.isNotEmpty && profileProviderId != providerId) {
        continue;
      }
      if (profileMatchesAudioIdentity(profile, identity)) {
        return profile;
      }
    }
    return null;
  }
}

extension on List<TtsVoiceProfile> {
  void replaceWhereNotDefault() {
    for (var i = 0; i < length; i++) {
      if (this[i].isDefault) {
        this[i] = this[i].copyWith(isDefault: false);
      }
    }
  }
}
