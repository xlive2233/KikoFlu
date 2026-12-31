import 'dart:io';
import 'dart:async';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_filex/open_filex.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/subtitle_library_service.dart';
import '../services/subtitle_library_tree.dart';
import '../providers/settings_provider.dart';
import '../widgets/text_preview_screen.dart';
import '../widgets/subtitle_library_content_view.dart';
import '../widgets/subtitle_library_file_list.dart';
import '../widgets/subtitle_library_folder_browser_dialog.dart';
import '../widgets/manual_subtitle_load_flow.dart';
import '../widgets/subtitle_library_guide_dialog.dart';
import '../widgets/subtitle_library_top_bar.dart';
import '../providers/audio_provider.dart';
import '../providers/lyric_provider.dart';
import '../utils/file_icon_utils.dart';
import '../utils/snackbar_util.dart';
import '../utils/subtitle_library_display.dart';
import '../../l10n/app_localizations.dart';
import '../widgets/confirmation_dialog.dart';
import '../widgets/common_input_dialog.dart';
import '../widgets/responsive_dialog.dart';
import '../widgets/floating_feed_toolbar.dart';
import '../widgets/settings_option_dialog.dart';
import '../widgets/radio_option_group.dart';
import '../utils/subtitle_library_messages.dart';

import '../services/subtitle_library_error_logger.dart';
import '../services/subtitle_library_tree_builder.dart';
import '../services/subtitle_library_directory_page.dart';
import 'package:path/path.dart' as p;
import '../services/subtitle_source_status.dart';
import '../widgets/subtitle_library_error_panel.dart';

/// 字幕库界面
class SubtitleLibraryScreen extends ConsumerStatefulWidget {
  const SubtitleLibraryScreen({
    super.key,
    this.toolbarTop = 8,
    this.collapsedToolbarTop,
    this.primaryToolbarVisible,
  });

  final double toolbarTop;
  final double? collapsedToolbarTop;
  final ValueListenable<bool>? primaryToolbarVisible;

  @override
  ConsumerState<SubtitleLibraryScreen> createState() =>
      _SubtitleLibraryScreenState();
}

class _SubtitleLibraryScreenState extends ConsumerState<SubtitleLibraryScreen> {
  List<Map<String, dynamic>> _files = [];
  bool _isLoading = true;
  String? _errorMessage;
  LibraryStats? _stats;
  bool _isSelectionMode = false;
  Future<void>? _loadFuture;
  final Set<String> _selectedPaths = {}; // 选中的文件/文件夹路径
  StreamSubscription<void>? _cacheUpdateSubscription;

  int _loadSeq = 0;
  bool _loadCancelled = false;
  int _loadProcessed = 0;
  int _loadTotal = 0;
  String? _progressText;
  SubtitleLibraryDiagnostics? _diagnostics;
  bool _diagnosticsLoading = false;
  String? _diagnosticsError;
  Object? _lastError;
  StackTrace? _lastStack;
  bool _largeLibraryDegraded = false;
  bool _allowLargeTree = false;
  final Map<String, SubtitleSourceStatus> _sourceStatuses =
      <String, SubtitleSourceStatus>{};
  int _sourceStatusSeq = 0;

  // 大库 SQL 分页模式：只保存当前目录/当前搜索页，不保留整棵文件树。
  bool _lazyLibraryMode = false;
  String _lazyRelativeDir = '';
  int _pageOffset = 0;
  int _pageSize = 100;
  bool _hasMore = false;
  bool _loadingMore = false;
  Object? _loadMoreError;
  bool _serverSearchMode = false;
  String _activeSearchQuery = '';
  int _searchOffset = 0;
  bool _hasMoreSearch = false;
  int _pageRequestSeq = 0;
  Timer? _searchDebounce;

  /// 超过该元数据行数时先返回诊断/降级页，避免在主线程一次性构建超大树。
  /// 这不是真分页；用户确认后仍可尝试分块整理。
  static const int largeLibraryThreshold = 50000;

  bool _importRunning = false;
  bool _importPanelExpanded = true;
  bool _importCancellationRequested = false;
  SubtitleImportProgress? _importProgress;
  SubtitleImportCancellationToken? _importCancellationToken;

  // 搜索相关
  bool _isSearching = false;
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  String _currentPath = '';
  String? _rootPath;

  @override
  void initState() {
    super.initState();
    _cacheUpdateSubscription = SubtitleLibraryService.onCacheUpdated.listen((
      _,
    ) {
      if (mounted) {
        _loadFiles();
      }
    });
    _loadFiles();
  }

  @override
  void dispose() {
    SubtitleLibraryErrorScope.active = false;
    _searchDebounce?.cancel();
    _cacheUpdateSubscription?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _toggleSelectionMode() {
    setState(() {
      _isSelectionMode = !_isSelectionMode;
      if (!_isSelectionMode) {
        _selectedPaths.clear();
      }
    });
  }

  void _selectAll() {
    setState(() {
      _selectedPaths.clear();
      _selectedPaths.addAll(SubtitleLibraryTree.collectPaths(_files));
    });
  }

  void _deselectAll() {
    setState(() {
      _selectedPaths.clear();
    });
  }

  Future<void> _openSubtitleLibraryFolder() async {
    try {
      final libraryDir =
          await SubtitleLibraryService.getSubtitleLibraryDirectory();
      final path = libraryDir.path;

      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        final uri = Uri.file(path);
        await launchUrl(uri);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            S
                .of(context)
                .openFolderFailed(subtitleStorageErrorText(S.of(context), e)),
          ),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _deleteSelectedItems() async {
    if (_selectedPaths.isEmpty) return;

    final selectedPaths = SubtitleLibraryTree.deletionTargets(
      _files,
      _selectedPaths,
    );
    if (selectedPaths.isEmpty) return;
    final totalCount = selectedPaths.length;

    final confirmed = await showCommonConfirmationDialog(
      context: context,
      title: S.of(context).confirmDelete,
      content: Text(
        [
          S.of(context).deleteSelectedConfirm(totalCount),
          if (selectedPaths.containsValue(true))
            S.of(context).deleteFolderContentsWarning,
        ].join('\n\n'),
      ),
      confirmLabel: S.of(context).delete,
      variant: ConfirmationDialogVariant.danger,
    );

    if (confirmed != true) return;

    int successCount = 0;
    for (final target in selectedPaths.entries) {
      final success = await SubtitleLibraryService.delete(
        target.key,
        directory: target.value,
      );
      if (success) successCount++;
    }

    if (!mounted) return;

    setState(() {
      _isSelectionMode = false;
      _selectedPaths.clear();
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          S.of(context).deletedNOfTotalItems(successCount, totalCount),
        ),
        backgroundColor: successCount > 0 ? Colors.green : Colors.red,
      ),
    );

    _loadFiles();
  }

  Future<void> _deleteAllSubtitles() async {
    final total = _stats?.totalFiles ?? 0;
    if (total == 0) {
      SnackBarUtil.showError(context, S.of(context).noSubtitleToDelete);
      return;
    }
    final confirmed = await showCommonConfirmationDialog(
      context: context,
      title: S.of(context).deleteAllSubtitles,
      content: Text(S.of(context).confirmDeleteAllSubtitles(total)),
      confirmLabel: S.of(context).delete,
      variant: ConfirmationDialogVariant.danger,
    );
    if (confirmed != true || !mounted) return;

    _showSimpleLoadingDialog(S.of(context).deletingAllSubtitles);
    int? deleted;
    try {
      deleted = await SubtitleLibraryService.deleteAllSubtitles();
    } finally {
      if (mounted) Navigator.of(context).pop();
    }
    if (!mounted) return;
    if (deleted == null) {
      SnackBarUtil.showError(context, S.of(context).deleteAllFailed);
      return;
    }
    await _loadFiles();
    if (mounted) {
      SnackBarUtil.showSuccess(
        context,
        S.of(context).deletedAllSubtitles(deleted),
      );
    }
  }

  Future<void> _exportAllSubtitles() async {
    final stats = _stats;
    if (stats == null || stats.totalFiles == 0) {
      SnackBarUtil.showError(context, S.of(context).noSubtitleToExport);
      return;
    }
    final confirmed = await showCommonConfirmationDialog(
      context: context,
      title: S.of(context).exportAllSubtitles,
      content: Text(
        S
            .of(context)
            .confirmExportAllSubtitles(stats.totalWorks, stats.totalFiles),
      ),
      confirmLabel: S.of(context).exportAsZip,
    );
    if (confirmed != true || !mounted) return;
    var dialogOpen = true;
    final updateProgress = _showExportProgressDialog(
      S.of(context).packingAllSubtitles,
      initialTotal: stats.totalFiles,
    );
    SubtitleLibraryExportArchive? archive;
    try {
      archive = await SubtitleLibraryService.exportAllSubtitles(
        onProgress: (completed, total) {
          if (dialogOpen) updateProgress(completed, total);
        },
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      dialogOpen = false;

      if (Platform.isAndroid || Platform.isIOS) {
        final box = context.findRenderObject() as RenderBox?;
        await Share.shareXFiles(
          [XFile(archive.file.path, mimeType: 'application/zip')],
          subject: archive.fileName,
          sharePositionOrigin: box != null
              ? box.localToGlobal(Offset.zero) & box.size
              : Rect.fromLTWH(0, 0, MediaQuery.sizeOf(context).width, 80),
        );
        if (mounted) {
          SnackBarUtil.showSuccess(
            context,
            S.of(context).exportedAllSubtitles(archive.exportedCount),
          );
        }
      } else {
        final saved = await FilePicker.platform.saveFile(
          dialogTitle: S.of(context).exportAllSubtitles,
          fileName: archive.fileName,
          type: FileType.custom,
          allowedExtensions: ['zip'],
        );
        if (saved == null) return;
        await archive.file.copy(saved);
        if (mounted) {
          SnackBarUtil.showSuccess(context, S.of(context).exportSuccess(saved));
        }
      }
    } catch (e) {
      if (dialogOpen && mounted) Navigator.of(context).pop();
      if (mounted) {
        SnackBarUtil.showError(
          context,
          e is StateError
              ? S.of(context).exportFailed(e.message.toString())
              : S.of(context).exportFailed(e.toString()),
        );
      }
    } finally {
      await archive?.dispose();
    }
  }

  Future<void> _loadFiles({bool forceRefresh = false}) async {
    if (!mounted) return;
    final current = _loadFuture;
    if (current != null) {
      await current;
      if (!mounted) return;
      if (!forceRefresh) return;
      return _loadFiles(forceRefresh: true);
    }

    final requestId = ++_loadSeq;
    _loadCancelled = false;
    _sourceStatusSeq++;
    final future = _performLoad(requestId, forceRefresh: forceRefresh);
    _loadFuture = future;
    try {
      await future;
    } finally {
      if (identical(_loadFuture, future)) _loadFuture = null;
    }
  }

  void _cancelLoad() {
    _loadCancelled = true;
  }

  Future<void> _retryLoad() async {
    _allowLargeTree = false;
    await _loadFiles();
  }

  Future<void> _performLoad(
    int requestId, {
    required bool forceRefresh,
  }) async {
    if (!mounted) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
      _largeLibraryDegraded = false;
      _progressText = '正在读取字幕索引…';
      _loadProcessed = 0;
      _loadTotal = 0;
      _diagnosticsError = null;
    });

    if (forceRefresh && _lazyLibraryMode) {
      try {
        await SubtitleLibraryService.clearCache();
      } catch (_) {
        // 重扫失败时继续使用现有索引；错误会在分页查询/诊断中体现。
      }
    }

    SubtitleLibraryDiagnostics? diagnostics;
    try {
      final loadedDiagnostics =
          await SubtitleLibraryService.getLibraryDiagnostics();
      diagnostics = loadedDiagnostics;
      if (mounted && requestId == _loadSeq) {
        setState(() {
          _diagnostics = loadedDiagnostics;
          final libraryStats =
              LibraryStats.fromDiagnostics(loadedDiagnostics);
          if (libraryStats != null) {
            _stats = libraryStats;
          }
        });
      }
    } catch (_) {
      // 计数失败不阻止后续读取；错误页会显示“未知”。
    }

    if (!mounted || requestId != _loadSeq) return;

    final rowCount = diagnostics?.fileCount;
    final useLazyPagination = rowCount != null &&
        rowCount > largeLibraryThreshold &&
        !_allowLargeTree;

    if (useLazyPagination) {
      await _openLazyDirectory(
        _currentPath == _rootPath || _rootPath == null
            ? (_rootPath ?? await SubtitleLibraryService.getSubtitleLibraryDirectory().then((d) => d.path))
            : _currentPath,
        requestId: requestId,
        diagnostics: diagnostics,
        reset: true,
      );
      return;
    }

    try {
      final result = await SubtitleLibraryService.getSubtitleFiles(
        forceRefresh: forceRefresh,
        isCancelled: () =>
            !mounted || requestId != _loadSeq || _loadCancelled,
        onTreeProgress: (processed, total) {
          if (!mounted || requestId != _loadSeq) return;
          setState(() {
            _loadProcessed = processed;
            _loadTotal = total;
            _progressText = '正在分块整理字幕库：$processed/$total';
          });
        },
      );

      if (!mounted || requestId != _loadSeq) return;

      final stats = LibraryStats.fromDatabase(result.stats);
      setState(() {
        if (_rootPath != result.root) {
          _rootPath = result.root;
          _currentPath = result.root;
          _selectedPaths.clear();
          _isSelectionMode = false;
        }
        _files = result.files;
        _stats = stats;
        _isLoading = false;
        _largeLibraryDegraded = false;
        _lazyLibraryMode = false;
        _serverSearchMode = false;
        _hasMore = false;
        _hasMoreSearch = false;
        _loadMoreError = null;
        _progressText = null;
      });
      unawaited(_detectVisibleSources(requestId));

      if (forceRefresh && result.conflicts) {
        SnackBarUtil.showWarning(
          context,
          S.of(context).subtitleLibraryPathConflict,
        );
      }
    } on SubtitleLibraryLoadCancelledException {
      return;
    } catch (error, stack) {
      await SubtitleLibraryErrorLogger.instance.log(
        error,
        stack,
        context: 'subtitle_library_load',
        diagnostics: diagnostics?.toLogMap(),
      );
      if (!mounted || requestId != _loadSeq) return;
      final isLargeLibrary = diagnostics?.fileCount != null &&
          diagnostics!.fileCount! > largeLibraryThreshold;
      final protection = isLargeLibrary
          ? SubtitleLibraryLargeLibraryProtection(
              rowCount: diagnostics.fileCount,
              workCount: diagnostics.workCount,
              databaseBytes: diagnostics.databaseBytes,
              lazyArchiveDirectoryExists: diagnostics.archiveDirectoryExists,
              lazyArchiveFileCount: diagnostics.archiveFileCount,
              currentDirectory: _lazyRelativeDir,
              pageOffset: _pageOffset,
              pageSize: _pageSize,
              cause: error,
            )
          : null;
      setState(() {
        _errorMessage = isLargeLibrary
            ? '大库分页加载失败，字幕索引仍保留。可复制诊断信息后重试；不会删除数据库、字幕文件或归档。'
            : '字幕库打开失败，字幕索引仍保留。可复制诊断信息后重试；不会删除数据库、字幕文件或归档。';
        _isLoading = false;
        _progressText = null;
        _largeLibraryDegraded = isLargeLibrary;
        _lastError = protection ?? error;
        _lastStack = stack;
        _diagnostics = diagnostics;
      });
    }
  }

  Widget _buildRootSummary(BuildContext context) {
    final stats = _stats;
    if (stats == null) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final mutedColor = theme.colorScheme.onSurfaceVariant.withValues(
      alpha: 0.8,
    );
    final primaryStyle = theme.textTheme.labelMedium?.copyWith(
      color: mutedColor,
    );
    final secondaryStyle = theme.textTheme.labelSmall?.copyWith(
      color: mutedColor,
    );
    final showSize = stats.sizeAvailable && stats.totalSize > 0;

    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: S.of(context).subtitleLibraryRootWorkFileSummary(
              stats.totalWorks,
              stats.totalFiles,
            ),
            style: primaryStyle,
          ),
          if (showSize) ...[
            TextSpan(text: '  ·  ', style: secondaryStyle),
            TextSpan(
              text: S.of(context).subtitleLibraryRootSizeSummary(
                stats.sizeFormatted,
              ),
              style: secondaryStyle,
            ),
          ],
        ],
      ),
    );
  }

  String _relativeLibraryPath(String absolutePath) {
    final root = _rootPath;
    if (root == null || root.isEmpty) return '';
    var relative = p.relative(absolutePath, from: root).replaceAll('\\', '/');
    if (relative == '.') return '';
    final parts = relative
        .split('/')
        .where((part) => part.isNotEmpty && part != '.')
        .toList();
    if (parts.any((part) => part == '..')) return '';
    return parts.join('/');
  }

  Future<void> _openLazyDirectory(
    String absolutePath, {
    required int requestId,
    SubtitleLibraryDiagnostics? diagnostics,
    bool reset = true,
    bool append = false,
  }) async {
    final pageRequestId = ++_pageRequestSeq;
    if (!mounted || requestId != _loadSeq) return;
    final root = _rootPath ??
        (await SubtitleLibraryService.getSubtitleLibraryDirectory()).path;
    _rootPath = root;
    final relativeDir = _relativeLibraryPath(absolutePath);

    if (!append) {
      setState(() {
        _isLoading = true;
        _errorMessage = null;
        _loadMoreError = null;
        _progressText = '正在读取当前目录…';
        _currentPath = absolutePath;
        _lazyRelativeDir = relativeDir;
        _lazyLibraryMode = true;
        _serverSearchMode = false;
        _pageOffset = 0;
        _hasMore = false;
        _searchOffset = 0;
        _hasMoreSearch = false;
      });
    } else {
      setState(() {
        _loadingMore = true;
        _loadMoreError = null;
      });
    }

    try {
      final page = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: relativeDir,
        limit: _pageSize,
        offset: append ? _pageOffset : 0,
      );
      if (!mounted ||
          requestId != _loadSeq ||
          pageRequestId != _pageRequestSeq) {
        return;
      }

      final nextOffset = (append ? _pageOffset : 0) + page.items.length;
      final nextDiagnostics = (diagnostics ?? _diagnostics)?.copyWith(
        currentDirectory: page.relativeDir,
        pageOffset: nextOffset,
        pageSize: page.limit,
        hasMore: page.hasMore,
        paginationMode: 'SQL 分页：当前目录直接子项',
      );
      setState(() {
        if (append) {
          _files.addAll(page.items);
        } else {
          _files = page.items;
        }
        _rootPath = page.rootPath;
        _currentPath = absolutePath;
        _lazyRelativeDir = page.relativeDir;
        _pageSize = page.limit;
        _pageOffset = nextOffset;
        _hasMore = page.hasMore;
        _isLoading = false;
        _loadingMore = false;
        _progressText = null;
        _largeLibraryDegraded = false;
        _diagnostics = nextDiagnostics;
        if (!append) {
          _selectedPaths.clear();
          _isSelectionMode = false;
        }
      });
      unawaited(_detectVisibleSources(requestId, page.items));
    } on SubtitleLibraryLoadCancelledException {
      return;
    } catch (error, stack) {
      await SubtitleLibraryErrorLogger.instance.log(
        error,
        stack,
        context: 'subtitle_library_directory_page',
        diagnostics: (diagnostics ?? _diagnostics)?.toLogMap(),
      );
      if (!mounted ||
          requestId != _loadSeq ||
          pageRequestId != _pageRequestSeq) {
        return;
      }
      setState(() {
        _isLoading = false;
        _loadingMore = false;
        _progressText = null;
        if (append) {
          _loadMoreError = error;
        } else {
          _largeLibraryDegraded = true;
          _errorMessage = '当前目录分页加载失败，字幕索引仍保留。可复制诊断信息后重试。';
          _lastError = SubtitleLibraryLargeLibraryProtection(
            rowCount: diagnostics?.fileCount,
            workCount: diagnostics?.workCount,
            databaseBytes: diagnostics?.databaseBytes,
            lazyArchiveDirectoryExists: diagnostics?.archiveDirectoryExists,
            lazyArchiveFileCount: diagnostics?.archiveFileCount,
            currentDirectory: relativeDir,
            pageOffset: _pageOffset,
            pageSize: _pageSize,
            cause: error,
          );
          _lastStack = stack;
          _diagnostics = diagnostics ?? _diagnostics;
        }
      });
    }
  }

  Future<void> _loadMoreCurrent() async {
    if (_isSearching) {
      await _loadMoreSearch();
      return;
    }
    if (!_lazyLibraryMode ||
        _loadingMore ||
        !_hasMore ||
        _loadMoreError != null) {
      return;
    }
    await _openLazyDirectory(
      _currentPath,
      requestId: _loadSeq,
      diagnostics: _diagnostics,
      append: true,
    );
  }

  Future<void> _startServerSearch(String rawQuery) async {
    final query = rawQuery.trim();
    final requestId = _loadSeq;
    final pageRequestId = ++_pageRequestSeq;
    if (!mounted || requestId != _loadSeq) return;

    if (query.isEmpty) {
      await _exitServerSearch();
      return;
    }

    setState(() {
      _isSearching = true;
      _serverSearchMode = true;
      _activeSearchQuery = query;
      _searchOffset = 0;
      _hasMoreSearch = false;
      _loadMoreError = null;
      _files = const [];
      _isLoading = true;
      _progressText = '正在搜索字幕索引…';
    });

    try {
      final items = await SubtitleLibraryService.searchLibraryFilesPage(
        query: query,
        limit: _pageSize,
        offset: 0,
      );
      if (!mounted ||
          requestId != _loadSeq ||
          pageRequestId != _pageRequestSeq) {
        return;
      }
      setState(() {
        _files = items;
        _searchOffset = items.length;
        _hasMoreSearch = items.length == _pageSize;
        _isLoading = false;
        _progressText = null;
        _diagnostics = _diagnostics?.copyWith(
          currentDirectory: _lazyRelativeDir,
          pageOffset: _searchOffset,
          pageSize: _pageSize,
          hasMore: _hasMoreSearch,
          paginationMode: 'SQL 搜索分页：文件名/相对路径',
        );
      });
      unawaited(_detectVisibleSources(requestId, items));
    } catch (error, stack) {
      await SubtitleLibraryErrorLogger.instance.log(
        error,
        stack,
        context: 'subtitle_library_search_page',
        diagnostics: _diagnostics?.toLogMap(),
      );
      if (!mounted ||
          requestId != _loadSeq ||
          pageRequestId != _pageRequestSeq) {
        return;
      }
      setState(() {
        _isLoading = false;
        _progressText = null;
        _errorMessage = '搜索失败，可复制诊断信息后重试。';
        _lastError = error;
        _lastStack = stack;
      });
    }
  }

  Future<void> _loadMoreSearch() async {
    if (!_serverSearchMode ||
        _loadingMore ||
        !_hasMoreSearch ||
        _loadMoreError != null ||
        _activeSearchQuery.isEmpty) {
      return;
    }
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final items = await SubtitleLibraryService.searchLibraryFilesPage(
        query: _activeSearchQuery,
        limit: _pageSize,
        offset: _searchOffset,
      );
      if (!mounted) return;
      setState(() {
        _files.addAll(items);
        _searchOffset += items.length;
        _hasMoreSearch = items.length == _pageSize;
        _loadingMore = false;
      });
      unawaited(_detectVisibleSources(_loadSeq, items));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _loadMoreError = error;
      });
    }
  }

  Future<void> _exitServerSearch() async {
    if (!_lazyLibraryMode) {
      setState(() {
        _isSearching = false;
        _serverSearchMode = false;
        _searchQuery = '';
        _activeSearchQuery = '';
        _searchController.clear();
      });
      return;
    }
    setState(() {
      _isSearching = false;
      _serverSearchMode = false;
      _searchQuery = '';
      _activeSearchQuery = '';
      _searchController.clear();
      _files = const [];
    });
    await _openLazyDirectory(
      _currentPath,
      requestId: _loadSeq,
      diagnostics: _diagnostics,
      reset: true,
    );
  }

  Future<void> _onSearchChanged(String value) async {
    setState(() => _searchQuery = value);
    if (!_lazyLibraryMode) return;
    _searchDebounce?.cancel();
    final query = value.trim();
    if (query.isEmpty) {
      _searchDebounce = Timer(const Duration(milliseconds: 180), _exitServerSearch);
      return;
    }
    _searchDebounce = Timer(
      const Duration(milliseconds: 280),
      () => _startServerSearch(query),
    );
  }

  Future<void> _refreshDiagnostics() async {
    if (_diagnosticsLoading) return;
    setState(() {
      _diagnosticsLoading = true;
      _diagnosticsError = null;
    });
    try {
      final diagnostics = await SubtitleLibraryService.getLibraryDiagnostics(
        countArchiveFiles: true,
        isCancelled: () => !mounted || _loadCancelled,
      );
      if (mounted) {
        setState(() {
          _diagnostics = diagnostics;
          final libraryStats = LibraryStats.fromDiagnostics(diagnostics);
          if (libraryStats != null) {
            _stats = libraryStats;
          }
        });
      }
    } on SubtitleLibraryLoadCancelledException {
      return;
    } catch (error) {
      if (mounted) {
        setState(() => _diagnosticsError = error.runtimeType.toString());
      }
    } finally {
      if (mounted) setState(() => _diagnosticsLoading = false);
    }
  }

  String _currentReport() {
    return SubtitleLibraryErrorLogger.instance.buildReport(
      _lastError,
      _lastStack,
      context: 'subtitle_library_error_page',
      diagnostics: _diagnostics?.toLogMap(),
    );
  }

  Future<void> _showPossibleCauses() async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('可能原因'),
        content: const Text(
          '1. 导入时的 ZIP 归档或 SAF 来源文件夹被手动删除、清理或移动。\n'
          '2. 字幕库行数较多，主线程整理或 SQLite 读取耗时过长。\n'
          '3. 数据库文件或应用存储暂时不可读。\n\n'
          '本次热修不会卸载、清除应用数据、删除字幕库数据库或自动删除归档。'
          '若列表仍显示索引但提示原文件缺失，可重新导入同一相对路径；确认不再保留后，再手动移除该条索引。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Widget? _buildDiagnosticBody() {
    if (_isLoading) return null;

    if (_largeLibraryDegraded && _errorMessage == null) {
      final protection = _lastError is SubtitleLibraryLargeLibraryProtection
          ? _lastError as SubtitleLibraryLargeLibraryProtection
          : null;
      return SubtitleLibraryErrorPanel(
        isWarning: true,
        title: '字幕库较大，已停止一次性建树',
        message: protection?.toString() ??
            '记录数超过阈值，已停止一次性建树；当前可复制诊断信息，或在确认设备性能后手动尝试完整整理。',
        diagnostics: _diagnostics,
        diagnosticsLoading: _diagnosticsLoading,
        diagnosticsError: _diagnosticsError,
        retryLabel: '尝试分块整理',
        onRetry: () {
          setState(() {
            _allowLargeTree = true;
            _largeLibraryDegraded = false;
          });
          _loadFiles();
        },
        onRefreshDiagnostics: _refreshDiagnostics,
        onViewCauses: _showPossibleCauses,
        report: _currentReport(),
      );
    }

    if (_errorMessage != null || _lastError != null) {
      return SubtitleLibraryErrorPanel(
        title: '字幕库暂时无法打开',
        message: _errorMessage ?? '发生未知异常，请复制诊断信息。',
        diagnostics: _diagnostics,
        diagnosticsLoading: _diagnosticsLoading,
        diagnosticsError: _diagnosticsError,
        onRetry: _retryLoad,
        onRefreshDiagnostics: _refreshDiagnostics,
        onViewCauses: _showPossibleCauses,
        report: _currentReport(),
      );
    }
    return null;
  }

  Future<void> _detectVisibleSources(
    int requestId, [
    List<Map<String, dynamic>>? targetItems,
  ]) async {
    if (!mounted || requestId != _loadSeq || _files.isEmpty) return;
    final current = targetItems ?? _getCurrentFiles();
    final files = current
        .where((item) => item['type'] != 'folder')
        .take(_pageSize)
        .toList();
    if (files.isEmpty) return;

    final statusSeq = ++_sourceStatusSeq;
    var next = 0;
    Future<void> worker() async {
      while (next < files.length) {
        if (!mounted ||
            requestId != _loadSeq ||
            statusSeq != _sourceStatusSeq) {
          return;
        }
        final index = next++;
        final item = files[index];
        final path = item['path'] as String? ?? '';
        final relativePath = item['relativePath'] as String?;
        if (path.isEmpty || relativePath == null || _rootPath == null) continue;

        if (mounted) {
          setState(() {
            _sourceStatuses[path] =
                const SubtitleSourceStatus.checking();
          });
        }
        final status = await SubtitleLibraryService.checkSourceStatus(
          relativePath: relativePath,
          rootPath: _rootPath!,
          hasContent: item['hasContent'] == true,
          archiveKey: item['archiveKey']?.toString(),
        );
        if (mounted &&
            requestId == _loadSeq &&
            statusSeq == _sourceStatusSeq) {
          setState(() => _sourceStatuses[path] = status);
        }
      }
    }

    await Future.wait(List<Future<void>>.generate(6, (_) => worker()));
  }

  Future<void> _removeMissingIndex(String path) async {
    final confirmed = await showCommonConfirmationDialog(
      context: context,
      title: '移除这条字幕索引？',
      content: const Text(
        '仅移除当前字幕库中的索引记录；不会删除其他字幕、数据库或归档目录。'
        '若原文件仍在，之后重新导入同一相对路径即可恢复。',
      ),
      confirmLabel: '移除索引',
      variant: ConfirmationDialogVariant.danger,
    );
    if (confirmed != true || !mounted) return;
    final success = await SubtitleLibraryService.delete(path, directory: false);
    if (!mounted) return;
    if (success) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已移除该条索引')),
      );
      await _loadFiles();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('索引移除失败，请复制诊断信息后重试')),
      );
    }
  }

  Future<void> _importFile() async {
    // 显示简单的加载对话框（单文件导入通常很快）
    _showSimpleLoadingDialog(S.of(context).importingSubtitleFile);

    final result = await SubtitleLibraryService.importSubtitleFile();

    if (!mounted) return;

    // 关闭加载对话框
    Navigator.of(context).pop();
    if (result.status == SubtitleImportStatus.cancelled) return;

    if (result.success) {
      // 先刷新界面
      await _loadFiles();

      // 等待界面更新完成后再显示提示
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            SnackBarUtil.showSuccess(
              context,
              subtitleImportMessage(S.of(context), result),
            );
          }
        });
      }
    } else {
      if (mounted) {
        SnackBarUtil.showError(
          context,
          subtitleImportMessage(S.of(context), result),
        );
      }
    }
  }

  void _showSimpleLoadingDialog(String message) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(message),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _importFolder() async {
    if (_importRunning) {
      setState(() => _importPanelExpanded = true);
      return;
    }
    await _runLibraryImport((onProgress, token) {
      return SubtitleLibraryService.importFolder(
        onProgressDetails: onProgress,
        cancellationToken: token,
        selectLegacyEncoding: _selectLegacyEncoding,
      );
    });
  }

  Future<void> _importArchive() async {
    if (_importRunning) {
      setState(() => _importPanelExpanded = true);
      return;
    }
    await _runLibraryImport((onProgress, token) {
      return SubtitleLibraryService.importArchive(
        onProgressDetails: onProgress,
        cancellationToken: token,
        selectLegacyEncoding: _selectLegacyEncoding,
      );
    });
  }

  Future<void> _runLibraryImport(
    Future<ImportResult> Function(
      void Function(SubtitleImportProgress progress) onProgress,
      SubtitleImportCancellationToken token,
    )
    task,
  ) async {
    final token = SubtitleImportCancellationToken();
    if (!mounted) return;
    setState(() {
      _importRunning = true;
      _importPanelExpanded = true;
      _importCancellationRequested = false;
      _importProgress = null;
      _importCancellationToken = token;
    });

    ImportResult? result;
    try {
      result = await task((progress) {
        if (!mounted) return;
        setState(() => _importProgress = progress);
      }, token);
    } finally {
      if (mounted) {
        setState(() {
          _importRunning = false;
          _importCancellationRequested = false;
          _importCancellationToken = null;
        });
      }
    }
    if (!mounted) return;
    final outcome = result;

    // 导入期间卡片已经增量展示入库数；结束后仍重建文件树和底部统计。
    await _loadFiles();
    if (!mounted) return;

    final progress = _importProgress;
    if (outcome.status == SubtitleImportStatus.cancelled) {
      if (progress != null &&
          (progress.files > 0 || progress.persistedFiles > 0)) {
        SnackBarUtil.showWarning(
          context,
          S.of(context).subtitleImportCancelled,
        );
      }
      return;
    }

    if (outcome.success) {
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            SnackBarUtil.showSuccess(
              context,
              subtitleImportMessage(S.of(context), outcome),
            );
          }
        });
      }
    } else {
      if (mounted) {
        SnackBarUtil.showError(
          context,
          subtitleImportMessage(S.of(context), outcome),
        );
      }
    }
  }

  void _requestCancelImport() {
    final token = _importCancellationToken;
    if (token == null || _importCancellationRequested) return;
    token.cancel();
    setState(() => _importCancellationRequested = true);
  }

  String _formatImportBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }

  Widget _buildImportStatusCard() {
    final progress = _importProgress;
    final stopping = _importCancellationRequested;
    final theme = Theme.of(context);
    final scannedText = progress == null
        ? S.of(context).subtitleImportPreparing
        : S
              .of(context)
              .subtitleImportScanned(
                progress.files,
                _formatImportBytes(progress.bytes),
              );
    final persistedText = progress == null
        ? ''
        : S
              .of(context)
              .subtitleImportPersisted(
                progress.persistedFiles,
                _formatImportBytes(progress.persistedBytes),
              );
    final worksText = progress == null
        ? ''
        : S.of(context).subtitleImportWorks(progress.works);

    return Card(
      margin: EdgeInsets.zero,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: _importPanelExpanded
              ? null
              : () => setState(() => _importPanelExpanded = true),
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            child: _importPanelExpanded
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              stopping
                                  ? S.of(context).subtitleImportStopping
                                  : S.of(context).subtitleImportRunning,
                              style: theme.textTheme.titleSmall,
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: S.of(context).subtitleImportMinimize,
                            onPressed: () =>
                                setState(() => _importPanelExpanded = false),
                            icon: const Icon(Icons.keyboard_arrow_down),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        [
                          if (worksText.isNotEmpty) worksText,
                          scannedText,
                        ].join('　'),
                        style: theme.textTheme.bodySmall,
                      ),
                      if (persistedText.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          persistedText,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.primary,
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      const LinearProgressIndicator(minHeight: 3),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: stopping ? null : _requestCancelImport,
                          child: Text(S.of(context).subtitleImportCancel),
                        ),
                      ),
                    ],
                  )
                : Row(
                    children: [
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          progress == null
                              ? S.of(context).subtitleImportRunning
                              : '${S.of(context).subtitleImportWorks(progress.works)} · '
                                    '${S.of(context).subtitleImportScanned(progress.files, _formatImportBytes(progress.bytes))}',
                          style: theme.textTheme.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Icon(Icons.expand_less, size: 20),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  Future<SubtitleZipLegacyEncoding?> _selectLegacyEncoding() async {
    if (!mounted) return null;
    final l10n = S.of(context);
    return showDialog<SubtitleZipLegacyEncoding>(
      context: context,
      builder: (dialogContext) => CommonOptionDialog<SubtitleZipLegacyEncoding>(
        title: l10n.subtitleZipEncodingTitle,
        description: l10n.subtitleZipEncodingDescription,
        value: null,
        autoClose: false,
        options: [
          RadioOption(
            value: SubtitleZipLegacyEncoding.utf8,
            title: Text(l10n.subtitleZipEncodingUtf8),
          ),
          RadioOption(
            value: SubtitleZipLegacyEncoding.cp437,
            title: Text(l10n.subtitleZipEncodingCp437),
          ),
          RadioOption(
            value: SubtitleZipLegacyEncoding.gbk,
            title: Text(l10n.subtitleZipEncodingGbk),
          ),
          const RadioOption(
            value: SubtitleZipLegacyEncoding.shiftJis,
            title: Text('Shift-JIS'),
          ),
        ],
        onChanged: (value) {
          Navigator.of(dialogContext).pop(value);
          return true;
        },
      ),
    );
  }

  void Function(int completed, int total) _showExportProgressDialog(
    String message, {
    int initialTotal = 0,
  }) {
    final ValueNotifier<(int, int)> progressNotifier = ValueNotifier((
      0,
      initialTotal,
    ));
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: ValueListenableBuilder<(int, int)>(
            valueListenable: progressNotifier,
            builder: (context, progress, child) {
              final done = progress.$1;
              final total = progress.$2;
              final percent = total > 0
                  ? (done * 100 ~/ total).clamp(0, 100)
                  : 0;
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(message, textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  LinearProgressIndicator(
                    value: total > 0 ? done / total : null,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    total > 0 ? '$done / $total ($percent%)' : '$done',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    return (int completed, int total) {
      if (total > 0) progressNotifier.value = (completed, total);
    };
  }

  void _showImportOptions() {
    showBottomSheetMenu(
      context: context,
      children: [
        ListTile(
          leading: const Icon(Icons.insert_drive_file),
          title: Text(S.of(context).importSubtitleFile),
          subtitle: Text(S.of(context).supportedSubtitleFormats),
          onTap: () {
            Navigator.pop(context);
            _importFile();
          },
        ),
        // iOS 不支持文件夹选择器
        if (!Platform.isIOS)
          ListTile(
            leading: const Icon(Icons.folder),
            title: Text(S.of(context).importFolder),
            subtitle: Text(S.of(context).importFolderDesc),
            onTap: () {
              Navigator.pop(context);
              _importFolder();
            },
          ),
        ListTile(
          leading: const Icon(Icons.archive),
          title: Text(S.of(context).importArchive),
          subtitle: Text(S.of(context).importArchiveDesc),
          onTap: () {
            Navigator.pop(context);
            _importArchive();
          },
        ),
      ],
    );
  }

  void _showLibraryInfoDialog() {
    showDialog(
      context: context,
      builder: (context) => const SubtitleLibraryGuideDialog(),
    );
  }

  void _showFileOptions(Map<String, dynamic> item, String path) {
    showBottomSheetMenu(
      context: context,
      children: [
        if (item['type'] == 'text' &&
            FileIconUtils.isLyricFile(item['title'] ?? ''))
          ListTile(
            leading: const Icon(Icons.subtitles, color: Colors.orange),
            title: Text(S.of(context).loadAsSubtitle),
            onTap: () {
              Navigator.pop(context);
              _loadLyricManually(item);
            },
          ),
        if (item['type'] == 'text')
          ListTile(
            leading: const Icon(Icons.visibility),
            title: Text(S.of(context).preview),
            onTap: () {
              Navigator.pop(context);
              _previewFile(path);
            },
          ),
        ListTile(
          leading: const Icon(Icons.open_in_new),
          title: Text(S.of(context).open),
          onTap: () {
            Navigator.pop(context);
            _openFile(path);
          },
        ),
        ListTile(
          leading: const Icon(Icons.drive_file_move),
          title: Text(S.of(context).moveTo),
          onTap: () {
            Navigator.pop(context);
            _moveItem(item);
          },
        ),
        ListTile(
          leading: const Icon(Icons.edit),
          title: Text(S.of(context).rename),
          onTap: () {
            Navigator.pop(context);
            _renameItem(item);
          },
        ),
        ListTile(
          leading: const Icon(Icons.delete, color: Colors.red),
          title: Text(
            S.of(context).delete,
            style: const TextStyle(color: Colors.red),
          ),
          onTap: () {
            Navigator.pop(context);
            _deleteItem(item);
          },
        ),
      ],
    );
  }

  Future<void> _previewFile(String path) async {
    try {
      if (!mounted) return;

      final sourceStatus = _sourceStatuses[path];
      if (sourceStatus?.isMissing ?? false) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('原文件已缺失'),
            content: const Text(
              '字幕索引仍保留，但原文件或归档已被删除。可重新导入字幕；若确认不再保留，也可以在确认后移除该条索引。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('知道了'),
              ),
              TextButton(
                onPressed: () {
                  Navigator.of(context).pop();
                  _removeMissingIndex(path);
                },
                child: const Text('移除该条索引'),
              ),
            ],
          ),
        );
        return;
      }

      // 使用 file:// 协议作为本地文件的 URL
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (context) => TextPreviewScreen(
            title: path.split(Platform.pathSeparator).last,
            textUrl: Uri.file(path).toString(),
            workId: null,
            onSavedToLibrary: _loadFiles,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(S.of(context).previewFailed(e.toString())),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _openFile(String path) async {
    try {
      await OpenFilex.open(path);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(S.of(context).openFailed(e.toString())),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _renameItem(Map<String, dynamic> item) async {
    final newName = await showCommonTextInputDialog(
      context,
      title: S.of(context).rename,
      labelText: S.of(context).newName,
      confirmLabel: S.of(context).confirm,
      initialValue: item['title'] as String? ?? '',
      icon: Icons.drive_file_rename_outline,
    );

    final normalizedName = newName;
    if (normalizedName == null ||
        normalizedName.isEmpty ||
        normalizedName == item['title']) {
      return;
    }

    final success = await SubtitleLibraryService.rename(
      item['path'],
      normalizedName,
    );

    if (!mounted) return;

    if (success) {
      // 先刷新界面
      await _loadFiles();

      // 等待界面更新完成后再显示提示
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(S.of(context).renameSuccess),
                backgroundColor: Colors.green,
              ),
            );
          }
        });
      }
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(S.of(context).renameFailed),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<void> _deleteItem(Map<String, dynamic> item) async {
    final isFolder = item['type'] == 'folder';
    final title = isFolder
        ? localizedSubtitleFolderTitle(context, item['title'])
        : item['title'];
    final content = isFolder
        ? '${S.of(context).deleteItemConfirm(title)}\n\n${S.of(context).deleteFolderContentsWarning}'
        : S.of(context).deleteItemConfirm(title);

    final confirmed = await showCommonConfirmationDialog(
      context: context,
      title: S.of(context).confirmDelete,
      content: Text(content),
      confirmLabel: S.of(context).delete,
      variant: ConfirmationDialogVariant.danger,
    );

    if (confirmed != true) return;

    final success = await SubtitleLibraryService.delete(
      item['path'],
      directory: isFolder,
    );

    if (!mounted) return;

    if (success) {
      // 先刷新界面
      await _loadFiles();

      // 等待界面更新完成后再显示提示
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(S.of(context).deleteSuccess),
                backgroundColor: Colors.green,
              ),
            );
          }
        });
      }
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(S.of(context).deleteFailed),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  // 手动加载字幕
  Future<void> _loadLyricManually(Map<String, dynamic> item) async {
    final title = (item['title'] ?? S.of(context).unknownFile).toString();
    final path = item['path'] as String;

    // 检查当前是否有播放中的音频
    final currentTrackAsync = ref.read(currentTrackProvider);
    final currentTrack = currentTrackAsync.value;

    await runManualSubtitleLoadFlow(
      context,
      file: path,
      workId: 0,
      subtitleTitle: title,
      currentAudioTitle: currentTrack?.title,
      loadSubtitle: (file, {required workId}) {
        return ref
            .read(lyricControllerProvider.notifier)
            .loadLyricFromLocalFile(file as String);
      },
      isMounted: () => mounted,
      errorDuration: const Duration(seconds: 3),
    );
  }

  Future<void> _moveItem(Map<String, dynamic> item) async {
    final root = _rootPath;
    if (root == null) return;
    final itemPath = item['path'] as String;

    if (!mounted) return;

    final selectedFolder = await showDialog<String>(
      context: context,
      builder: (context) => SubtitleLibraryFolderBrowserDialog(
        rootPath: root,
        excludePath: item['type'] == 'folder' ? itemPath : null,
      ),
    );

    if (selectedFolder == null) return;

    final success = await SubtitleLibraryService.move(itemPath, selectedFolder);

    if (!mounted) return;

    if (success) {
      // 先刷新界面
      await _loadFiles();

      // 等待界面更新完成后再显示提示
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(S.of(context).moveSuccess),
                backgroundColor: Colors.green,
              ),
            );
          }
        });
      }
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(S.of(context).moveFailed),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  List<Map<String, dynamic>> _filterFiles(
    List<Map<String, dynamic>> files,
    String query,
  ) {
    return SubtitleLibraryTree.filterFiles(files, query);
  }

  @override
  Widget build(BuildContext context) {
    // 监听刷新触发器（例如下载路径更改时）
    ref.listen<int>(subtitleLibraryRefreshTriggerProvider, (previous, next) {
      if (previous != next) {
        _loadFiles();
      }
    });

    return PopScope(
      canPop: _currentPath == _rootPath || _currentPath.isEmpty,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _navigateUp();
      },
      child: Scaffold(
        floatingActionButton: FloatingActionButton(
          onPressed: () {
            if (_importRunning) {
              setState(() => _importPanelExpanded = true);
            } else {
              _showImportOptions();
            }
          },
          tooltip: S.of(context).importSubtitle,
          child: const Icon(Icons.add),
        ),
        body: Stack(
          children: [
            Positioned.fill(
              child: SubtitleLibraryContentView(
                isLoading: _isLoading,
                empty: _files.isEmpty,
                errorMessage: _errorMessage,
                onRetry: _retryLoad,
                errorBody: _buildDiagnosticBody(),
                progressText: _progressText,
                progressValue: _loadTotal > 0
                    ? _loadProcessed / _loadTotal
                    : null,
                onCancelLoad: _cancelLoad,
                child: SubtitleLibraryFileList(
                  items: (_isSearching && !_serverSearchMode)
                      ? _filterFiles(_files, _searchQuery)
                      : _getCurrentFiles(),
                  selectedPaths: _selectedPaths,
                  selectionMode: _isSelectionMode,
                  recursive: _isSearching,
                  header: Padding(
                    padding: EdgeInsets.only(top: widget.toolbarTop + 60),
                    child: _buildBreadcrumbs(),
                  ),
                  onRefresh: () => _loadFiles(forceRefresh: true),
                  onLoadMore: _loadMoreCurrent,
                  hasMore: _isSearching ? _hasMoreSearch : _hasMore,
                  isLoadingMore: _loadingMore,
                  loadMoreError: _loadMoreError,
                  onSelectionToggle: _toggleItemSelection,
                  onFolderTap: _navigateTo,
                  onPreviewFile: _previewFile,
                  onLoadSubtitle: _loadLyricManually,
                  onShowOptions: _showFileOptions,
                  sourceStatuses: _sourceStatuses,
                ),
              ),
            ),
            if (widget.primaryToolbarVisible == null)
              Positioned(
                top: widget.toolbarTop,
                left: FloatingToolbarLayout.horizontalPadding(context),
                right: FloatingToolbarLayout.horizontalPadding(context),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      fit: FlexFit.loose,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: _buildPrimaryToolbar(),
                      ),
                    ),
                    _buildSecondaryToolbar(),
                  ],
                ),
              )
            else
              FloatingToolbarPositionFollower(
                primaryToolbarVisible: widget.primaryToolbarVisible!,
                visibleTop: widget.toolbarTop,
                hiddenTop: widget.collapsedToolbarTop ?? widget.toolbarTop,
                left: FloatingToolbarLayout.horizontalPadding(context),
                right: FloatingToolbarLayout.horizontalPadding(context),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      fit: FlexFit.loose,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: _buildPrimaryToolbar(),
                      ),
                    ),
                    _buildSecondaryToolbar(),
                  ],
                ),
              ),
            if (_importRunning)
              Positioned(
                left: 16,
                right: 88,
                bottom: MediaQuery.paddingOf(context).bottom + 12,
                child: _buildImportStatusCard(),
              )
            else if (_rootPath != null && _currentPath == _rootPath)
              Positioned(
                left: 16,
                right: 16,
                bottom: MediaQuery.paddingOf(context).bottom + 12,
                child: IgnorePointer(
                  child: _buildRootSummary(context),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _toggleItemSelection(
    String path,
    bool isFolder,
    Map<String, dynamic> item,
  ) {
    setState(() {
      if (_selectedPaths.contains(path)) {
        _selectedPaths.remove(path);
        if (isFolder) {
          _removeChildrenFromSelection(item);
        }
      } else {
        _selectedPaths.add(path);
        if (isFolder) {
          _addChildrenToSelection(item);
        }
      }
    });
  }

  void _addChildrenToSelection(Map<String, dynamic> folder) {
    _selectedPaths.addAll(SubtitleLibraryTree.collectChildPaths(folder));
  }

  void _removeChildrenFromSelection(Map<String, dynamic> folder) {
    _selectedPaths.removeAll(SubtitleLibraryTree.collectChildPaths(folder));
  }

  void _navigateTo(String path) {
    if (_lazyLibraryMode) {
      unawaited(_openLazyDirectory(
        path,
        requestId: _loadSeq,
        diagnostics: _diagnostics,
        reset: true,
      ));
      return;
    }
    setState(() {
      _currentPath = path;
      _isSearching = false;
      _searchQuery = '';
      _searchController.clear();
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
    _sourceStatusSeq++;
    unawaited(_detectVisibleSources(_loadSeq));
  }

  void _navigateUp() {
    if (_rootPath == null || _currentPath == _rootPath) return;
    final parent = Directory(_currentPath).parent;
    // Ensure we don't go above root
    if (parent.path.length < _rootPath!.length) return;

    if (_lazyLibraryMode) {
      unawaited(_openLazyDirectory(
        parent.path,
        requestId: _loadSeq,
        diagnostics: _diagnostics,
        reset: true,
      ));
      return;
    }

    setState(() {
      _currentPath = parent.path;
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
  }

  List<Map<String, dynamic>> _getCurrentFiles() {
    // 分页模式下 _files 始终是当前目录页或当前搜索页，不能再用旧树查找。
    if (_lazyLibraryMode) return _files;
    return SubtitleLibraryTree.currentFiles(
      files: _files,
      currentPath: _currentPath,
      rootPath: _rootPath,
    );
  }

  SubtitleLibraryTopBar _buildTopBar() {
    return SubtitleLibraryTopBar(
      isSelectionMode: _isSelectionMode,
      isSearching: _isSearching,
      selectedCount: _selectedPaths.length,
      searchQuery: _searchQuery,
      searchController: _searchController,
      currentPath: _currentPath,
      rootPath: _rootPath,
      showOpenFolderButton:
          Platform.isWindows || Platform.isMacOS || Platform.isLinux,
      stats: _stats,
      pathSeparator: Platform.pathSeparator,
      onExitSelection: _toggleSelectionMode,
      onSelectAll: _selectAll,
      onDeselectAll: _deselectAll,
      onDeleteSelected: _deleteSelectedItems,
      onRefresh: () => _loadFiles(forceRefresh: true),
      onOpenFolder: _openSubtitleLibraryFolder,
      onStartSearch: () {
        setState(() {
          _isSearching = true;
        });
      },
      onCloseSearch: () => _exitServerSearch(),
      onSearchChanged: _onSearchChanged,
      onClearSearch: () => _onSearchChanged(''),
      onStartSelection: _toggleSelectionMode,
      onShowGuide: _showLibraryInfoDialog,
      onNavigateTo: _navigateTo,
    );
  }

  Widget _buildBreadcrumbs() {
    final topBar = _buildTopBar();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Row(
        children: [
          const Icon(Icons.folder_open, size: 16),
          const SizedBox(width: 8),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: topBar.buildBreadcrumbs(context)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrimaryToolbar() {
    if (_isSelectionMode) {
      return FloatingToolbarSurface(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            FloatingToolbarIconButton(
              icon: Icons.close,
              tooltip: S.of(context).exitSelection,
              onPressed: _toggleSelectionMode,
            ),
            FloatingToolbarIconButton(
              icon: _selectedPaths.isEmpty ? Icons.select_all : Icons.deselect,
              tooltip: _selectedPaths.isEmpty
                  ? S.of(context).selectAll
                  : S.of(context).deselectAll,
              onPressed: _selectedPaths.isEmpty ? _selectAll : _deselectAll,
            ),
            if (_selectedPaths.isNotEmpty)
              FloatingToolbarIconButton(
                icon: Icons.delete,
                tooltip: S.of(context).delete,
                onPressed: _deleteSelectedItems,
              ),
          ],
        ),
      );
    }

    if (_isSearching) {
      return FloatingToolbarSurface(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            FloatingToolbarIconButton(
              icon: Icons.arrow_back,
              tooltip: S.of(context).close,
              onPressed: () => _exitServerSearch(),
            ),
            SizedBox(
              width: 160,
              child: TextField(
                controller: _searchController,
                autofocus: true,
                onChanged: _onSearchChanged,
                decoration: InputDecoration(
                  hintText: S.of(context).searchSubtitles,
                  border: InputBorder.none,
                  isDense: true,
                  suffixIcon: _searchQuery.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.clear, size: 18),
                          onPressed: () {
                            _searchController.clear();
                            unawaited(_onSearchChanged(''));
                          },
                        ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final canNavigateUp = _rootPath != null && _currentPath != _rootPath;
    return FloatingToolbarSurface(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FloatingToolbarIconButton(
            icon: Icons.arrow_back,
            tooltip: S.of(context).back,
            onPressed: canNavigateUp ? _navigateUp : null,
          ),
          FloatingToolbarIconButton(
            icon: Icons.archive_outlined,
            tooltip: S.of(context).exportAllSubtitles,
            onPressed: _exportAllSubtitles,
          ),
          FloatingToolbarIconButton(
            icon: Icons.delete_sweep_outlined,
            tooltip: S.of(context).deleteAllSubtitles,
            onPressed: _deleteAllSubtitles,
          ),
          FloatingToolbarIconButton(
            icon: Icons.search,
            tooltip: S.of(context).search,
            onPressed: () => setState(() => _isSearching = true),
          ),
        ],
      ),
    );
  }

  Widget _buildSecondaryToolbar() {
    return FloatingToolbarSurface(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FloatingToolbarIconButton(
            icon: Icons.refresh,
            tooltip: S.of(context).reload,
            onPressed: () => _loadFiles(forceRefresh: true),
          ),
          FloatingToolbarIconButton(
            icon: Icons.info_outline,
            tooltip: S.of(context).subtitleLibraryGuide,
            onPressed: _showLibraryInfoDialog,
          ),
          if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
            FloatingToolbarIconButton(
              icon: Icons.folder_open,
              tooltip: S.of(context).openFolder,
              onPressed: _openSubtitleLibraryFolder,
            ),
        ],
      ),
    );
  }
}
