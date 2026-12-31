import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../services/subtitle_library_service.dart';

/// 字幕库根目录底部统计。
///
/// 作品数和字幕文件数是主指标；体积作为次级信息固定放在第二行，避免长
/// 数字在窄屏和悬浮按钮附近被截断。
class SubtitleLibraryRootSummary extends StatelessWidget {
  const SubtitleLibraryRootSummary({
    super.key,
    required this.stats,
  });

  /// FAB 直径 56dp、右侧间距 16dp，再预留 16dp 视觉间隙。
  static const double fabHorizontalReserve = 88;

  /// 统计层与外层迷你播放条/底部导航之间的最小视觉间距。
  static const double bottomGap = 20;

  final LibraryStats stats;

  static double bottomOffset(BuildContext context) {
    return MediaQuery.paddingOf(context).bottom + bottomGap;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mutedColor = theme.colorScheme.onSurfaceVariant.withValues(
      alpha: 0.8,
    );
    final primaryStyle = theme.textTheme.labelMedium?.copyWith(
      color: mutedColor,
      height: 1.3,
    );
    final secondaryStyle = theme.textTheme.labelSmall?.copyWith(
      color: mutedColor,
      height: 1.25,
    );
    final showSize = stats.sizeAvailable && stats.totalSize > 0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          S.of(context).subtitleLibraryRootWorkFileSummary(
            stats.totalWorks,
            stats.totalFiles,
          ),
          style: primaryStyle,
          softWrap: true,
          overflow: TextOverflow.visible,
        ),
        if (showSize) ...[
          const SizedBox(height: 2),
          Text(
            S.of(context).subtitleLibraryRootSizeSummary(
              stats.sizeFormatted,
            ),
            style: secondaryStyle,
            softWrap: true,
            overflow: TextOverflow.visible,
          ),
        ],
      ],
    );
  }
}
