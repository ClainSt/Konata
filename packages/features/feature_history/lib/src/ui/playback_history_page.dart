import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/history_timeline_models.dart';
import '../providers.dart';
import '../state/history_controller.dart';
import 'playback_history_cards.dart';
import 'playback_history_sub_cards.dart';

/// 播放记录时间轴页面组件（按自然日与作品分组呈现跨介质观看/收听轨迹）。
class PlaybackHistoryPage extends ConsumerStatefulWidget {
  /// 创建播放记录页面。
  const PlaybackHistoryPage({
    super.key,
    this.slotContext,
    this.imageLoaderOverride,
    this.pathArtworkLoaderOverride,
  });

  /// 宿主视图槽位上下文参数。
  final ViewSlotContext? slotContext;

  /// 可选作品封面字节加载器覆盖（测试或宿主解耦注入）。
  final HistoryArtworkLoader? imageLoaderOverride;

  /// 可选分集剧照相对路径字节加载器覆盖。
  final HistoryPathArtworkLoader? pathArtworkLoaderOverride;

  @override
  ConsumerState<PlaybackHistoryPage> createState() =>
      _PlaybackHistoryPageState();
}

class _PlaybackHistoryPageState extends ConsumerState<PlaybackHistoryPage> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _confirmDeleteSelected(
    BuildContext context,
    HistoryController controller,
  ) async {
    final p = context.palette;
    final count = controller.selectedRecordIds.length;
    if (count == 0) return;
    final confirmed = await showKonataGlassDialog<bool>(
      context: context,
      builder: (dlgCtx) => KonataGlassDialog(
        width: 420,
        title: '清理所选播放记录',
        onClose: () => Navigator.of(dlgCtx).pop(false),
        actions: <Widget>[
          KonataPillButton.ghost(
            label: '取消',
            onPressed: () => Navigator.of(dlgCtx).pop(false),
          ),
          KonataPillButton.danger(
            label: '确认清理 ($count)',
            onPressed: () => Navigator.of(dlgCtx).pop(true),
          ),
        ],
        child: Text(
          '确定将选中的 $count 条播放记录从时间轴移除吗？媒体源磁盘文件不受任何影响。',
          style: KonataTheme.bodyLabelStyle(p).copyWith(height: 1.55),
        ),
      ),
    );
    if (confirmed == true) {
      controller.softDeleteSelected();
      if (context.mounted) {
        showKonataToast(context, '已清理 $count 条播放记录');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final deps = ref.watch(featureHistoryDependenciesProvider);
    final controller = ref.watch(historyControllerProvider);
    controller.setTimelineVisible(TickerMode.valuesOf(context).enabled);
    final imageLoader = widget.imageLoaderOverride ?? deps.imageLoader;
    final pathLoader =
        widget.pathArtworkLoaderOverride ?? deps.pathArtworkLoader;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            constraints.maxWidth < KonataAdaptiveTokens.tabletBreakpoint;
        final horizontalPad = compact
            ? KonataAdaptiveTokens.horizontalInset
            : KonataTheme.pageHorizontalPadding;
        final bottomClearance = KonataBottomClearanceScope.of(context);
        final listBottomPad = math.max(
          compact ? 18.0 : 28.0,
          bottomClearance + 16.0,
        );

        return ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final dayGroups = controller.dayGroups;
            final hasAny = dayGroups.isNotEmpty;
            final selectedIds = controller.selectedRecordIds;
            final more = controller.hasOlderRecords;

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                AdaptiveActionHeader(
                  title: '播放记录',
                  badge: KonataSegmentedCapsule<HistoryMediaFilter>(
                    compact: true,
                    selected: controller.filter,
                    onChanged: controller.setFilter,
                    options: <KonataSegmentOption<HistoryMediaFilter>>[
                      for (final f in [
                        HistoryMediaFilter.video,
                        HistoryMediaFilter.audio,
                      ])
                        KonataSegmentOption<HistoryMediaFilter>(
                          value: f,
                          label: f.label,
                        ),
                    ],
                  ),
                  primaryActions: <AdaptiveHeaderAction>[
                    if (hasAny &&
                        !controller.isSelectionMode) ...<AdaptiveHeaderAction>[
                      AdaptiveHeaderAction(
                        icon: Icons.done_all_rounded,
                        label: controller.filter == HistoryMediaFilter.audio
                            ? '标记为已听'
                            : '标记为已看',
                        wideWidget: KonataPillButton.secondary(
                          label: controller.filter == HistoryMediaFilter.audio
                              ? '标记为已听'
                              : '标记为已看',
                          icon: Icons.done_all_rounded,
                          compact: true,
                          onPressed: () => controller.enterSelectionMode(
                            action: HistorySelectionAction.markCompleted,
                          ),
                        ),
                        tooltip: '批量标记完播',
                        onPressed: () => controller.enterSelectionMode(
                          action: HistorySelectionAction.markCompleted,
                        ),
                      ),
                      AdaptiveHeaderAction(
                        icon: Icons.delete_sweep_outlined,
                        label: '清理记录',
                        wideWidget: KonataPillButton.secondary(
                          label: '清理记录',
                          icon: Icons.delete_sweep_outlined,
                          compact: true,
                          onPressed: () => controller.enterSelectionMode(
                            action: HistorySelectionAction.deleteRecords,
                          ),
                        ),
                        tooltip: '批量删除',
                        onPressed: () => controller.enterSelectionMode(
                          action: HistorySelectionAction.deleteRecords,
                        ),
                      ),
                    ],
                  ],
                  overflowActions: <AdaptiveHeaderAction>[
                    if (hasAny && controller.isSelectionMode)
                      AdaptiveHeaderAction(
                        icon: Icons.close_rounded,
                        label: '退出多选',
                        onPressed: controller.exitSelectionMode,
                      ),
                  ],
                ),
                if (controller.isSelectionMode)
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPad,
                      0,
                      horizontalPad,
                      12,
                    ),
                    child: _HistorySelectionToolbar(
                      controller: controller,
                      onDeleteSelected: () =>
                          _confirmDeleteSelected(context, controller),
                      onMarkCompleted: () {
                        final count = controller.selectedRecordIds.length;
                        controller.markSelectedCompleted();
                        if (count > 0 && context.mounted) {
                          showKonataToast(context, '已将 $count 条记录标记为已完成');
                        }
                      },
                    ),
                  ),
                Expanded(
                  child: dayGroups.isEmpty
                      ? _EmptyHistoryView(
                          hasAnyRecords: controller.hasAnyRecords,
                          loadMore: more ? controller.loadOlderRecords : null,
                          onResetFilters: () {
                            controller.setFilter(
                              controller.filter == HistoryMediaFilter.audio
                                  ? HistoryMediaFilter.video
                                  : HistoryMediaFilter.audio,
                            );
                            controller.setSearchQuery('');
                          },
                        )
                      : KonataDraggableScrollbar(
                          controller: _scrollController,
                          builder: (context, scrollController) =>
                              ListView.builder(
                                controller: scrollController,
                                padding: EdgeInsets.fromLTRB(
                                  horizontalPad,
                                  4,
                                  horizontalPad,
                                  listBottomPad,
                                ),
                                itemCount: dayGroups.length + (more ? 1 : 0),
                                itemBuilder: (context, index) {
                                  if (index == dayGroups.length) {
                                    return Center(
                                      child: KonataPillButton.secondary(
                                        label: '加载更早的记录',
                                        onPressed: controller.loadOlderRecords,
                                      ),
                                    );
                                  }
                                  final dayGroup = dayGroups[index];
                                  return HistoryDaySectionView(
                                    key: ValueKey<String>(dayGroup.dateKey),
                                    dayGroup: dayGroup,
                                    isGroupExpanded: controller.isGroupExpanded,
                                    onToggleExpanded:
                                        controller.toggleGroupExpanded,
                                    isSelectionMode: controller.isSelectionMode,
                                    selectedIds: selectedIds,
                                    onToggleSelect:
                                        controller.toggleRecordSelected,
                                    onResumeItem: controller.resumePlayback,
                                    onOpenWorkDetail: controller.openWorkDetail,
                                    onDeleteItem: (item) => controller
                                        .softDeleteRecord(item.record.id),
                                    onDeleteGroup: controller.softDeleteGroup,
                                    onMarkItemCompleted: (item) => controller
                                        .markRecordCompleted(item.record.id),
                                    onMarkGroupCompleted:
                                        controller.markGroupCompleted,
                                    imageLoader: imageLoader,
                                    pathArtworkLoader: pathLoader,
                                    entryArtworkLoader: deps.entryArtworkLoader,
                                  );
                                },
                              ),
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _HistorySelectionToolbar extends StatelessWidget {
  const _HistorySelectionToolbar({
    required this.controller,
    required this.onDeleteSelected,
    required this.onMarkCompleted,
  });

  final HistoryController controller;
  final VoidCallback onDeleteSelected;
  final VoidCallback onMarkCompleted;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final count = controller.selectedRecordIds.length;
    final preferMark =
        controller.selectionAction == HistorySelectionAction.markCompleted;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: p.softFill,
        borderRadius: KonataTheme.borderRadiusControl,
        border: Border.all(color: p.hairline),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Text(
            count > 0 ? '已选中 $count 条记录' : '请点选下方记录条目以批量处理',
            style: KonataTheme.textStyle(
              color: p.textPrimary,
              fontSize: KonataTypography.of(context).bodySmall,
              weight: KonataTheme.weightActive,
              tabularFigures: true,
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              KonataPillButton.ghost(
                label: '全选当前',
                compact: true,
                onPressed: controller.selectAllVisible,
              ),
              if (preferMark) ...<Widget>[
                KonataPillButton.danger(
                  label: '删除 ($count)',
                  compact: true,
                  onPressed: count == 0 ? null : onDeleteSelected,
                ),
                KonataPillButton.primary(
                  label: '标为已完播 ($count)',
                  icon: Icons.done_all_rounded,
                  compact: true,
                  onPressed: count == 0 ? null : onMarkCompleted,
                ),
              ] else ...<Widget>[
                KonataPillButton.secondary(
                  label: '标为已完播 ($count)',
                  icon: Icons.done_all_rounded,
                  compact: true,
                  onPressed: count == 0 ? null : onMarkCompleted,
                ),
                KonataPillButton.danger(
                  label: '确认删除 ($count)',
                  icon: Icons.delete_outline_rounded,
                  compact: true,
                  onPressed: count == 0 ? null : onDeleteSelected,
                ),
              ],
              KonataPillButton.ghost(
                label: '取消',
                compact: true,
                onPressed: controller.exitSelectionMode,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _EmptyHistoryView extends StatelessWidget {
  const _EmptyHistoryView({
    required this.hasAnyRecords,
    required this.onResetFilters,
    required this.loadMore,
  });

  final bool hasAnyRecords;
  final VoidCallback onResetFilters;
  final VoidCallback? loadMore;

  @override
  Widget build(BuildContext context) {
    return KonataPageEmptyState(
      icon: hasAnyRecords
          ? Icons.search_off_rounded
          : Icons.history_toggle_off_rounded,
      title: hasAnyRecords ? '未找到匹配的播放记录' : '暂无播放记录',
      description: loadMore != null
          ? '最近的记录里没有此分类，可继续加载较早的记录'
          : hasAnyRecords
          ? '当前分类暂无记录，可切换视频或音频'
          : '开始观看番剧或播放原声 CD 后，系统会自动按天记录你的足迹',
      actions: [
        if (loadMore != null)
          KonataPillButton.secondary(label: '加载更早的记录', onPressed: loadMore),
        if (hasAnyRecords)
          KonataPillButton.secondary(
            label: '切换媒体类型',
            icon: Icons.refresh_rounded,
            onPressed: onResetFilters,
          ),
      ],
    );
  }
}
