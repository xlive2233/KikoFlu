import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/audio_track.dart';
import '../../providers/audio_provider.dart';
import '../../providers/lyric_provider.dart';
import '../../providers/transcription_subtitle_settings_provider.dart';
import '../../providers/translation_subtitle_coordinator.dart';

/// 播放页 AI 翻译字幕面板：
/// - 当前曲目没有字幕时显示明显的“AI 翻译字幕”手动按钮；
/// - 点击后在同一位置显示六步状态卡片（准备音频→上传→Gemini 听写→Index 翻译→保存 LRC→完成）；
/// - 状态卡片右上角可收起；任务进行中收起只在后台继续，不取消任务、不释放单任务锁；
/// - 收起后进行中主按钮显示“翻译中 · 查看进度”，再次点击只重新打开卡片，不重复发起；
/// - 任务进行中其余触发显示“翻译中…”并忽略，失败保留原因与重试，成功后短暂展示自动收起；
/// - 状态卡片只绑定任务发起时的曲目，切歌不取消任务也不会把结果串到别的歌。
class TranslationSubtitleStatusBanner extends ConsumerWidget {
  const TranslationSubtitleStatusBanner({super.key, this.compact = false});

  final bool compact;

  static const List<String> _stepLabels = <String>[
    '准备音频',
    '上传整首音频',
    'Gemini 听写',
    'Index 翻译中文',
    '保存 LRC',
    '完成',
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(transcriptionSubtitleSettingsProvider);
    if (!settings.aiTranslationEnabled) return const SizedBox.shrink();
    final track = ref.watch(currentTrackProvider).value;
    if (track == null) return const SizedBox.shrink();

    final lyricState = ref.watch(lyricControllerProvider);
    final task = ref.watch(translationSubtitleCoordinatorProvider);
    final hasLyrics = lyricState.lyrics.isNotEmpty;
    final matches =
        task.matchesTrack(track) && task.stage != TranslationSubtitleStage.idle;
    final visible = matches && !task.cardHidden;
    final busyForCurrent = task.busy && matches;
    final hiddenFailureForCurrent =
        matches &&
        task.cardHidden &&
        task.stage == TranslationSubtitleStage.failed;

    if (visible) {
      return _buildTaskCard(context, ref, track, task);
    }
    if (hasLyrics && !busyForCurrent && !hiddenFailureForCurrent) {
      return const SizedBox.shrink();
    }
    return _buildManualActionCard(context, ref, track, task, busyForCurrent);
  }

  Widget _buildManualActionCard(
    BuildContext context,
    WidgetRef ref,
    AudioTrack track,
    TranslationSubtitleState task,
    bool busyForCurrent,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final busy = task.busy;
    final canViewProgress = busyForCurrent && task.cardHidden;
    return Container(
      constraints: const BoxConstraints(maxWidth: 420),
      padding: EdgeInsets.all(compact ? 12 : 16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.subtitles_outlined,
            size: compact ? 26 : 32,
            color: scheme.primary,
          ),
          const SizedBox(height: 8),
          Text(
            '当前曲目还没有字幕',
            style: Theme.of(
              context,
            ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 4),
          Text(
            canViewProgress
                ? '当前曲目字幕正在后台生成，点击“后台翻译中 · 查看进度”重新打开状态卡片；任务不会重复发起。'
                : busy
                ? '已有翻译任务正在进行，需等待完成、失败或取消后才能再次触发。'
                : '仅手动触发：整首音频上传 Gemini 听写，再用 Index 翻译为中文 LRC。',
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: canViewProgress
                  ? () => ref
                        .read(translationSubtitleCoordinatorProvider.notifier)
                        .showCard()
                  : busy
                  ? null
                  : () => ref
                        .read(translationSubtitleCoordinatorProvider.notifier)
                        .startFor(track),
              icon: canViewProgress
                  ? const Icon(Icons.pending_actions)
                  : busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.auto_awesome),
              label: Text(
                canViewProgress
                    ? '后台翻译中 · 查看进度'
                    : busy
                    ? '翻译中…'
                    : 'AI 翻译字幕',
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTaskCard(
    BuildContext context,
    WidgetRef ref,
    AudioTrack track,
    TranslationSubtitleState task,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final failed = task.stage == TranslationSubtitleStage.failed;
    final cancelled = task.stage == TranslationSubtitleStage.cancelled;
    final completed = task.stage == TranslationSubtitleStage.completed;
    final errorColor = failed ? scheme.error : scheme.onSurfaceVariant;

    String title;
    if (completed) {
      title = '字幕已生成';
    } else if (failed) {
      title = '字幕生成失败';
    } else if (cancelled) {
      title = '字幕生成已取消';
    } else if (task.cancelling) {
      title = '正在取消…';
    } else {
      title = '正在生成字幕';
    }

    return Container(
      constraints: const BoxConstraints(maxWidth: 460),
      padding: EdgeInsets.all(compact ? 12 : 16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: failed
              ? scheme.error.withValues(alpha: 0.5)
              : scheme.outlineVariant,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                completed
                    ? Icons.check_circle
                    : failed
                    ? Icons.error_outline
                    : cancelled
                    ? Icons.cancel_outlined
                    : Icons.auto_awesome,
                color: completed
                    ? scheme.primary
                    : failed
                    ? scheme.error
                    : scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              if (task.busy && !task.cancelling)
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.primary,
                  ),
                ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: task.busy ? '收起卡片（后台继续）' : '收起状态卡片',
                onPressed: () => ref
                    .read(translationSubtitleCoordinatorProvider.notifier)
                    .hideCard(),
                icon: const Icon(Icons.close, size: 20),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var i = 0; i < _stepLabels.length; i++)
                _buildStepChip(
                  context,
                  index: i,
                  stepIndex: task.stepIndex,
                  stage: task.stage,
                  label: _stepLabels[i],
                ),
            ],
          ),
          if (task.message != null && !failed) ...[
            const SizedBox(height: 8),
            Text(
              task.message!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: completed ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (failed && task.errorMessage != null) ...[
            const SizedBox(height: 8),
            Text(
              task.errorMessage!,
              style: theme.textTheme.bodyMedium?.copyWith(color: errorColor),
            ),
          ],
          if (!completed) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: task.busy ? null : (failed || cancelled ? 0 : 1),
              minHeight: 3,
              borderRadius: BorderRadius.circular(2),
              backgroundColor: scheme.surfaceContainerHighest,
              color: failed ? scheme.error : scheme.primary,
            ),
          ],
          if (task.busy) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Tooltip(
                  message: '收起卡片并在后台继续运行（不取消任务、不释放单任务锁）',
                  child: TextButton.icon(
                    onPressed: () => ref
                        .read(translationSubtitleCoordinatorProvider.notifier)
                        .hideCard(),
                    icon: const Icon(Icons.minimize, size: 18),
                    label: const Text('后台运行'),
                  ),
                ),
                TextButton.icon(
                  onPressed: task.cancelling
                      ? null
                      : () => ref
                            .read(
                              translationSubtitleCoordinatorProvider.notifier,
                            )
                            .cancelCurrent(),
                  icon: const Icon(Icons.close, size: 18),
                  label: Text(task.cancelling ? '取消中…' : '取消'),
                ),
              ],
            ),
          ] else if (failed || cancelled) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                FilledButton.tonalIcon(
                  onPressed: task.busy
                      ? null
                      : () => ref
                            .read(
                              translationSubtitleCoordinatorProvider.notifier,
                            )
                            .startFor(track),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('重试'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStepChip(
    BuildContext context, {
    required int index,
    required int stepIndex,
    required TranslationSubtitleStage stage,
    required String label,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final completed = stage == TranslationSubtitleStage.completed;
    final failed = stage == TranslationSubtitleStage.failed;
    final cancelled = stage == TranslationSubtitleStage.cancelled;
    final done = completed || index < stepIndex;
    final current = !completed && !failed && !cancelled && index == stepIndex;
    final isFailedStep = failed && index == stepIndex;
    final isCancelledStep = cancelled && index == stepIndex;

    final Color fg;
    final Color bg;
    final IconData icon;
    if (done) {
      fg = scheme.primary;
      bg = scheme.primaryContainer.withValues(alpha: 0.55);
      icon = Icons.check_circle;
    } else if (isFailedStep) {
      fg = scheme.error;
      bg = scheme.errorContainer.withValues(alpha: 0.5);
      icon = Icons.error_outline;
    } else if (isCancelledStep) {
      fg = scheme.onSurfaceVariant;
      bg = scheme.surfaceContainerHighest;
      icon = Icons.cancel_outlined;
    } else if (current) {
      fg = scheme.onPrimaryContainer;
      bg = scheme.primaryContainer;
      icon = Icons.radio_button_checked;
    } else {
      fg = scheme.onSurfaceVariant;
      bg = scheme.surfaceContainerHighest;
      icon = Icons.radio_button_unchecked;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: fg),
          const SizedBox(width: 4),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: fg,
              fontWeight: current ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ],
      ),
    );
  }
}
