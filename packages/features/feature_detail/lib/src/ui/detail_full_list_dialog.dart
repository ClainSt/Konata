import 'dart:math' as math;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_frame_commit.dart';
import '../state/detail_supplementary_view_data.dart';
import '../state/work_detail_controller.dart';
import 'detail_media_list_content.dart';
import 'detail_secondary_filter_bar.dart';

/// 详情页「查看全部」全量选集 / 特典 / CD 网格毛玻璃弹窗。
class DetailFullListDialog extends StatefulWidget {
  /// 创建完整列表弹窗。
  const DetailFullListDialog({super.key, required this.content, required this.initialTabId, this.stillController});

  final DetailMediaListContent content;

  /// 仅在允许显示剧照时启用补图。
  final WorkDetailController? stillController;

  /// 初始选中内置标签页。
  final String initialTabId;

  @override
  State<DetailFullListDialog> createState() => _DetailFullListDialogState();
}

class _DetailFullListDialogState extends State<DetailFullListDialog> {
  final ScrollController _scrollCtrl = ScrollController();
  final _updatedPlayback = <String, PlaybackRecord>{};
  late String _activeTab = widget.initialTabId;
  String _filter = 'all';
  final _query = ValueNotifier<String>('');
  _StillBatch? _batch;
  Size? _resizedSize;
  late DetailListIndex _index = DetailListIndex(widget.content.bundle);

  @override
  void didUpdateWidget(covariant DetailFullListDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.stillController != widget.stillController) _batch = null;
    if (!identical(oldWidget.content.bundle, widget.content.bundle)) {
      _index = DetailListIndex(widget.content.bundle);
      if (_filter != 'all') {
        final valid = _activeTab == DetailDrawerTabIds.cd
            ? _index.cdGroups.chips.any((chip) => chip.key == _filter)
            : _filteredEpisodes().isNotEmpty;
        if (!valid) _filter = 'all';
      }
    }
  }

  void _resetScroll() {
    if (_scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
  }

  List<Episode> _filteredEpisodes() {
    final extras = _activeTab == DetailDrawerTabIds.extras;
    if (_filter == 'all') return extras ? _index.extras : _index.mains;
    if (extras) return _index.extrasByKind[_filter] ?? const [];
    for (final group in _index.seasonGroups) {
      if (group.seasonNumber.toString() == _filter) return group.episodes;
    }
    return const [];
  }

  @override
  void dispose() {
    _batch = null;
    _query.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.content.bundle;
    final mains = _index.mains;
    final extras = _index.extras;
    final cds = b.cdVariants;

    final externalTabs = widget.content.displayPreferences.filterTabs(b.visibleTabs);
    final external = externalTabs.where((t) => t.id == _activeTab).firstOrNull;
    final filters = _index.filtersFor(_activeTab, fullList: true, cdCount: cds.length);
    final screen = MediaQuery.sizeOf(context);
    final safe = MediaQuery.paddingOf(context);
    final maxWidth = math.max(240.0, screen.width - safe.horizontal - 24);
    final maxHeight = math.max(200.0, screen.height - safe.vertical - 24);
    final compact =
        screen.width < KonataAdaptiveTokens.compactContentWidth ||
        screen.height < KonataAdaptiveTokens.shortViewportHeight;
    final minWidth = math.min(620.0, maxWidth);
    final minHeight = math.min(480.0, maxHeight);
    final defaultWidth = compact ? maxWidth : (screen.width * 0.84).clamp(minWidth, math.min(1180.0, maxWidth));
    final defaultHeight = compact ? maxHeight : (screen.height * 0.82).clamp(minHeight, math.min(820.0, maxHeight));
    final dialogWidth = compact ? defaultWidth : (_resizedSize?.width ?? defaultWidth).clamp(minWidth, maxWidth);
    final dialogHeight = compact ? defaultHeight : (_resizedSize?.height ?? defaultHeight).clamp(minHeight, maxHeight);
    final canResize = !compact && !KonataAdaptiveTokens.isAndroid;

    final actions =
        widget.stillController != null &&
            (_activeTab == DetailDrawerTabIds.episodes || _activeTab == DetailDrawerTabIds.extras)
        ? _stillActions()
        : null;
    final stackActions = actions != null && dialogWidth < 560 && _batch != null;
    return KonataGlassDialog(
      width: dialogWidth.toDouble(),
      height: dialogHeight.toDouble(),
      title: '${b.work.title} · 完整列表',
      headerTrailing: SizedBox(
        width: screen.width < KonataAdaptiveTokens.compactContentWidth ? double.infinity : 260,
        child: KonataSearchField(
          key: const ValueKey('detail_full_list_search'),
          onChanged: (value) {
            _resetScroll();
            if (_batch != null && !_batch!.running) setState(() => _batch = null);
            _query.value = value;
          },
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DetailSecondaryFilterBar(
            activeTabId: _activeTab,
            mainEpisodeCount: mains.length,
            extraEpisodeCount: extras.length,
            cdCount: widget.content.displayPreferences.showCdTab ? cds.length : 0,
            externalTabs: externalTabs,
            scanCount: _index.scanCount,
            onDarkBackdrop: context.palette.isDark,
            compact: screen.width < KonataAdaptiveTokens.compactContentWidth,
            trailingAction: stackActions ? null : actions,
            subFilterChips: filters,
            activeSubFilterId: _filter,
            onSelectTab: (id) {
              if (_activeTab == id || _batch?.running == true) return;
              _resetScroll();
              setState(() {
                _batch = null;
                _activeTab = id;
                _filter = 'all';
              });
            },
            onSelectSubFilter: (id) {
              if (_filter == id || _batch?.running == true) return;
              _resetScroll();
              setState(() {
                _batch = null;
                _filter = id;
              });
            },
          ),
          if (stackActions)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(
                alignment: Alignment.centerRight,
                child: FittedBox(fit: BoxFit.scaleDown, child: actions),
              ),
            ),
          const SizedBox(height: 12),
          Expanded(
            child: ValueListenableBuilder<String>(
              valueListenable: _query,
              builder: (context, query, _) {
                final externalView = external?.viewBuilder(
                  ViewSlotContext(
                    platformContext: context,
                    workId: WorkId.trusted(b.work.id),
                    arguments: {
                      'workTitle': b.work.title,
                      'seriesId': b.work.seriesId,
                      'inlineRail': false,
                      'searchQuery': query,
                    },
                  ),
                );
                return externalView is Widget ? externalView : _buildGrid(context, query);
              },
            ),
          ),
          if (canResize)
            Align(
              alignment: Alignment.centerRight,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeDownRight,
                child: GestureDetector(
                  key: const ValueKey('detail_full_list_resize_handle'),
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: () => setState(() => _resizedSize = null),
                  onPanUpdate: (details) => setState(() {
                    _resizedSize = Size(
                      (dialogWidth + details.delta.dx * 2).clamp(minWidth, maxWidth),
                      (dialogHeight + details.delta.dy * 2).clamp(minHeight, maxHeight),
                    );
                  }),
                  child: KonataTooltip(
                    message: '调整大小',
                    child: SizedBox(
                      width: 28,
                      height: 20,
                      child: Icon(Icons.drag_handle_rounded, size: 18, color: context.palette.textMuted),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // 选择范围与当前搜索、季和分类保持一致，旧查询即使迟到也不能重新打开选择模式。
  Future<void> _beginSelection() async {
    final batch = _StillBatch();
    setState(() => _batch = batch);
    try {
      final items = await widget.stillController!.missingEpisodeStills(_matchingEpisodes(_query.value));
      if (!mounted || _batch != batch) return;
      if (items.isEmpty) {
        setState(() => _batch = null);
        showKonataToast(context, '当前列表没有需要补图的视频。');
        return;
      }
      setState(() {
        for (final item in items) {
          batch.options[item.episode.id] = item;
        }
      });
    } catch (_) {
      if (!mounted || _batch != batch) return;
      setState(() => _batch = null);
      showKonataToast(context, '无法检查本机缩略图，请重试。', isError: true);
    }
  }

  Future<void> _startBatch(_StillBatch batch) async {
    if (batch.running || batch.selected.isEmpty) return;
    final route = ModalRoute.of(context);
    bool cancelled() => _batch != batch || route?.isActive == false;
    setState(() => batch.running = true);
    try {
      await widget.stillController!.fillSelectedEpisodeStills(
        [for (final id in batch.selected) batch.options[id]!],
        isCancelled: cancelled,
        onSaved: (_) {
          if (!cancelled()) setState(() => batch.saved++);
        },
      );
      if (!mounted || cancelled()) return;
      final skipped = batch.selected.length - batch.saved;
      showKonataToast(
        context,
        skipped == 0 ? '已生成 ${batch.saved} 张缩略图。' : '已生成 ${batch.saved} 张，另有 $skipped 个视频读取失败或已变更。',
        isError: skipped > 0,
      );
    } catch (_) {
      if (mounted && !cancelled()) showKonataToast(context, '补图中断，已保存 ${batch.saved} 张。', isError: true);
    } finally {
      if (!cancelled()) setState(() => _batch = null);
    }
  }

  Widget _stillActions() {
    final batch = _batch;
    final all = batch != null && batch.selected.isNotEmpty && batch.selected.length == batch.options.length;
    return KonataGlassCapsule(
      radius: 999,
      groupBackdrop: false,
      backdropFilter: KonataTheme.blurFilterControl,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (batch == null)
            KonataPillButton.ghost(
              key: const Key('detail_fill_stills'),
              label: '抽帧补图',
              icon: Icons.movie_filter_rounded,
              compact: true,
              onPressed: _beginSelection,
            )
          else if (batch.running)
            KonataPillButton.ghost(
              label: '停止 (${batch.saved}/${batch.selected.length})',
              compact: true,
              onPressed: () => setState(() => _batch = null),
            )
          else ...[
            KonataCapsuleIconButton(
              key: const Key('detail_cancel_stills'),
              icon: Icons.close_rounded,
              tooltip: '退出选择',
              color: context.palette.textSecondary,
              size: 16,
              fixedSize: 32,
              onTap: () => setState(() => _batch = null),
            ),
            KonataPillButton.ghost(
              compact: true,
              label: all ? '取消全选' : '全选',
              onPressed: batch.options.isEmpty
                  ? null
                  : () => setState(() {
                      if (all) {
                        batch.selected.clear();
                      } else {
                        batch.selected.addAll(batch.options.keys);
                      }
                    }),
            ),
            KonataTooltip(
              message: '自动选帧并保存到本机，读取远程视频会使用网络流量',
              child: KonataPillButton.primary(
                compact: true,
                label: '抽帧补图 (${batch.selected.length})',
                onPressed: batch.selected.isEmpty ? null : () => _startBatch(batch),
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<Episode> _matchingEpisodes(String input) {
    final query = input.trim().toLowerCase();
    final episodes = _filteredEpisodes();
    if (query.isEmpty) return episodes;
    bool matches(String value) => value.toLowerCase().contains(query);
    return episodes
        .where(
          (e) =>
              matches(e.title ?? '') ||
              matches('${e.episodeNumber ?? ''}') ||
              widget.content.bundle.variantsForEpisode(e.id).any((v) => matches(v.fileName)),
        )
        .toList(growable: false);
  }

  Widget _buildGrid(BuildContext context, String input) {
    final query = input.trim().toLowerCase();
    bool matches(String value) => value.toLowerCase().contains(query);
    if (_activeTab == DetailDrawerTabIds.cd) {
      final album = _index.tracksForAlbum(_filter);
      final cds = query.isEmpty
          ? album
          : album.where((v) => matches(v.fileName) || matches(v.relativePath)).toList(growable: false);
      return _buildRows<MediaVariant>(
        items: cds,
        maxExtent: 176,
        itemBuilder: (v, colWidth, scaler) =>
            widget.content.cdCard(v, onDarkBackdrop: context.palette.isDark, columnWidth: colWidth, textScaler: scaler),
      );
    }
    final batch = _batch;
    return _buildRows<Episode>(
      items: _matchingEpisodes(query),
      maxExtent: 256,
      itemBuilder: (ep, colWidth, scaler) => widget.content.episodeCard(
        ep,
        index: _index,
        onDarkBackdrop: context.palette.isDark,
        columnWidth: colWidth,
        textScaler: scaler,
        stillSelected: batch?.selected.contains(ep.id),
        onSelectStill: batch != null && !batch.running && batch.options.containsKey(ep.id)
            ? () => setState(() {
                if (!batch.selected.remove(ep.id)) batch.selected.add(ep.id);
              })
            : null,
        updatedPlayback: _updatedPlayback[ep.id],
        onSaved: (record) {
          if (mounted) setState(() => _updatedPlayback[ep.id] = record);
        },
      ),
    );
  }

  // 按真实卡片高度紧凑分行，避免固定网格比例造成文字裁切。
  Widget _buildRows<T>({
    required List<T> items,
    required double maxExtent,
    required Widget Function(T item, double colWidth, TextScaler scaler) itemBuilder,
  }) {
    if (items.isEmpty) {
      return const Center(child: Text('没有符合当前筛选条件的文件'));
    }
    final scaler = MediaQuery.textScalerOf(context);
    return KonataDraggableScrollbar(
      controller: _scrollCtrl,
      builder: (_, ctrl) => LayoutBuilder(
        builder: (_, constraints) {
          const spacing = 12.0;
          final usableWidth = math.max(120.0, constraints.maxWidth);
          final columns = math.max(1, ((usableWidth + spacing) / (maxExtent + spacing)).ceil());
          final colWidth = math.max(48.0, (usableWidth - spacing * (columns - 1)) / columns);
          return ListView.separated(
            key: ValueKey('detail_full_list_$_activeTab'),
            controller: ctrl,
            scrollCacheExtent: const ScrollCacheExtent.pixels(320),
            addAutomaticKeepAlives: false,
            padding: const EdgeInsets.only(bottom: 6),
            itemCount: (items.length + columns - 1) ~/ columns,
            separatorBuilder: (_, _) => const SizedBox(height: 10),
            itemBuilder: (_, row) => RepaintBoundary(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var col = 0; col < columns; col++) ...[
                    if (col > 0) const SizedBox(width: spacing),
                    Expanded(
                      child: row * columns + col < items.length
                          ? itemBuilder(items[row * columns + col], colWidth, scaler)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 以本次选择对象的身份隔离关闭、切换筛选和重新开始后的异步回调。
final class _StillBatch {
  final options = <String, DetailFrameSource>{};
  final selected = <String>{};
  bool running = false;
  int saved = 0;
}
