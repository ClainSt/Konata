import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../providers.dart';
import '../state/scrape_task_phase.dart';
import '../state/source_scrape_controller.dart';
import 'scan_progress_tabs.dart';

enum _ProgressTab { folders, review, timing }

/// 实时扫描刮削进度监控与待复核快速处置毛玻璃弹窗。
Future<void> showScanProgressDialog(
  BuildContext context, {
  String? focusSourceId,
  int initialTabIndex = 0,
}) {
  return showKonataGlassDialog<void>(
    context: context,
    builder: (_) => _ScanProgressDialog(
      focusSourceId: focusSourceId,
      initialTabIndex: initialTabIndex,
    ),
  );
}

class _ScanProgressDialog extends ConsumerStatefulWidget {
  const _ScanProgressDialog({this.focusSourceId, this.initialTabIndex = 0});

  final String? focusSourceId;
  final int initialTabIndex;

  @override
  ConsumerState<_ScanProgressDialog> createState() =>
      _ScanProgressDialogState();
}

class _ScanProgressDialogState extends ConsumerState<_ScanProgressDialog> {
  late _ProgressTab _activeTab;
  ({
    SourceScrapeController controller,
    String sourceId,
    Stream<List<SourcePendingReviewWork>> stream,
  })?
  _reviews;

  @override
  void initState() {
    super.initState();
    _activeTab = widget.initialTabIndex == 1
        ? _ProgressTab.review
        : _ProgressTab.folders;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final scrapeController = ref.watch(sourceScrapeControllerProvider);
    final navigator = ref.watch(featureSourcesDependenciesProvider).navigator;
    final sources = ref.watch(mediaSourcesStreamProvider).value;

    return ListenableBuilder(
      listenable: scrapeController,
      builder: (context, _) {
        final phase = scrapeController.phase;
        final activeSourceId = widget.focusSourceId ?? phase.sourceId ?? '';
        var displayLabel = phase.sourceLabel;
        if (displayLabel.isEmpty &&
            activeSourceId.isNotEmpty &&
            sources != null) {
          for (final item in sources) {
            if (item.id == activeSourceId) {
              displayLabel = item.label;
              break;
            }
          }
        }
        final visited = phase.visitedFolders;
        final titleSuffix = displayLabel.isNotEmpty ? ' · $displayLabel' : '';

        if (activeSourceId.isEmpty) {
          _reviews = null;
          return _buildDialogFrame(
            context,
            p: p,
            scrapeController: scrapeController,
            phase: phase,
            visited: visited,
            reviewItems: const <SourcePendingReviewWork>[],
            navigator: navigator,
            titleSuffix: titleSuffix,
          );
        }

        // 进度与标签切换复用当前订阅。换源时同时丢弃旧快照，避免短暂展示上一个来源的作品。
        var reviews = _reviews;
        if (reviews == null ||
            !identical(reviews.controller, scrapeController) ||
            reviews.sourceId != activeSourceId) {
          _reviews = reviews = (
            controller: scrapeController,
            sourceId: activeSourceId,
            stream: scrapeController.watchNeedsReviewForSource(
              activeSourceId,
              includeUnmatched: true,
            ),
          );
        }
        return StreamBuilder<List<SourcePendingReviewWork>>(
          key: ObjectKey(reviews.stream),
          stream: reviews.stream,
          builder: (context, snapshot) {
            final reviewItems =
                snapshot.data ?? const <SourcePendingReviewWork>[];
            return _buildDialogFrame(
              context,
              p: p,
              scrapeController: scrapeController,
              phase: phase,
              visited: visited,
              reviewItems: reviewItems,
              navigator: navigator,
              titleSuffix: titleSuffix,
            );
          },
        );
      },
    );
  }

  Widget _buildDialogFrame(
    BuildContext context, {
    required KonataPalette p,
    required SourceScrapeController scrapeController,
    required ScrapeTaskPhase phase,
    required List<String> visited,
    required List<SourcePendingReviewWork> reviewItems,
    required AppNavigator navigator,
    required String titleSuffix,
  }) {
    return KonataGlassDialog(
      width: 780,
      maxHeight: 640,
      title: '扫描与刮削进度$titleSuffix',
      onClose: () => Navigator.of(context).pop(),
      actions: [
        if (phase.isActive)
          KonataPillButton.ghost(
            label: phase.cancelRequested ? '正在取消...' : '取消扫描',
            icon: Icons.stop_circle_outlined,
            compact: true,
            onPressed: phase.cancelRequested
                ? null
                : scrapeController.cancelActiveScan,
          ),
        KonataPillButton.secondary(
          label: '关闭',
          compact: true,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
      child: LayoutBuilder(
        builder: (context, constraints) {
          final tabHeader = Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.15,
                child: KonataSegmentedCapsule<_ProgressTab>(
                  compact: true,
                  selected: _activeTab,
                  onChanged: (tab) => setState(() => _activeTab = tab),
                  options: [
                    KonataSegmentOption(
                      value: _ProgressTab.folders,
                      label: '已扫目录 (${visited.length})',
                    ),
                    KonataSegmentOption(
                      value: _ProgressTab.review,
                      label: '待复核条目 (${reviewItems.length})',
                    ),
                    const KonataSegmentOption(
                      value: _ProgressTab.timing,
                      label: "性能统计",
                    ),
                  ],
                ),
              ),
              Text(
                phase.selectedRoots.isNotEmpty
                    ? '局部范围 · ${phase.selectedRoots.length} 个目录'
                    : '全库作用域',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: p.textSecondary,
                  fontSize: KonataTheme.fontSizeCaption,
                ),
              ),
            ],
          );

          final paneCard = KonataSurfaceCard(
            padding: const EdgeInsets.all(12),
            child: KonataSmoothSectionSwitcher(
              switchKey: _activeTab,
              alignment: Alignment.topLeft,
              child: _activeTab == _ProgressTab.timing
                  ? _PerformancePane(phase)
                  : _activeTab == _ProgressTab.folders
                  ? ScanVisitedFoldersPane(
                      phase: phase,
                      visitedFolders: visited,
                    )
                  : ScanPendingReviewTab(
                      items: reviewItems,
                      onOpenWorkDetail: (workId) {
                        Navigator.of(context).pop();
                        navigator.openWorkDetail(WorkId.trusted(workId));
                      },
                      onGoToLibrary: () {
                        Navigator.of(context).pop();
                        navigator.switchNavSection('library');
                      },
                    ),
            ),
          );

          final largeText = MediaQuery.textScalerOf(context).scale(16) >= 21;
          final compact = constraints.maxWidth < 440 || largeText;
          if (constraints.maxHeight.isFinite &&
              constraints.maxHeight < (largeText ? 390.0 : 300.0)) {
            return KonataDraggableScrollbar(
              builder: (_, scrollCtrl) => SingleChildScrollView(
                controller: scrollCtrl,
                padding: EdgeInsets.zero,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildSummaryCard(p, phase),
                    const SizedBox(height: 12),
                    tabHeader,
                    const SizedBox(height: 10),
                    SizedBox(height: 200, child: paneCard),
                  ],
                ),
              ),
            );
          }

          final targetH = constraints.maxHeight.isFinite
              ? math.min(468.0, constraints.maxHeight)
              : 468.0;
          return SizedBox(
            height: targetH,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (compact)
                  ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: targetH * 0.39),
                    child: KonataDraggableScrollbar(
                      builder: (_, controller) => SingleChildScrollView(
                        controller: controller,
                        child: _buildSummaryCard(p, phase),
                      ),
                    ),
                  )
                else
                  _buildSummaryCard(p, phase),
                const SizedBox(height: 12),
                tabHeader,
                const SizedBox(height: 10),
                Expanded(child: paneCard),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _reviewChip(String label, KonataPalette p) => MouseRegion(
    cursor: SystemMouseCursors.click,
    child: GestureDetector(
      onTap: () => setState(() => _activeTab = _ProgressTab.review),
      child: ScanProgressStatChip(label: '$label ↗', badge: p.warningBadge),
    ),
  );

  Widget _buildSummaryCard(KonataPalette p, ScrapeTaskPhase phase) {
    final phaseTitle = phase.statusLabel;

    double? barValue;
    if (phase.stage == ScrapeTaskStage.completed) {
      barValue = 1.0;
    } else if (phase.stage == ScrapeTaskStage.running && phase.totalWorks > 0) {
      barValue = phase.fraction;
    } else if (!phase.isActive) {
      barValue = 0.0;
    }

    final hasDifficultyStats =
        phase.easyWorks > 0 || phase.mediumWorks > 0 || phase.hardWorks > 0;

    return KonataSurfaceCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AdaptiveResponsiveRow(
            minLeadingWidth: 160,
            estimatedTrailingWidth: 180,
            expandTrailingWhenStacked: true,
            leading: Text(
              phaseTitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: p.textPrimary,
                fontSize: KonataTheme.fontSizeBodyMd,
                fontWeight: FontWeight.w600,
              ),
            ),
            trailing: phase.isActive && phase.currentItemName.isNotEmpty
                ? Text(
                    phase.currentItemName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.textSecondary,
                      fontSize: KonataTheme.fontSizeBodyXs,
                    ),
                  )
                : const SizedBox.shrink(),
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: KonataTheme.borderRadiusPill,
            child: LinearProgressIndicator(
              value: barValue,
              minHeight: 5,
              backgroundColor: p.progressTrack,
              valueColor: AlwaysStoppedAnimation<Color>(
                phase.stage == ScrapeTaskStage.failed
                    ? p.danger
                    : p.progressFill,
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ScanProgressStatChip(label: '目录 ${phase.scannedDirectories}'),
              ScanProgressStatChip(label: '视频 ${phase.totalVideos}'),
              ScanProgressStatChip(label: '素材 ${phase.foundFiles}'),
              ScanProgressStatChip(
                label: '作品 ${phase.processedWorks}/${phase.totalWorks}',
              ),
              ScanProgressStatChip(
                label: '匹配 ${phase.matchedWorks}',
                badge: p.accentBadge,
              ),
              if (phase.reviewWorks > 0)
                _reviewChip('待复核 ${phase.reviewWorks}', p),
              if (phase.unmatchedWorks > 0)
                _reviewChip('未识别 ${phase.unmatchedWorks}', p),
            ],
          ),
          if (hasDifficultyStats ||
              (phase.lastMatchedTitle != null &&
                  phase.lastMatchedTitle!.isNotEmpty)) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 10,
              runSpacing: 4,
              children: [
                if (hasDifficultyStats)
                  Text(
                    '分层识别：简单 ${phase.easyWorks} · 中等 ${phase.mediumWorks} · 困难 ${phase.hardWorks}'
                    '${phase.hardRescuedWorks > 0 ? '（联合救回 ${phase.hardRescuedWorks}）' : ''}',
                    style: TextStyle(
                      color: p.textSecondary,
                      fontSize: KonataTheme.fontSizeCaptionSm,
                    ),
                  ),
                if (phase.lastMatchedTitle != null &&
                    phase.lastMatchedTitle!.isNotEmpty)
                  Text(
                    '最近匹配：${phase.lastMatchedTitle}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.accent,
                      fontSize: KonataTheme.fontSizeCaptionSm,
                    ),
                  ),
              ],
            ),
          ],
          if (phase.errorMessage != null &&
              phase.errorMessage!.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              NetworkErrorSanitizer.toUserMessage(phase.errorMessage!),
              maxLines: phase is ScrapeCompletedPhase ? null : 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: phase is ScrapeCompletedPhase ? p.warning : p.danger,
                fontSize: KonataTheme.fontSizeCaption,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _PerformancePane extends StatelessWidget {
  const _PerformancePane(this.phase);
  final ScrapeTaskPhase phase;

  @override
  Widget build(BuildContext context) {
    final stats = phase.performance;
    final palette = context.palette;
    Widget line(String value, {bool heading = false}) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        value,
        style: TextStyle(
          fontSize: heading
              ? KonataTheme.fontSizeBodyMd
              : KonataTheme.fontSizeCaption,
          color: heading ? palette.textPrimary : palette.textSecondary,
          fontWeight: heading ? FontWeight.w600 : FontWeight.normal,
        ),
      ),
    );
    if (stats == null) return line('完成目录扫描后开始统计。');
    String format(int micros) => micros >= 1000000
        ? '${(micros / 1000000).toStringAsFixed(2)} 秒'
        : '${(micros / 1000).toStringAsFixed(1)} 毫秒';
    final done = phase.processedWorks;
    final sorted = stats.requests.entries.toList()
      ..sort((a, b) => b.value.micros.compareTo(a.value.micros));
    final providers = <String, ({int count, int micros})>{};
    for (final row in sorted) {
      final name = row.key.split(' · ').first;
      final prev = providers[name];
      providers[name] = (
        count: (prev?.count ?? 0) + row.value.count,
        micros: (prev?.micros ?? 0) + row.value.micros,
      );
    }
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        line(
          '已处理 $done / ${phase.totalWorks} 部 · 总耗时 ${format(stats.elapsed.inMicroseconds)}',
          heading: true,
        ),
        if (done > 0)
          line(
            '逐部处理 ${stats.speedLabel(done, phase.isActive ? phase.totalWorks : done)} · 单部平均 ${format(stats.workMicros ~/ done)}',
          ),
        if (done > 0 && stats.elapsed.inMicroseconds > 0)
          line(
            '全流程 ${(done * 60000000 / stats.elapsed.inMicroseconds).toStringAsFixed(1)} 部/分',
          ),
        if (stats.scanPasses > 0)
          line(
            '目录扫描 ${stats.scanPasses} 轮 · 复用 ${stats.reusedDirectories} 个目录 · 限流退避 ${stats.scanRateLimits} 次',
          ),
        if (stats.phases.isNotEmpty)
          line(
            stats.phases.entries
                .map((e) => '${e.key} ${format(e.value)}')
                .join(' · '),
          ),
        line(
          '匹配 ${phase.matchedWorks} · 待复核 ${phase.reviewWorks} · 未识别 ${phase.unmatchedWorks}',
        ),
        line('其中跳过写入 ${stats.skipped} 部 · 处理异常 ${stats.failures} 部'),
        line(
          '已结束请求 ${sorted.fold<int>(0, (sum, e) => sum + e.value.count)} 次 · 超时 ${stats.timeouts} 次 · 重试或切换线路 ${stats.retries} 次',
          heading: true,
        ),
        if (stats.pending.isNotEmpty)
          line(
            '正在获取　${stats.pending.entries.map((e) => "${e.key} × ${e.value}").join("、")}',
          ),
        if (stats.lookups > 0)
          line(
            '元数据缓存命中 ${stats.hits}/${stats.lookups}（${(stats.hits * 100 / stats.lookups).toStringAsFixed(1)}%，含并发复用）',
          ),
        for (final entry in providers.entries)
          line(
            '${entry.key}　${entry.value.count} 次 · 合计 ${format(entry.value.micros)}',
            heading: true,
          ),
        for (final row in sorted)
          line(
            '${row.key}　${row.value.count} 次 · 累计 ${format(row.value.micros)} · 平均 ${format(row.value.micros ~/ row.value.count)}'
            ' · 超时 ${stats.timeoutCounts[row.key] ?? 0} · 重试或切线 ${stats.retryCounts[row.key] ?? 0}',
          ),
        line('作品入库累计 ${format(stats.persistMicros)}'),
        line('并发耗时会重叠。TMDB 随详情返回的图集计入「详情含图集」，独立艺术图请求单列。'),
        if (stats.slowest.isNotEmpty)
          line('耗时最长的作品 · 整部耗时与累计用时最长的环节（最多 10 部）', heading: true),
        for (final work in stats.slowest)
          line('${work.title}　${format(work.micros)} · ${work.stage}'),
      ],
    );
  }
}
