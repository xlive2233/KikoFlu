import 'dart:io' as io;
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:file/file.dart';

import 'subtitle_library_rules.dart';
import 'subtitle_zip_names.dart';

const int lazyMaxEntryBytes = 64 * 1024 * 1024;
const String lazyDirectoryName = '.kikoflu-lazy';
const String lazyArchiveDirectoryName = 'archives';
const String lazySafDirectoryName = 'saf';

/// A subtitle entry read directly from an app-owned ZIP without extracting it.
class LazyZipEntry {
  const LazyZipEntry({
    required this.index,
    required this.name,
    required this.localOffset,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.crc32,
    required this.method,
  });
  final int index;
  final String name;
  final int localOffset;
  final int compressedSize;
  final int uncompressedSize;
  final int crc32;
  final int method;
}

class LazyZipDirectory {
  const LazyZipDirectory({required this.entries, required this.errors});
  final List<LazyZipEntry> entries;
  final int errors;
}

/// Metadata stored in SQLite for a lazy ZIP entry. Kept isolate-friendly.
class LazyArchiveRef {
  const LazyArchiveRef({
    required this.archiveKey,
    required this.archiveEntry,
    required this.entryIndex,
    required this.localOffset,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.crc32,
    required this.method,
  });
  final String archiveKey;
  final String archiveEntry;
  final int entryIndex;
  final int localOffset;
  final int compressedSize;
  final int uncompressedSize;
  final int crc32;
  final int method;
}

abstract class _ByteSource {
  int get length;
  Uint8List readAt(int offset, int size);
  void close();
}

class _LocalByteSource implements _ByteSource {
  _LocalByteSource(String path) : _raf = io.File(path).openSync() {
    length = _raf.lengthSync();
  }
  final io.RandomAccessFile _raf;
  @override
  late final int length;
  @override
  Uint8List readAt(int offset, int size) {
    if (offset < 0 || size < 0 || offset + size > length) {
      throw const FormatException('ZIP 文件越界');
    }
    _raf.setPositionSync(offset);
    final bytes = _raf.readSync(size);
    if (bytes.length != size) throw const FormatException('ZIP 文件读取不完整');
    return bytes;
  }

  @override
  void close() => _raf.closeSync();
}

class _BytesByteSource implements _ByteSource {
  _BytesByteSource(List<int> data) : _bytes = Uint8List.fromList(data);
  final Uint8List _bytes;
  @override
  int get length => _bytes.length;
  @override
  Uint8List readAt(int offset, int size) {
    if (offset < 0 || size < 0 || offset + size > _bytes.length) {
      throw const FormatException('ZIP 文件越界');
    }
    return Uint8List.fromList(_bytes.sublist(offset, offset + size));
  }

  @override
  void close() {}
}

int _u16(Uint8List b, int o) => b[o] | (b[o + 1] << 8);
int _u32(Uint8List b, int o) =>
    ByteData.sublistView(b).getUint32(o, Endian.little);
int _u64(Uint8List b, int o) =>
    ByteData.sublistView(b).getUint64(o, Endian.little);

LazyZipDirectory _parseDirectory(
  _ByteSource source, {
  required SubtitleZipLegacyEncoding legacy,
}) {
  if (source.length < 22) throw const FormatException('ZIP 文件过小');
  final tailSize = min(source.length, 22 + 65535);
  final tail = source.readAt(source.length - tailSize, tailSize);
  var eocd = -1;
  for (var i = tail.length - 22; i >= 0; i--) {
    if (_u32(tail, i) == 0x06054b50 &&
        _u16(tail, i + 20) == tail.length - i - 22) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) throw const FormatException('找不到 ZIP 目录结尾');
  final eocdAbsolute = source.length - tailSize + eocd;
  var total = _u16(tail, eocd + 10);
  var cdSize = _u32(tail, eocd + 12);
  var cdOffset = _u32(tail, eocd + 16);
  if (total == 0xffff || cdSize == 0xffffffff || cdOffset == 0xffffffff) {
    if (eocdAbsolute < 20) throw const FormatException('ZIP64 定位器缺失');
    final locator = source.readAt(eocdAbsolute - 20, 20);
    if (_u32(locator, 0) != 0x07064b50) {
      throw const FormatException('ZIP64 定位器无效');
    }
    final zip64Offset = _u64(locator, 8);
    final record = source.readAt(zip64Offset, 56);
    if (_u32(record, 0) != 0x06064b50) {
      throw const FormatException('ZIP64 目录无效');
    }
    total = _u64(record, 32);
    cdSize = _u64(record, 40);
    cdOffset = _u64(record, 48);
  }
  if (cdSize < 0 || cdSize > 512 * 1024 * 1024) {
    throw const FormatException('ZIP 中央目录过大');
  }
  if (cdOffset < 0 || cdOffset + cdSize > source.length) {
    throw const FormatException('ZIP 中央目录越界');
  }
  final central = cdOffset == 0 && cdSize == 0
      ? Uint8List(0)
      : source.readAt(cdOffset, cdSize);
  final entries = <LazyZipEntry>[];
  var errors = 0;
  var pos = 0;
  var ordinal = 0;
  while (pos < central.length) {
    if (pos + 46 > central.length) {
      throw const FormatException('ZIP 中央目录截断');
    }
    if (_u32(central, pos) != 0x02014b50) {
      throw const FormatException('ZIP 中央目录签名错误');
    }
    final flags = _u16(central, pos + 8);
    final method = _u16(central, pos + 10);
    final crc = _u32(central, pos + 16);
    var compressed = _u32(central, pos + 20);
    var uncompressed = _u32(central, pos + 24);
    final nameLength = _u16(central, pos + 28);
    final extraLength = _u16(central, pos + 30);
    final commentLength = _u16(central, pos + 32);
    var diskStart = _u16(central, pos + 34);
    final external = _u32(central, pos + 38);
    var localOffset = _u32(central, pos + 42);
    final recordEnd = pos + 46 + nameLength + extraLength + commentLength;
    if (recordEnd > central.length) {
      throw const FormatException('ZIP 中央目录条目越界');
    }
    final rawName = Uint8List.fromList(
      central.sublist(pos + 46, pos + 46 + nameLength),
    );
    final extra = Uint8List.fromList(
      central.sublist(
        pos + 46 + nameLength,
        pos + 46 + nameLength + extraLength,
      ),
    );
    if (uncompressed == 0xffffffff ||
        compressed == 0xffffffff ||
        localOffset == 0xffffffff ||
        diskStart == 0xffff) {
      var ep = 0;
      while (ep + 4 <= extra.length) {
        final kind = _u16(extra, ep);
        final size = _u16(extra, ep + 2);
        final start = ep + 4;
        if (start + size > extra.length) break;
        if (kind == 1) {
          var q = start;
          if (uncompressed == 0xffffffff && q + 8 <= start + size) {
            uncompressed = _u64(extra, q);
            q += 8;
          }
          if (compressed == 0xffffffff && q + 8 <= start + size) {
            compressed = _u64(extra, q);
            q += 8;
          }
          if (localOffset == 0xffffffff && q + 8 <= start + size) {
            localOffset = _u64(extra, q);
            q += 8;
          }
          if (diskStart == 0xffff && q + 4 <= start + size) {
            diskStart = _u32(extra, q);
          }
          break;
        }
        ep = start + size;
      }
    }
    pos = recordEnd;
    ordinal++;
    try {
      if (flags & 1 != 0) throw const FormatException('不支持加密 ZIP 条目');
      final name = SubtitleZipNames.decode(
        rawName,
        flags,
        extra,
        legacy: legacy,
      );
      final mode = (external >> 16) & 0xffff;
      if ((mode & 0xf000) == 0xa000) {
        throw const FormatException('跳过符号链接');
      }
      if (name.endsWith('/')) continue;
      final lower = name.toLowerCase();
      if (!lower.endsWith('.zip') &&
          !SubtitleLibraryRules.extensions.any(lower.endsWith)) {
        continue;
      }
      if (uncompressed < 0 || uncompressed > lazyMaxEntryBytes) {
        throw const FormatException('字幕条目超过 64 MiB');
      }
      if (compressed < 0) throw const FormatException('ZIP 压缩大小无效');
      if (localOffset < 0 || localOffset + 30 > source.length) {
        throw const FormatException('ZIP 本地头越界');
      }
      entries.add(
        LazyZipEntry(
          index: ordinal,
          name: name,
          localOffset: localOffset,
          compressedSize: compressed,
          uncompressedSize: uncompressed,
          crc32: crc,
          method: method,
        ),
      );
    } catch (_) {
      errors++;
    }
  }
  return LazyZipDirectory(entries: entries, errors: errors);
}

LazyZipDirectory readLazyZipDirectoryLocal(
  String path, {
  SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
}) {
  final source = _LocalByteSource(path);
  try {
    return _parseDirectory(source, legacy: legacy);
  } finally {
    source.close();
  }
}

LazyZipDirectory readLazyZipDirectoryBytes(
  List<int> bytes, {
  SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
}) {
  final source = _BytesByteSource(bytes);
  try {
    return _parseDirectory(source, legacy: legacy);
  } finally {
    source.close();
  }
}

Uint8List _decodeZipData(
  Uint8List compressed,
  int method,
  int expectedSize,
  int expectedCrc,
) {
  Uint8List bytes;
  if (method == 0) {
    bytes = compressed;
  } else if (method == 8) {
    bytes = Uint8List.fromList(io.ZLibDecoder(raw: true).convert(compressed));
  } else {
    throw FormatException('不支持的 ZIP 压缩方式: $method');
  }
  if (bytes.length != expectedSize) {
    throw const FormatException('ZIP 字幕解压大小不符');
  }
  if ((getCrc32(bytes) & 0xffffffff) != (expectedCrc & 0xffffffff)) {
    throw const FormatException('ZIP 字幕 CRC 校验失败');
  }
  return bytes;
}

Uint8List readLazyZipEntryBytesLocal(String archivePath, LazyArchiveRef ref) {
  final source = _LocalByteSource(archivePath);
  try {
    final header = source.readAt(ref.localOffset, 30);
    if (_u32(header, 0) != 0x04034b50) {
      throw const FormatException('ZIP 本地文件头签名错误');
    }
    final nameLength = _u16(header, 26);
    final extraLength = _u16(header, 28);
    final dataOffset = ref.localOffset + 30 + nameLength + extraLength;
    final compressed = source.readAt(dataOffset, ref.compressedSize);
    return _decodeZipData(
      compressed,
      ref.method,
      ref.uncompressedSize,
      ref.crc32,
    );
  } finally {
    source.close();
  }
}

Uint8List readLazyZipEntryBytesFromArchive(
  List<int> archiveBytes,
  LazyArchiveRef ref,
) {
  final source = _BytesByteSource(archiveBytes);
  try {
    final header = source.readAt(ref.localOffset, 30);
    if (_u32(header, 0) != 0x04034b50) {
      throw const FormatException('ZIP 本地文件头签名错误');
    }
    final nameLength = _u16(header, 26);
    final extraLength = _u16(header, 28);
    final dataOffset = ref.localOffset + 30 + nameLength + extraLength;
    final compressed = source.readAt(dataOffset, ref.compressedSize);
    return _decodeZipData(
      compressed,
      ref.method,
      ref.uncompressedSize,
      ref.crc32,
    );
  } finally {
    source.close();
  }
}

class SubtitleLibraryLazyStore {
  SubtitleLibraryLazyStore({required this.rootPath, required this.fs});
  final String rootPath;
  final FileSystem fs;
  static final Random _random = Random.secure();

  String get directoryPath => fs.path.join(rootPath, lazyDirectoryName);
  String get archiveDirectoryPath =>
      fs.path.join(directoryPath, lazyArchiveDirectoryName);
  String get safDirectoryPath =>
      fs.path.join(directoryPath, lazySafDirectoryName);
  String archivePath(String key) => fs.path.join(archiveDirectoryPath, key);
  String safManifestPath(String key) =>
      fs.path.join(safDirectoryPath, '$key.json');

  String _newKey() {
    final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final salt = _random.nextInt(0x7fffffff).toRadixString(36);
    final salt2 = _random.nextInt(0x7fffffff).toRadixString(36);
    return '$stamp-$salt$salt2.zip';
  }

  Future<void> _ensureArchiveDirectory() async {
    await fs.directory(archiveDirectoryPath).create(recursive: true);
  }

  Future<String> storeFile(File source) async {
    await _ensureArchiveDirectory();
    final key = _newKey();
    final temp = fs.file(
      fs.path.join(archiveDirectoryPath, '.tmp-${_newKey()}'),
    );
    final destination = fs.file(archivePath(key));
    try {
      await source.copy(temp.path);
      await temp.rename(destination.path);
      return key;
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<String> storeBytes(List<int> bytes) async {
    await _ensureArchiveDirectory();
    final key = _newKey();
    final temp = fs.file(
      fs.path.join(archiveDirectoryPath, '.tmp-${_newKey()}'),
    );
    final destination = fs.file(archivePath(key));
    try {
      await temp.writeAsBytes(bytes, flush: false);
      await temp.rename(destination.path);
      return key;
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<void> prepareArchiveDirectory() => _ensureArchiveDirectory();
  String newArchiveKey() => _newKey();

  Future<String> adoptFile(File source) async {
    await _ensureArchiveDirectory();
    final key = _newKey();
    final destination = fs.file(archivePath(key));
    try {
      await source.rename(destination.path);
      return key;
    } catch (_) {
      await source.copy(destination.path);
      try {
        await source.delete();
      } catch (_) {
        // 缓存来源已复制，删除失败不影响惰性归档。
      }
      return key;
    }
  }

  Future<String> storeSafManifest(List<int> bytes) async {
    await fs.directory(safDirectoryPath).create(recursive: true);
    final token = _newKey().replaceAll('.zip', '');
    final temp = fs.file(fs.path.join(safDirectoryPath, '.tmp-$token.json'));
    final destination = fs.file(safManifestPath(token));
    try {
      await temp.writeAsBytes(bytes, flush: false);
      await temp.rename(destination.path);
      return token;
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<void> cleanupUnused(Set<String> referencedKeys) async {
    final dir = fs.directory(archiveDirectoryPath);
    if (await fs.type(dir.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      await for (final entry in dir.list(followLinks: false)) {
        if (entry is! File) continue;
        final name = fs.path.basename(entry.path);
        if (referencedKeys.contains(name)) continue;
        try {
          await entry.delete();
        } catch (_) {
          // 清理失败不影响索引；下次导入/删除会再次清理。
        }
      }
    }
    final safDir = fs.directory(safDirectoryPath);
    if (await fs.type(safDir.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      final referencedTokens = referencedKeys
          .where((key) => key.startsWith('saf:'))
          .map((key) => key.substring(4))
          .toSet();
      await for (final entry in safDir.list(followLinks: false)) {
        if (entry is! File) continue;
        final name = fs.path.basename(entry.path);
        final token = name.endsWith('.json')
            ? name.substring(0, name.length - 5)
            : name;
        if (referencedTokens.contains(token)) continue;
        try {
          await entry.delete();
        } catch (_) {
          // 同上。
        }
      }
    }
  }

  Future<void> clear() async {
    final dir = fs.directory(directoryPath);
    if (await fs.type(dir.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      await dir.delete(recursive: true);
    }
  }
}
