import 'dart:math' as math;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_edit_models.dart';
import '../data/file_mapping_batch.dart';
import 'episode_slot_picker_popover.dart';

enum _MappingCategoryFilter { all, main, extra }

/// 多物理文件剧集/特典批量映射、顺序顺延编号及单行精准修正面板。
class FileMappingPanel extends StatefulWidget {
  /// 创建文件映射修正面板。
  const FileMappingPanel({
    super.key,
    required this.rows,
    required this.selectedVariantIds,
    required this.referenceEpisodes,
    required this.defaultMainSeason,
    required this.saving,
    required this.hasLockedMappings,
    required this.onChanged,
    required this.onResetAutoMappings,
    this.onSplitSelectedToNewWork,
    this.onMoveSelectedToExistingWork,
  });

  /// 当前作品下所有物理视频行编辑模型。
  final List<EditableFileMappingRow> rows;

  /// 多选框当前勾选的物理版本主键集合。
  final Set<String> selectedVariantIds;

  /// 参考正片与特别篇剧集目录。
  final List<Episode> referenceEpisodes;

  /// 默认正片季号。
  final int defaultMainSeason;

  /// 是否处于异步保存中。
  final bool saving;

  /// 是否已有手动锁定的文件映射。
  final bool hasLockedMappings;

  /// 任一勾选、编号或分类发生变更时通知宿主刷新状态。
  final VoidCallback onChanged;

  /// 解除全部手动映射锁定并恢复自动重映射回调。
  final VoidCallback onResetAutoMappings;

  /// 将勾选文件拆分为独立作品回调。
  final ValueChanged<List<String>>? onSplitSelectedToNewWork;

  /// 将勾选文件迁移并入库内其他作品回调。
  final ValueChanged<List<String>>? onMoveSelectedToExistingWork;

  @override
  State<FileMappingPanel> createState() => _FileMappingPanelState();
}

class _FileMappingPanelState extends State<FileMappingPanel> {
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _seqSeasonCtrl = TextEditingController();
  final TextEditingController _seqStartEpCtrl = TextEditingController(
    text: '1',
  );
  final ScrollController _listScrollCtrl = ScrollController();
  final _toolsKey = GlobalKey();

  String _query = '';
  _MappingCategoryFilter _filter = _MappingCategoryFilter.all;
  String? _anchorId;

  @override
  void initState() {
    super.initState();
    _seqSeasonCtrl.text = _mainSeason.toString();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _seqSeasonCtrl.dispose();
    _seqStartEpCtrl.dispose();
    _listScrollCtrl.dispose();
    super.dispose();
  }

  bool get _isShiftPressed =>
      HardwareKeyboard.instance.logicalKeysPressed.contains(
        LogicalKeyboardKey.shiftLeft,
      ) ||
      HardwareKeyboard.instance.logicalKeysPressed.contains(
        LogicalKeyboardKey.shiftRight,
      );

  String _parentFolder(String relativePath) {
    final norm = relativePath.replaceAll('\\', '/');
    final idx = norm.lastIndexOf('/');
    if (idx <= 0) return '(根目录)';
    return norm.substring(0, idx);
  }

  List<EditableFileMappingRow> _filteredRows() {
    final q = _query.trim().toLowerCase();
    return widget.rows
        .where((r) {
          if (_filter == _MappingCategoryFilter.main &&
              r.category != EpisodeCategory.main) {
            return false;
          }
          if (_filter == _MappingCategoryFilter.extra &&
              r.category != EpisodeCategory.extra) {
            return false;
          }
          if (q.isEmpty) return true;
          return r.variant.relativePath.toLowerCase().contains(q) ||
              r.variant.fileName.toLowerCase().contains(q);
        })
        .toList(growable: false);
  }

  void _handleCheckboxTap(List<EditableFileMappingRow> visibleRows, int index) {
    final row = visibleRows[index];
    final nextSelected = !widget.selectedVariantIds.contains(row.variant.id);
    final anchor = _isShiftPressed && _anchorId != null
        ? visibleRows.indexWhere((r) => r.variant.id == _anchorId)
        : -1;
    if (anchor >= 0) {
      final start = math.min(anchor, index);
      final end = math.max(anchor, index);
      for (var i = start; i <= end; i++) {
        final id = visibleRows[i].variant.id;
        if (nextSelected) {
          widget.selectedVariantIds.add(id);
        } else {
          widget.selectedVariantIds.remove(id);
        }
      }
    } else {
      if (nextSelected) {
        widget.selectedVariantIds.add(row.variant.id);
      } else {
        widget.selectedVariantIds.remove(row.variant.id);
      }
    }
    _anchorId = row.variant.id;
    setState(() {});
    widget.onChanged();
  }

  void _selectSubfolder(String folderPath) {
    for (final r in _filteredRows()) {
      if (_parentFolder(r.variant.relativePath) == folderPath) {
        widget.selectedVariantIds.add(r.variant.id);
      }
    }
    setState(() {});
    widget.onChanged();
  }

  int get _mainSeason => widget.defaultMainSeason == 0 && _hasSeasonZero
      ? 0
      : math.max(1, widget.defaultMainSeason);

  bool get _hasSeasonZero => widget.referenceEpisodes.any(
    (ep) => ep.category == EpisodeCategory.main && ep.seasonNumber == 0,
  );

  void _editSelection(void Function(List<EditableFileMappingRow>) change) {
    if (widget.saving) return;
    final selected = [
      for (final row in _filteredRows())
        if (widget.selectedVariantIds.contains(row.variant.id)) row,
    ];
    if (selected.isEmpty) return;
    try {
      change(selected);
    } on FormatException catch (error) {
      showKonataToast(context, error.message, isError: true);
      return;
    }
    setState(() {});
    widget.onChanged();
  }

  void _applyCategoryToSelected(EpisodeCategory category) {
    _editSelection(
      (rows) => FileMappingBatch.categorize(
        rows,
        category,
        episodes: widget.referenceEpisodes,
        rows: widget.rows,
        mainSeason: _mainSeason,
      ),
    );
  }

  void _applySequentialNumbering() {
    _editSelection((rows) {
      final season = int.tryParse(_seqSeasonCtrl.text.trim(), radix: 10);
      final start = int.tryParse(_seqStartEpCtrl.text.trim(), radix: 10);
      if (season == null || start == null || (season == 0 && !_hasSeasonZero)) {
        throw const FormatException('请输入有效的季号和正整数起始集');
      }
      FileMappingBatch.renumber(rows, season: season, start: start);
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final visibleRows = _filteredRows();
    final selectedIds = [
      for (final r in visibleRows)
        if (widget.selectedVariantIds.contains(r.variant.id)) r.variant.id,
    ];
    final selectedCount = selectedIds.length;
    final hidden = widget.selectedVariantIds.length - selectedCount;
    final folderSet = <String>{
      for (final r in visibleRows) _parentFolder(r.variant.relativePath),
    };
    final allVisibleSelected =
        visibleRows.isNotEmpty &&
        visibleRows.every(
          (r) => widget.selectedVariantIds.contains(r.variant.id),
        );

    final tools = Column(
      key: _toolsKey,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final search = KonataSoftTextField(
              controller: _searchCtrl,
              dense: true,
              prefixIcon: Icons.search_rounded,
              hintText: '筛选文件名或子目录路径...',
              onChanged: (v) => setState(() {
                _query = v;
                _anchorId = null;
              }),
            );
            final filter = KonataSegmentedCapsule<_MappingCategoryFilter>(
              compact: true,
              selected: _filter,
              onChanged: (next) => setState(() {
                _filter = next;
                _anchorId = null;
              }),
              options: const [
                KonataSegmentOption(
                  value: _MappingCategoryFilter.all,
                  label: '全部',
                ),
                KonataSegmentOption(
                  value: _MappingCategoryFilter.main,
                  label: '正片',
                ),
                KonataSegmentOption(
                  value: _MappingCategoryFilter.extra,
                  label: '特典',
                ),
              ],
            );
            if (constraints.maxWidth < 420) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [search, const SizedBox(height: 6), filter],
              );
            }
            return Row(
              children: [
                Expanded(child: search),
                const SizedBox(width: 8),
                filter,
              ],
            );
          },
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            KonataPillButton.ghost(
              label: allVisibleSelected ? '取消全选' : '全选可见',
              compact: true,
              onPressed: widget.saving || visibleRows.isEmpty
                  ? null
                  : () {
                      setState(() {
                        _anchorId = null;
                        if (allVisibleSelected) {
                          for (final r in visibleRows) {
                            widget.selectedVariantIds.remove(r.variant.id);
                          }
                        } else {
                          for (final r in visibleRows) {
                            widget.selectedVariantIds.add(r.variant.id);
                          }
                        }
                      });
                      widget.onChanged();
                    },
            ),
            if (hidden > 0)
              Text(
                '已隐藏 $hidden 项勾选，本次批量操作不含这些文件',
                style: KonataTheme.captionStyle(p),
              ),
            if (widget.hasLockedMappings)
              KonataPillButton.ghost(
                label: '恢复自动映射',
                icon: Icons.restart_alt_rounded,
                compact: true,
                onPressed: widget.saving ? null : widget.onResetAutoMappings,
              ),
            if (folderSet.isNotEmpty &&
                (folderSet.length > 1 ||
                    visibleRows.length != widget.rows.length))
              SizedBox(
                width: 220,
                child: KonataDropdown<String>(
                  key: const ValueKey('mapping_folder_select'),
                  hintText: '按目录批选',
                  dense: true,
                  enabled: !widget.saving,
                  menuWidth: 480,
                  options: [
                    for (final dir in folderSet)
                      KonataDropdownOption(
                        value: dir,
                        label: dir.split('/').last,
                        subtitle: dir,
                      ),
                  ],
                  onChanged: _selectSubfolder,
                ),
              ),
          ],
        ),
        if (selectedCount > 0) ...[
          const SizedBox(height: 8),
          KonataSurfaceCard(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '已选 $selectedCount 项：',
                  style: TextStyle(
                    color: p.textSecondary,
                    fontSize: KonataTheme.fontSizeCaption,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                KonataPillButton.secondary(
                  label: '设为正片',
                  compact: true,
                  onPressed: widget.saving
                      ? null
                      : () => _applyCategoryToSelected(EpisodeCategory.main),
                ),
                KonataPillButton.secondary(
                  label: '设为特典',
                  compact: true,
                  onPressed: widget.saving
                      ? null
                      : () => _applyCategoryToSelected(EpisodeCategory.extra),
                ),
                KonataPillButton.ghost(
                  label: '集数 -1',
                  compact: true,
                  onPressed: widget.saving
                      ? null
                      : () => _editSelection(
                          (rows) => FileMappingBatch.offset(rows, -1),
                        ),
                ),
                KonataPillButton.ghost(
                  label: '集数 +1',
                  compact: true,
                  onPressed: widget.saving
                      ? null
                      : () => _editSelection(
                          (rows) => FileMappingBatch.offset(rows, 1),
                        ),
                ),
                SizedBox(
                  width: 58,
                  child: KonataSoftTextField(
                    controller: _seqSeasonCtrl,
                    dense: true,
                    hintText: '季',
                  ),
                ),
                SizedBox(
                  width: 66,
                  child: KonataSoftTextField(
                    controller: _seqStartEpCtrl,
                    dense: true,
                    hintText: '起始集',
                  ),
                ),
                KonataPillButton.secondary(
                  label: '顺延编号',
                  compact: true,
                  onPressed: widget.saving ? null : _applySequentialNumbering,
                ),
                if (widget.onSplitSelectedToNewWork != null)
                  KonataPillButton.secondary(
                    label: '拆为独立作品',
                    compact: true,
                    onPressed: widget.saving
                        ? null
                        : () => widget.onSplitSelectedToNewWork!(selectedIds),
                  ),
                if (widget.onMoveSelectedToExistingWork != null)
                  KonataPillButton.secondary(
                    label: '移至已有作品',
                    compact: true,
                    onPressed: widget.saving
                        ? null
                        : () =>
                              widget.onMoveSelectedToExistingWork!(selectedIds),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
      ],
    );
    final entries = visibleRows.isEmpty
        ? SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Text(
                '未找到匹配的物理文件记录',
                style: KonataTheme.bodyLabelStyle(p, color: p.textSecondary),
              ),
            ),
          )
        : SliverList.separated(
            itemCount: visibleRows.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (_, index) {
              final row = visibleRows[index];
              final checked = widget.selectedVariantIds.contains(
                row.variant.id,
              );
              return _FileMappingRowTile(
                key: ValueKey(row.variant.id),
                rows: widget.rows,
                row: row,
                checked: checked,
                enabled: !widget.saving,
                referenceEpisodes: widget.referenceEpisodes,
                defaultMainSeason: _mainSeason,
                onToggleCheck: () => _handleCheckboxTap(visibleRows, index),
                onPickedSlot: (edit, special) {
                  if (edit.variantId != row.variant.id || widget.saving) return;
                  setState(() {
                    row.category = edit.category;
                    row.seasonNumber = edit.seasonNumber;
                    row.episodeNumber = edit.episodeNumber;
                    row.targetEpisodeId = edit.target?.id;
                    row.episodeNumberEnd = edit.target?.end;
                    row.extraType = edit.extraType ?? row.initialExtraType;
                    row.isTmdbSpecial = special;
                  });
                  widget.onChanged();
                },
              );
            },
          );
    // 面板空间充足时保留固定工具区。键盘或大字号挤压列表时让工具与文件共用滚动区域。
    return LayoutBuilder(
      builder: (context, bounds) {
        final fixed =
            bounds.maxHeight >= 400 &&
            bounds.maxWidth >= 640 &&
            MediaQuery.textScalerOf(context).scale(16) < 21;
        final list = KonataDraggableScrollbar(
          controller: _listScrollCtrl,
          builder: (_, ctrl) => CustomScrollView(
            controller: ctrl,
            slivers: [
              if (!fixed) SliverToBoxAdapter(child: tools),
              entries,
            ],
          ),
        );
        if (!fixed) return list;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            tools,
            Expanded(child: list),
          ],
        );
      },
    );
  }
}

class _FileMappingRowTile extends StatelessWidget {
  const _FileMappingRowTile({
    super.key,
    required this.rows,
    required this.row,
    required this.checked,
    required this.enabled,
    required this.referenceEpisodes,
    required this.defaultMainSeason,
    required this.onToggleCheck,
    required this.onPickedSlot,
  });

  final EditableFileMappingRow row;
  final List<EditableFileMappingRow> rows;
  final bool checked;
  final bool enabled;
  final List<Episode> referenceEpisodes;
  final int defaultMainSeason;
  final VoidCallback onToggleCheck;
  final void Function(EpisodeFileMappingEdit edit, bool special) onPickedSlot;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return KonataSurfaceCard(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      borderColor: checked ? p.accent : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < 460;
          final fileInfo = Builder(
            builder: (anchorContext) {
              Future<void> openFileMenu() async {
                final choice = await showKonataGlassDialog<String>(
                  context: anchorContext,
                  builder: (dialogContext) => KonataGlassDialog(
                    title: '文件信息',
                    width: 520,
                    maxHeight: 480,
                    actions: [
                      KonataPillButton.secondary(
                        label: '复制文件名',
                        compact: true,
                        onPressed: () =>
                            Navigator.of(dialogContext).pop('name'),
                      ),
                      KonataPillButton.primary(
                        label: '复制相对路径',
                        compact: true,
                        onPressed: () =>
                            Navigator.of(dialogContext).pop('path'),
                      ),
                    ],
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text('文件名', style: KonataTheme.captionStyle(p)),
                          const SizedBox(height: 6),
                          SelectableText(
                            row.variant.fileName,
                            style: KonataTheme.bodyLabelStyle(p),
                          ),
                          const SizedBox(height: 16),
                          Text('相对路径', style: KonataTheme.captionStyle(p)),
                          const SizedBox(height: 6),
                          SelectableText(
                            row.variant.relativePath,
                            style: KonataTheme.bodyLabelStyle(p),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
                if (choice == null || !anchorContext.mounted) return;
                await Clipboard.setData(
                  ClipboardData(
                    text: choice == 'name'
                        ? row.variant.fileName
                        : row.variant.relativePath,
                  ),
                );
                if (anchorContext.mounted) {
                  showKonataToast(anchorContext, '已复制');
                }
              }

              return GestureDetector(
                key: ValueKey('mapping_file_info_${row.variant.id}'),
                behavior: HitTestBehavior.opaque,
                onLongPress: openFileMenu,
                onSecondaryTap: openFileMenu,
                child: KonataTooltip(
                  message:
                      '${row.variant.fileName}\n${row.variant.relativePath}',
                  triggerMode: TooltipTriggerMode.manual,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        row.variant.fileName,
                        maxLines: narrow ? 3 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: KonataTheme.bodyLabelStyle(
                          p,
                          fontSize: KonataTheme.fontSizeCaption,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        row.variant.relativePath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: KonataTheme.captionStyle(p).copyWith(
                          color: p.textMuted,
                          fontSize: KonataTheme.fontSizeCaptionXs,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
          final picker = EpisodeSlotPickerButton(
            row: row,
            referenceEpisodes: referenceEpisodes,
            defaultMainSeason: defaultMainSeason,
            enabled: enabled,
            rows: rows,
            onMappingPicked: onPickedSlot,
          );
          return Row(
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: enabled ? onToggleCheck : null,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Container(
                    width: 18,
                    height: 18,
                    decoration: BoxDecoration(
                      color: checked ? p.accent : p.softFill,
                      borderRadius: KonataTheme.borderRadiusXs,
                      border: Border.all(
                        color: checked ? p.accent : p.hairline,
                        width: 1.2,
                      ),
                    ),
                    child: checked
                        ? const Icon(
                            Icons.check_rounded,
                            size: 13,
                            color: KonataTheme.pureWhite,
                          )
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: narrow
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [fileInfo, const SizedBox(height: 8), picker],
                      )
                    : fileInfo,
              ),
              if (!narrow) ...[
                const SizedBox(width: 10),
                SizedBox(width: 170, child: picker),
              ],
            ],
          );
        },
      ),
    );
  }
}
