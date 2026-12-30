import 'dart:typed_data';

import 'package:file/file.dart';

import 'subtitle_database.dart';
import 'subtitle_library_lazy_store.dart';
import 'android_subtitle_directory_picker.dart';
import 'subtitle_storage_path_policy.dart';

class _DirectoryState {
  final Set<String> directoryNames = <String>{};
  final Set<String> canonicalKeys = <String>{};
  final Map<String, List<String>> normalizedDirectories = {};
  final Map<String, List<String>> existingFilesByCanonical = {};
}

/// 会话级虚目录批量导入器。
///
/// 不再逐条创建目录或写字幕物理文件：字幕内容保存为 SQLite BLOB，压缩包
/// 条目只索引到应用内单份 ZIP 的偏移，播放/导出时按需读取。目录冲突和
/// Kikoeru 风格同名覆盖在内存中的虚目录快照里完成，索引按事务分批写入。
/// 调用方必须已经持有 [SubtitleLibraryStorage.access]。
class SubtitleLibraryImportBatch {
  SubtitleLibraryImportBatch({
    required this.rootPath,
    required this.database,
    required this.fs,
    required this.lazyStore,
    this.log,
    this.chunkSize = 2048,
    this.softChunkSize = 256,
    this.softPendingBytes = 1024 * 1024,
    this.flushInterval = const Duration(milliseconds: 500),
  });

  final String rootPath;
  final SubtitleDatabase database;
  final FileSystem fs;
  final SubtitleLibraryLazyStore lazyStore;
  final void Function(String)? log;
  final int chunkSize;
  final int softChunkSize;
  final int softPendingBytes;
  final Duration flushInterval;

  late final SubtitleStoragePathPolicy policy = database.policy;
  final Set<String> _dbPaths = <String>{};
  final Set<String> _createdOrTouched = <String>{};
  final Map<String, _DirectoryState> _states = <String, _DirectoryState>{};
  final List<SubtitleFileRecord> _records = <SubtitleFileRecord>[];
  int _pendingBytes = 0;
  int flushedFiles = 0;
  int flushedBytes = 0;
  DateTime _lastFlushAt = DateTime.now();
  bool _started = false;
  bool _finished = false;

  Future<void> begin() async {
    if (_started) throw StateError('导入批次已经开始');
    _started = true;
    final paths = await database.getAllRelativePaths();
    _dbPaths.addAll(paths);
    for (final relative in paths) {
      _seedPath(relative);
    }
    await database.setMeta('path_dirty', '1');
  }

  Future<void> finish() async {
    if (!_started || _finished) return;
    await _flush();
    await database.setMeta('path_dirty', '0');
    await lazyStore.cleanupUnused(await database.getReferencedArchiveKeys());
    _finished = true;
  }

  /// 失败时保留已落库的部分记录及其引用的归档；未引用归档在清理时删除。
  Future<void> abort() async {
    _records.clear();
    _pendingBytes = 0;
    try {
      await lazyStore.cleanupUnused(await database.getReferencedArchiveKeys());
    } catch (_) {
      // 清理失败不影响下次导入/全部删除。
    }
  }

  String _absolute(String relative) =>
      SubtitleStoragePathPolicy.existingPath(rootPath, relative, fs.path);

  String _join(String parent, String name) =>
      parent.isEmpty ? name : '$parent/$name';

  void _getOrCreateState(String parent) {
    _states.putIfAbsent(parent, () => _DirectoryState());
  }

  void _recordDirectory(_DirectoryState state, String name) {
    state.directoryNames.add(name);
    final normalized = policy.normalizeUnicode(name);
    state.normalizedDirectories
        .putIfAbsent(normalized, () => <String>[])
        .add(name);
  }

  void _seedPath(String relative) {
    final parts = relative.split('/');
    var parent = '';
    for (var i = 0; i < parts.length; i++) {
      final name = parts[i];
      _getOrCreateState(parent);
      final state = _states[parent]!;
      if (i < parts.length - 1) {
        _recordDirectory(state, name);
        try {
          state.canonicalKeys.add(policy.canonicalKey(name));
        } on SubtitleStoragePathException {
          // 旧库中的非法名称不参与新导入名称分配。
        }
        parent = _join(parent, name);
      } else {
        try {
          final key = policy.canonicalKey(name);
          state.canonicalKeys.add(key);
          state.existingFilesByCanonical
              .putIfAbsent(key, () => <String>[])
              .add(name);
        } on SubtitleStoragePathException {
          // 同上。
        }
      }
    }
  }

  _DirectoryState _state(String parent) {
    _getOrCreateState(parent);
    return _states[parent]!;
  }

  void _recordEntry(
    _DirectoryState state,
    String name, {
    required bool directory,
  }) {
    if (directory) {
      _recordDirectory(state, name);
    }
    try {
      state.canonicalKeys.add(policy.canonicalKey(name));
    } on SubtitleStoragePathException {
      // 生成/导入名已经过 normalizeComponent。
    }
  }

  bool _occupied(_DirectoryState state, String parent, String candidate) {
    final relative = _join(parent, candidate);
    if (state.canonicalKeys.contains(policy.canonicalKey(candidate))) {
      return true;
    }
    return _dbPaths.contains(relative);
  }

  Future<String?> existingDirectory(String parent, String name) async {
    if (name.contains('/') ||
        name.contains('\\') ||
        name == '.' ||
        name == '..') {
      return null;
    }
    if (parent.isNotEmpty && !_states.containsKey(parent)) return null;
    final state = _state(parent);
    if (state.directoryNames.contains(name)) {
      return _join(parent, name);
    }
    final key = policy.normalizeUnicode(name);
    final candidates = state.normalizedDirectories[key];
    if (candidates == null) return null;
    return candidates.length == 1 ? _join(parent, candidates.single) : null;
  }

  Future<String> createDirectory(
    String parent,
    String raw, {
    String? identity,
  }) async {
    final state = _state(parent);
    final name = policy.normalizeComponent(raw, sanitize: true);
    var candidate = name;
    var counter = 0;
    while (true) {
      if (!_occupied(state, parent, candidate)) {
        final relative = _join(parent, candidate);
        _recordEntry(state, candidate, directory: true);
        _getOrCreateState(relative);
        return relative;
      }
      counter++;
      final suffix = SubtitleStoragePathPolicy.stableSuffix(identity ?? raw);
      candidate = policy.withSuffix(
        name,
        counter == 1 ? suffix : '$suffix-$counter',
      );
    }
  }

  /// Kikoeru 兼容同名覆盖：同一作品/目录中已存在唯一同规范名文件时，
  /// 后导入原地覆盖它并保留旧行 id/显示名/匹配名；同批重复仍走安全后缀。
  String? _existingOverwriteTarget(
    _DirectoryState state,
    String parent,
    String candidate,
  ) {
    final key = policy.canonicalKey(candidate);
    final names = state.existingFilesByCanonical[key];
    if (names == null || names.length != 1) return null;
    final relative = _join(parent, names.single);
    if (_createdOrTouched.contains(relative)) return null;
    return relative;
  }

  ({String relative, bool overwrite}) _allocateFile(
    _DirectoryState state,
    String parent,
    String raw,
  ) {
    final name = policy.normalizeComponent(raw, sanitize: true);
    final overwrite = _existingOverwriteTarget(state, parent, name);
    if (overwrite != null) {
      return (relative: overwrite, overwrite: true);
    }
    var candidate = name;
    var counter = 0;
    while (true) {
      if (!_occupied(state, parent, candidate)) {
        return (relative: _join(parent, candidate), overwrite: false);
      }
      counter++;
      final suffix = SubtitleStoragePathPolicy.stableSuffix(raw);
      candidate = policy.withSuffix(
        name,
        counter == 1 ? suffix : '$suffix-$counter',
      );
    }
  }

  Future<void> _deletePhysicalIfPresent(String relative) async {
    final destination = _absolute(relative);
    try {
      if (await fs.type(destination, followLinks: false) ==
          FileSystemEntityType.file) {
        await fs.file(destination).delete();
      }
    } on FileSystemException {
      // 物理旧文件不可删时仍推进索引；统一读取层会优先物理文件，
      // 下次刷新/清理可修复该异常。
    }
  }

  SubtitleFileRecord _record(
    String relative,
    String displayName,
    int size, {
    DateTime? modifiedAt,
    bool updateExisting = false,
    Uint8List? content,
    String? archiveKey,
    String? archiveEntry,
    int? archiveEntryIndex,
    int? archiveOffset,
    int? archiveCompressedSize,
    int? archiveUncompressedSize,
    int? archiveCrc32,
    int? archiveMethod,
  }) {
    final parts = relative.split('/');
    return SubtitleFileRecord(
      fileName: displayName,
      relativePath: relative,
      category: parts.length > 1 ? parts.first : '',
      workId: SubtitleDatabase.workId(relative),
      fileSize: size,
      modifiedAt: (modifiedAt ?? DateTime.now()).toIso8601String(),
      updateExisting: updateExisting,
      content: content,
      archiveKey: archiveKey,
      archiveEntry: archiveEntry,
      archiveEntryIndex: archiveEntryIndex,
      archiveOffset: archiveOffset,
      archiveCompressedSize: archiveCompressedSize,
      archiveUncompressedSize: archiveUncompressedSize,
      archiveCrc32: archiveCrc32,
      archiveMethod: archiveMethod,
    );
  }

  Future<void> _queue(SubtitleFileRecord record, {int bytes = 0}) async {
    _records.add(record);
    _pendingBytes += bytes;
    if (_records.length >= chunkSize || _pendingBytes >= 8 * 1024 * 1024) {
      await _flush();
    }
  }

  /// 作品边界调用：小样本也按时间/软阈值增量落库，避免整个目录导入期间
  /// 数据库和底部统计一直为 0。硬阈值仍由 [_queue] 立即提交。
  Future<void> maybeFlush({bool force = false}) async {
    if (_records.isEmpty) return;
    final elapsed = DateTime.now().difference(_lastFlushAt);
    if (force ||
        _records.length >= softChunkSize ||
        _pendingBytes >= softPendingBytes ||
        elapsed >= flushInterval) {
      await _flush();
    }
  }

  Future<void> _flush() async {
    if (_records.isEmpty) return;
    final records = List<SubtitleFileRecord>.of(_records);
    final bytes = records.fold<int>(0, (sum, record) => sum + record.fileSize);
    _records.clear();
    _pendingBytes = 0;
    _lastFlushAt = DateTime.now();
    await database.insertFiles(records);
    flushedFiles += records.length;
    flushedBytes += bytes;
  }

  Future<String> addBytes(
    String parent,
    String rawFileName,
    List<int> bytes, {
    DateTime? modifiedAt,
  }) async {
    final state = _state(parent);
    final allocation = _allocateFile(state, parent, rawFileName);
    final relative = allocation.relative;
    if (allocation.overwrite) {
      await _deletePhysicalIfPresent(relative);
    }
    _createdOrTouched.add(relative);
    if (!allocation.overwrite) {
      _recordEntry(state, relative.split('/').last, directory: false);
    }
    _dbPaths.add(relative);
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    await _queue(
      _record(
        relative,
        rawFileName,
        data.length,
        modifiedAt: modifiedAt,
        updateExisting: allocation.overwrite,
        content: data,
      ),
      bytes: data.length,
    );
    return _absolute(relative);
  }

  Future<String> addArchiveEntry(
    String parent,
    String rawFileName, {
    required String archiveKey,
    required LazyZipEntry zipEntry,
    DateTime? modifiedAt,
  }) async {
    final state = _state(parent);
    final allocation = _allocateFile(state, parent, rawFileName);
    final relative = allocation.relative;
    if (allocation.overwrite) {
      await _deletePhysicalIfPresent(relative);
    }
    _createdOrTouched.add(relative);
    if (!allocation.overwrite) {
      _recordEntry(state, relative.split('/').last, directory: false);
    }
    _dbPaths.add(relative);
    await _queue(
      _record(
        relative,
        rawFileName,
        zipEntry.uncompressedSize,
        modifiedAt: modifiedAt,
        updateExisting: allocation.overwrite,
        archiveKey: archiveKey,
        archiveEntry: zipEntry.name,
        archiveEntryIndex: zipEntry.index,
        archiveOffset: zipEntry.localOffset,
        archiveCompressedSize: zipEntry.compressedSize,
        archiveUncompressedSize: zipEntry.uncompressedSize,
        archiveCrc32: zipEntry.crc32,
        archiveMethod: zipEntry.method,
      ),
    );
    return _absolute(relative);
  }

  Future<String> addSafEntry(
    String parent,
    String rawFileName, {
    required String archiveKey,
    required String entryPath,
    int size = 0,
    int? entryIndex,
    DateTime? modifiedAt,
  }) async {
    final state = _state(parent);
    final allocation = _allocateFile(state, parent, rawFileName);
    final relative = allocation.relative;
    if (allocation.overwrite) {
      await _deletePhysicalIfPresent(relative);
    }
    _createdOrTouched.add(relative);
    if (!allocation.overwrite) {
      _recordEntry(state, relative.split('/').last, directory: false);
    }
    _dbPaths.add(relative);
    await _queue(
      _record(
        relative,
        rawFileName,
        size,
        modifiedAt: modifiedAt,
        updateExisting: allocation.overwrite,
        archiveKey: archiveKey,
        archiveEntry: entryPath,
        archiveEntryIndex: entryIndex,
        archiveUncompressedSize: size,
      ),
    );
    return _absolute(relative);
  }

  Future<String> storeSafZipEntry({
    required String manifestPath,
    required String entryPath,
  }) async {
    await lazyStore.prepareArchiveDirectory();
    final key = lazyStore.newArchiveKey();
    final destinationPath = lazyStore.archivePath(key);
    try {
      final copied = await const AndroidSubtitleDirectoryPicker().copySafEntry(
        manifestPath: manifestPath,
        entry: entryPath,
        destinationPath: destinationPath,
      );
      if (copied <= 0) {
        throw const FormatException('SAF 压缩包为空或复制失败');
      }
      return key;
    } catch (_) {
      try {
        await fs.file(destinationPath).delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<String> storeArchiveFile(File source) => lazyStore.storeFile(source);
  Future<String> adoptArchiveFile(File source) => lazyStore.adoptFile(source);
  Future<String> storeArchiveBytes(List<int> bytes) =>
      lazyStore.storeBytes(bytes);
  Future<String> storeSafManifest(List<int> bytes) =>
      lazyStore.storeSafManifest(bytes);

  // 兼容旧调用名。
  Future<String> writeSubtitle(
    String parent,
    String rawFileName,
    List<int> bytes,
  ) => addBytes(parent, rawFileName, bytes);
}
