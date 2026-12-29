import 'package:file/file.dart';

import 'subtitle_database.dart';
import 'subtitle_storage_path_policy.dart';

class _DirectoryState {
  final Set<String> directoryNames = <String>{};
  final Set<String> canonicalKeys = <String>{};
  final Map<String, List<String>> normalizedDirectories = {};
  final Map<String, List<String>> existingFilesByCanonical = {};
}

/// Session-scoped fast writer for folder/ZIP imports.
///
/// It keeps a snapshot of existing directory entries and indexed paths in
/// memory, allocates collision-free names without rescanning the whole parent
/// directory for every file, writes files directly (no per-file temp file or
/// fsync), and commits index rows in batches. The caller must already hold
/// [SubtitleLibraryStorage.access]. On a fatal error the batch is left dirty
/// so the next storage access reconciles files written before the failure.
class SubtitleLibraryImportBatch {
  SubtitleLibraryImportBatch({
    required this.rootPath,
    required this.database,
    required this.fs,
    this.log,
    this.chunkSize = 512,
  });

  final String rootPath;
  final SubtitleDatabase database;
  final FileSystem fs;
  final void Function(String)? log;
  final int chunkSize;

  late final SubtitleStoragePathPolicy policy = database.policy;
  final Set<String> _dbPaths = <String>{};
  final Set<String> _createdOrTouched = <String>{};
  final Set<String> _ensuredDirectories = <String>{};
  final Map<String, _DirectoryState> _states = <String, _DirectoryState>{};
  final List<SubtitleFileRecord> _records = <SubtitleFileRecord>[];
  bool _started = false;
  bool _finished = false;

  Future<void> begin() async {
    if (_started) throw StateError('导入批次已经开始');
    _started = true;
    _dbPaths.addAll(await database.getAllRelativePaths());
    await database.setMeta('path_dirty', '1');
  }

  Future<void> finish() async {
    if (!_started || _finished) return;
    await _flush();
    await database.setMeta('path_dirty', '0');
    _finished = true;
  }

  /// Leave `path_dirty` set; the next storage access runs reconcile and
  /// indexes any file already published by this failed batch.
  Future<void> abort() async {
    _records.clear();
  }

  String _absolute(String relative) =>
      SubtitleStoragePathPolicy.existingPath(rootPath, relative, fs.path);

  String _absoluteDirectory(String parent) =>
      parent.isEmpty ? rootPath : _absolute(parent);

  Future<bool> _ensureDirectory(String parent, {required bool create}) async {
    if (parent.isEmpty) {
      if (_ensuredDirectories.add('')) {
        final type = await fs.type(rootPath, followLinks: false);
        if (type == FileSystemEntityType.notFound && create) {
          await fs.directory(rootPath).create(recursive: true);
        } else if (type == FileSystemEntityType.link ||
            (type != FileSystemEntityType.directory &&
                type != FileSystemEntityType.notFound)) {
          throw const SubtitleStoragePathException('字幕库根目录不是目录');
        }
      }
      return true;
    }
    if (_ensuredDirectories.contains(parent)) return true;
    final parts = parent.split('/');
    var current = '';
    for (final part in parts) {
      if (part.isEmpty) {
        throw const SubtitleStoragePathException('空路径组件');
      }
      final next = current.isEmpty ? part : '$current/$part';
      if (_ensuredDirectories.contains(next)) {
        current = next;
        continue;
      }
      final path = _absolute(next);
      var type = await fs.type(path, followLinks: false);
      if (type == FileSystemEntityType.notFound && create) {
        await fs.directory(path).create();
        type = await fs.type(path, followLinks: false);
      }
      if (type == FileSystemEntityType.notFound) return false;
      if (type == FileSystemEntityType.link ||
          type != FileSystemEntityType.directory) {
        throw const SubtitleStoragePathException('字幕库中存在链接或同名文件');
      }
      _ensuredDirectories.add(next);
      current = next;
    }
    return true;
  }

  Future<_DirectoryState> _state(String parent) async {
    final existing = _states[parent];
    if (existing != null) return existing;
    if (!await _ensureDirectory(parent, create: true)) {
      throw const SubtitleStoragePathException('字幕目录不存在');
    }
    final state = _DirectoryState();
    await for (final entity
        in fs.directory(_absoluteDirectory(parent)).list(followLinks: false)) {
      final name = fs.path.basename(entity.path);
      if (name.startsWith('.kikoflu-')) continue;
      final isDirectory = entity is Directory;
      if (isDirectory) {
        state.directoryNames.add(name);
        final normalized = policy.normalizeUnicode(name);
        state.normalizedDirectories
            .putIfAbsent(normalized, () => <String>[])
            .add(name);
      }
      try {
        final key = policy.canonicalKey(name);
        state.canonicalKeys.add(key);
        if (entity is File) {
          state.existingFilesByCanonical
              .putIfAbsent(key, () => <String>[])
              .add(name);
        }
      } on SubtitleStoragePathException {
        // Legacy invalid names stay physically present; valid imported names
        // are escaped by normalizeComponent and cannot collide with them.
      }
    }
    _states[parent] = state;
    return state;
  }

  void _recordEntry(
    _DirectoryState state,
    String name, {
    required bool directory,
  }) {
    if (directory) {
      state.directoryNames.add(name);
      final normalized = policy.normalizeUnicode(name);
      state.normalizedDirectories
          .putIfAbsent(normalized, () => <String>[])
          .add(name);
    }
    try {
      state.canonicalKeys.add(policy.canonicalKey(name));
    } on SubtitleStoragePathException {
      // The generated/imported component was normalized; ignore legacy names.
    }
  }

  String _join(String parent, String name) =>
      parent.isEmpty ? name : '$parent/$name';

  Future<bool> _occupied(
    _DirectoryState state,
    String parent,
    String candidate,
  ) async {
    final relative = _join(parent, candidate);
    if (state.canonicalKeys.contains(policy.canonicalKey(candidate))) {
      return true;
    }
    if (_dbPaths.contains(relative)) return true;
    return await fs.type(_absolute(relative), followLinks: false) !=
        FileSystemEntityType.notFound;
  }

  Future<String?> existingDirectory(String parent, String name) async {
    if (name.contains('/') ||
        name.contains('\\') ||
        name == '.' ||
        name == '..') {
      return null;
    }
    if (!await _ensureDirectory(parent, create: false)) return null;
    final state = await _state(parent);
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
    if (!await _ensureDirectory(parent, create: true)) {
      throw const SubtitleStoragePathException('字幕目录不存在');
    }
    final state = await _state(parent);
    final name = policy.normalizeComponent(raw, sanitize: true);
    var candidate = name;
    var counter = 0;
    while (true) {
      if (!await _occupied(state, parent, candidate)) {
        final relative = _join(parent, candidate);
        await fs.directory(_absolute(relative)).create();
        _recordEntry(state, candidate, directory: true);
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

  /// Kikoeru-compatible overwrite: when the library already contains exactly
  /// one file with the same canonical name in the same work folder, a later
  /// import replaces that file in place. Duplicate names inside the same
  /// import batch, ambiguous legacy collisions, directories or links still
  /// fall back to the stable suffix allocation.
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

  Future<({String relative, bool overwrite})> _allocateFile(
    _DirectoryState state,
    String parent,
    String raw,
  ) async {
    final name = policy.normalizeComponent(raw, sanitize: true);
    final overwrite = _existingOverwriteTarget(state, parent, name);
    if (overwrite != null) {
      return (relative: overwrite, overwrite: true);
    }
    var candidate = name;
    var counter = 0;
    while (true) {
      if (!await _occupied(state, parent, candidate)) {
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

  SubtitleFileRecord _record(
    String relative,
    String displayName,
    int size, {
    DateTime? modifiedAt,
    bool updateExisting = false,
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
    );
  }

  Future<void> _queue(SubtitleFileRecord record) async {
    _records.add(record);
    if (_records.length >= chunkSize) await _flush();
  }

  Future<void> _flush() async {
    if (_records.isEmpty) return;
    final records = List<SubtitleFileRecord>.of(_records);
    _records.clear();
    await database.insertFiles(records);
  }

  Future<String> writeSubtitle(
    String parent,
    String rawFileName,
    List<int> bytes,
  ) async {
    if (!await _ensureDirectory(parent, create: false)) {
      throw const SubtitleStoragePathException('字幕目录不存在');
    }
    final state = await _state(parent);
    final allocation = await _allocateFile(state, parent, rawFileName);
    final relative = allocation.relative;
    final destination = _absolute(relative);
    await fs.file(destination).writeAsBytes(bytes);
    _createdOrTouched.add(relative);
    if (!allocation.overwrite) {
      _recordEntry(state, relative.split('/').last, directory: false);
    }
    _dbPaths.add(relative);
    await _queue(
      _record(
        relative,
        rawFileName,
        bytes.length,
        updateExisting: allocation.overwrite,
      ),
    );
    return destination;
  }

  Future<String> copySubtitle(
    File source,
    String parent, {
    String? name,
  }) async {
    if (!await _ensureDirectory(parent, create: false)) {
      throw const SubtitleStoragePathException('字幕目录不存在');
    }
    final state = await _state(parent);
    final rawName = name ?? fs.path.basename(source.path);
    final allocation = await _allocateFile(state, parent, rawName);
    final relative = allocation.relative;
    final destination = _absolute(relative);
    final size = await source.length();
    await source.copy(destination);
    _createdOrTouched.add(relative);
    if (!allocation.overwrite) {
      _recordEntry(state, relative.split('/').last, directory: false);
    }
    _dbPaths.add(relative);
    await _queue(
      _record(relative, rawName, size, updateExisting: allocation.overwrite),
    );
    return relative;
  }
}
