import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../services/subtitle_library_error_logger.dart';
import '../services/subtitle_library_service.dart';

/// 字幕库页面级错误/大库降级面板。所有文案均为中文，不展示绝对路径或字幕内容。
class SubtitleLibraryErrorPanel extends StatelessWidget {
  const SubtitleLibraryErrorPanel({
    super.key,
    required this.title,
    required this.message,
    this.diagnostics,
    this.diagnosticsLoading = false,
    this.diagnosticsError,
    this.retryLabel = '重试',
    this.onRetry,
    this.onRefreshDiagnostics,
    this.onViewCauses,
    this.report,
    this.isWarning = false,
  });

  final String title;
  final String message;
  final SubtitleLibraryDiagnostics? diagnostics;
  final bool diagnosticsLoading;
  final String? diagnosticsError;
  final String retryLabel;
  final VoidCallback? onRetry;
  final VoidCallback? onRefreshDiagnostics;
  final VoidCallback? onViewCauses;
  final String? report;
  final bool isWarning;

  Future<void> _copyReport(BuildContext context) async {
    final text = report ??
        SubtitleLibraryErrorLogger.instance.lastReport ??
        '字幕库诊断信息尚未生成。';
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('诊断信息已复制')),
      );
    }
  }

  Future<void> _shareReport(BuildContext context) async {
    final text = report ??
        SubtitleLibraryErrorLogger.instance.lastReport ??
        '字幕库诊断信息尚未生成。';
    await Share.share(text, subject: 'KikoFlu 字幕库诊断信息');
  }

  @override
  Widget build(BuildContext context) {
    final color = isWarning ? Colors.orange : Colors.red;
    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Icon(isWarning ? Icons.warning_amber_rounded : Icons.error_outline,
                  size: 56, color: color),
              const SizedBox(height: 16),
              Text(
                title,
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 10),
              Text(
                message,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 20),
              if (diagnosticsLoading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (diagnostics != null)
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest
                        .withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    diagnostics!.toUserText(),
                    style: const TextStyle(fontSize: 13, height: 1.5),
                  ),
                ),
              if (diagnosticsError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '归档目录计数暂时无法读取：$diagnosticsError',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (onRetry != null)
                    FilledButton.icon(
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh),
                      label: Text(retryLabel),
                    ),
                  OutlinedButton.icon(
                    onPressed: onRefreshDiagnostics,
                    icon: const Icon(Icons.analytics_outlined),
                    label: const Text('刷新诊断'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _copyReport(context),
                    icon: const Icon(Icons.copy_all_outlined),
                    label: const Text('复制错误信息'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _shareReport(context),
                    icon: const Icon(Icons.share_outlined),
                    label: const Text('分享/导出日志'),
                  ),
                  if (onViewCauses != null)
                    TextButton.icon(
                      onPressed: onViewCauses,
                      icon: const Icon(Icons.help_outline),
                      label: const Text('查看可能原因'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 全局 ErrorWidget.builder 只在当前字幕库页面构建失败时启用，避免影响
/// 其他页面的默认错误展示。
class SubtitleLibraryErrorScope {
  static bool active = false;
}

class SubtitleLibraryFatalErrorView extends StatelessWidget {
  const SubtitleLibraryFatalErrorView({super.key, required this.details});

  final FlutterErrorDetails details;

  @override
  Widget build(BuildContext context) {
    final report = SubtitleLibraryErrorLogger.instance.buildReport(
      details.exception,
      details.stack,
      context: 'subtitle_library_build',
    );
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SubtitleLibraryErrorPanel(
        title: '字幕库界面发生异常',
        message: '字幕索引和已保存文件不会被自动删除。可复制或分享下面的诊断信息后重试。',
        report: report,
        onRetry: () {
          // 全局构建错误没有可靠的页面回调；重启当前路由由用户返回后重进。
          Navigator.of(context).maybePop();
        },
      ),
    );
  }
}
