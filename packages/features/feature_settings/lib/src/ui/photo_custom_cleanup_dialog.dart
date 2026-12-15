import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import '../data/photos_cleanup_scanner.dart';

/// 自定义分类清理结果载荷。
final class PhotoCustomCleanupSelection {
  /// 创建清理选择结果。
  const PhotoCustomCleanupSelection({
    required this.categories,
    this.workId,
    this.workDirKeys = const <String>{},
  });

  /// 需要清理的图片分类集合。
  final Set<PhotoStorageCategory> categories;

  /// 限定清理的单个作品主键（兼容单选调用方）。
  final String? workId;

  /// 需要清理的目标作品目录键集合。
  final Set<String> workDirKeys;
}

/// 以居中宽幅可拖拽毛玻璃弹窗打开「本地图片自定义清理」。
Future<PhotoCustomCleanupSelection?> showPhotoCustomCleanupDialog(
  BuildContext context, {
  required PhotosCleanupSnapshot snapshot,
  Future<({int removedFiles, int freedBytes})> Function(
    PhotoCustomCleanupSelection selection,
  )?
  onExecuteCleanup,
}) {
  return showKonataGlassDialog<PhotoCustomCleanupSelection>(
    context: context,
    builder: (_) => _PhotoCustomCleanupDialog(
      snapshot: snapshot,
      onExecuteCleanup: onExecuteCleanup,
    ),
  );
}

class _PhotoCustomCleanupDialog extends StatefulWidget {
  const _PhotoCustomCleanupDialog({
    required this.snapshot,
    this.onExecuteCleanup,
  });

  final PhotosCleanupSnapshot snapshot;
  final Future<({int removedFiles, int freedBytes})> Function(
    PhotoCustomCleanupSelection selection,
  )?
  onExecuteCleanup;

  @override
  State<_PhotoCustomCleanupDialog> createState() =>
      _PhotoCustomCleanupDialogState();
}

class _PhotoCustomCleanupDialogState extends State<_PhotoCustomCleanupDialog> {
  static const Set<PhotoStorageCategory> _defaultRegenerable = {
    PhotoStorageCategory.thumbnails,
    PhotoStorageCategory.scans,
  };

  final TextEditingController _filterCtrl = TextEditingController();
  final ScrollController _workListCtrl = ScrollController();

  final Set<PhotoStorageCategory> _selectedCategories =
      Set<PhotoStorageCategory>.from(_defaultRegenerable);
  final Set<String> _selectedWorkDirKeys = <String>{};
  bool _cleaning = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _selectedWorkDirKeys.addAll(
      widget.snapshot.workEntries.map((e) => e.workDirKey),
    );
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    _workListCtrl.dispose();
    super.dispose();
  }

  List<WorkPhotoStorageEntry> _filterEntries(
    List<WorkPhotoStorageEntry> entries,
  ) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return entries;
    return entries
        .where(
          (e) =>
              e.displayTitle.toLowerCase().contains(q) ||
              e.workDirKey.toLowerCase().contains(q),
        )
        .toList(growable: false);
  }

  Future<void> _executeCleanup(List<WorkPhotoStorageEntry> selected) async {
    if (_cleaning) return;
    final targets = selected
        .where(
          (entry) => entry.statForCategories(_selectedCategories).files > 0,
        )
        .toList(growable: false);
    if (targets.isEmpty) return;
    final selection = PhotoCustomCleanupSelection(
      categories: Set<PhotoStorageCategory>.unmodifiable(_selectedCategories),
      workId: targets.length == 1 ? targets.single.workId : null,
      workDirKeys: Set<String>.unmodifiable(targets.map((e) => e.workDirKey)),
    );

    final executor = widget.onExecuteCleanup;
    if (executor == null) {
      completeKonataDialog(context, selection);
      return;
    }

    setState(() => _cleaning = true);
    try {
      final res = await executor(selection);
      if (!mounted || ModalRoute.of(context)?.isActive != true) return;
      final formatted = PhotosCleanupScanner.formatBytes(res.freedBytes);
      showKonataToast(context, '已清理 ${res.removedFiles} 张图片，释放 $formatted');
      completeKonataDialog(context, selection);
    } catch (_) {
      if (!mounted) return;
      setState(() => _cleaning = false);
      showKonataToast(context, '清理未完成，请刷新统计后重试', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final entries = widget.snapshot.workEntries;
    final filtered = _filterEntries(entries);
    final viewport = MediaQuery.sizeOf(context);
    final maxSafeWidth = math.max(
      220.0,
      viewport.width - KonataTheme.dialogViewportMargin * 2,
    );
    final dialogWidth = math.min(
      maxSafeWidth,
      (viewport.width * 0.68).clamp(680.0, 860.0),
    );
    final dialogHeight = math.min(
      680.0,
      math.max(260.0, viewport.height * 0.82),
    );

    final includesMetadataArt =
        _selectedCategories.contains(PhotoStorageCategory.posters) ||
        _selectedCategories.contains(PhotoStorageCategory.backdrops) ||
        _selectedCategories.contains(PhotoStorageCategory.logos);

    // 搜索隐藏的作品保留勾选状态，但不参与本次预估及清理。
    final selectedEntries = filtered
        .where((e) => _selectedWorkDirKeys.contains(e.workDirKey))
        .toList(growable: false);
    final perCategoryStats = <PhotoStorageCategory, PhotoCategoryStat>{
      for (final cat in PhotoStorageCategory.values)
        cat: PhotoCategoryStat(
          bytes: selectedEntries.fold<int>(
            0,
            (sum, e) => sum + (e.byCategory[cat]?.bytes ?? 0),
          ),
          files: selectedEntries.fold<int>(
            0,
            (sum, e) => sum + (e.byCategory[cat]?.files ?? 0),
          ),
        ),
    };

    var estimatedBytes = 0;
    var estimatedFiles = 0;
    for (final entry in selectedEntries) {
      final hit = entry.statForCategories(_selectedCategories);
      estimatedBytes += hit.bytes;
      estimatedFiles += hit.files;
    }

    final filters = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            Text(
              '1. 选择要清理的图片类别',
              style: TextStyle(
                color: p.textPrimary,
                fontSize: KonataTheme.fontSizeBody,
                fontWeight: FontWeight.w600,
              ),
            ),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                KonataPillButton.ghost(
                  label: '仅微缩图',
                  compact: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  onPressed: _cleaning
                      ? null
                      : () => setState(() {
                          _selectedCategories
                            ..clear()
                            ..addAll(_defaultRegenerable);
                        }),
                ),
                KonataPillButton.ghost(
                  label: '全选类别',
                  compact: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  onPressed: _cleaning
                      ? null
                      : () => setState(() {
                          _selectedCategories.addAll(
                            PhotoStorageCategory.values,
                          );
                        }),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, chipBox) {
            if (chipBox.maxWidth >= 520) {
              return Row(
                children: [
                  for (
                    var i = 0;
                    i < PhotoStorageCategory.values.length;
                    i++
                  ) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(
                      child: _CleanupCategoryChip(
                        category: PhotoStorageCategory.values[i],
                        stat:
                            perCategoryStats[PhotoStorageCategory.values[i]] ??
                            PhotoCategoryStat.zero,
                        selected: _selectedCategories.contains(
                          PhotoStorageCategory.values[i],
                        ),
                        onTap: _cleaning
                            ? null
                            : () {
                                final cat = PhotoStorageCategory.values[i];
                                setState(() {
                                  if (!_selectedCategories.remove(cat)) {
                                    _selectedCategories.add(cat);
                                  }
                                });
                              },
                      ),
                    ),
                  ],
                ],
              );
            }
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final cat in PhotoStorageCategory.values)
                  SizedBox(
                    width: math.max(112.0, (chipBox.maxWidth - 8) / 2),
                    child: _CleanupCategoryChip(
                      category: cat,
                      stat: perCategoryStats[cat] ?? PhotoCategoryStat.zero,
                      selected: _selectedCategories.contains(cat),
                      onTap: _cleaning
                          ? null
                          : () => setState(() {
                              if (!_selectedCategories.remove(cat)) {
                                _selectedCategories.add(cat);
                              }
                            }),
                    ),
                  ),
              ],
            );
          },
        ),
        if (includesMetadataArt) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            decoration: BoxDecoration(
              color: p.warningBadge.bg,
              borderRadius: KonataTheme.borderRadiusControl,
              border: Border.all(color: p.warningBadge.border, width: 1),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  size: 15,
                  color: p.warningBadge.fg,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '手动选择的图片会保留。清理的海报、背景和徽标缓存可通过刷新元数据恢复。',
                    style: TextStyle(
                      color: p.warningBadge.fg,
                      fontSize: KonataTheme.fontSizeCaption,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              runSpacing: 4,
              children: [
                Text(
                  '2. 选择目标作品',
                  style: TextStyle(
                    color: p.textPrimary,
                    fontSize: KonataTheme.fontSizeBody,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  '已选 ${selectedEntries.length} / ${filtered.length} 部作品',
                  style: TextStyle(
                    color: p.textSecondary,
                    fontSize: KonataTheme.fontSizeBodyXs,
                    fontFeatures: KonataPlaybackTokens.tabularNumbers,
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                KonataPillButton.ghost(
                  label: '全选',
                  compact: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  onPressed: _cleaning || filtered.isEmpty
                      ? null
                      : () => setState(() {
                          _selectedWorkDirKeys.addAll(
                            filtered.map((e) => e.workDirKey),
                          );
                        }),
                ),
                KonataPillButton.ghost(
                  label: '取消全选',
                  compact: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  onPressed: _cleaning || selectedEntries.isEmpty
                      ? null
                      : () => setState(() {
                          if (_query.trim().isEmpty) {
                            _selectedWorkDirKeys.clear();
                          } else {
                            _selectedWorkDirKeys.removeAll(
                              filtered.map((e) => e.workDirKey),
                            );
                          }
                        }),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        KonataSoftTextField(
          controller: _filterCtrl,
          dense: true,
          prefixIcon: Icons.search_rounded,
          hintText: '按作品名称或目录筛选...',
          suffix: _query.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.close_rounded, size: 16),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 24,
                    minHeight: 24,
                  ),
                  onPressed: () {
                    _filterCtrl.clear();
                    setState(() => _query = '');
                  },
                ),
          onChanged: (v) => setState(() => _query = v),
        ),
        const SizedBox(height: 8),
      ],
    );
    final footer = AdaptiveResponsiveRow(
      minLeadingWidth: 160,
      estimatedTrailingWidth: 170,
      leading: Text(
        '预计释放：'
        '${PhotosCleanupScanner.formatBytes(estimatedBytes)}'
        '（共 $estimatedFiles 张图片）',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: estimatedFiles > 0 ? p.textPrimary : p.textSecondary,
          fontSize: KonataTheme.fontSizeBodySm,
          fontWeight: FontWeight.w600,
          fontFeatures: KonataPlaybackTokens.tabularNumbers,
        ),
      ),
      trailing: Wrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          KonataPillButton.secondary(
            label: '取消',
            compact: true,
            onPressed: _cleaning
                ? null
                : () => Navigator.of(context).maybePop(),
          ),
          KonataPillButton.danger(
            label: _cleaning ? '清理中...' : '清理所选',
            icon: Icons.delete_sweep_outlined,
            compact: true,
            onPressed: (!_cleaning && estimatedFiles > 0)
                ? () => _executeCleanup(selectedEntries)
                : null,
          ),
        ],
      ),
    );

    return KonataGlassDialog(
      title: '自定义图片清理',
      width: dialogWidth,
      height: dialogHeight,
      child: LayoutBuilder(
        builder: (context, box) {
          // 键盘压缩横向视口时，操作区随内容一起滚动，给输入框保留可视空间。
          final compact = box.maxHeight < 220;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: KonataDraggableScrollbar(
                  controller: _workListCtrl,
                  builder: (_, ctrl) => CustomScrollView(
                    controller: ctrl,
                    slivers: [
                      SliverToBoxAdapter(child: filters),
                      if (filtered.isEmpty)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 18),
                            child: Center(
                              child: Text(
                                entries.isEmpty ? '当前媒体库与磁盘目录均暂无记录' : '没有匹配的作品',
                                style: TextStyle(
                                  color: p.textMuted,
                                  fontSize: KonataTheme.fontSizeBodySm,
                                ),
                              ),
                            ),
                          ),
                        )
                      else
                        DecoratedSliver(
                          decoration: BoxDecoration(
                            color: p.surface,
                            borderRadius: KonataTheme.borderRadiusCard,
                            border: Border.all(color: p.hairline, width: 1),
                          ),
                          sliver: SliverPadding(
                            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                            sliver: SliverList.separated(
                              itemCount: filtered.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 6),
                              itemBuilder: (_, idx) {
                                final entry = filtered[idx];
                                final checked = _selectedWorkDirKeys.contains(
                                  entry.workDirKey,
                                );
                                final hit = entry.statForCategories(
                                  _selectedCategories,
                                );
                                return _WorkPhotoCleanupRow(
                                  entry: entry,
                                  checked: checked,
                                  hitStat: hit,
                                  onToggle: _cleaning
                                      ? null
                                      : () => setState(() {
                                          if (!_selectedWorkDirKeys.remove(
                                            entry.workDirKey,
                                          )) {
                                            _selectedWorkDirKeys.add(
                                              entry.workDirKey,
                                            );
                                          }
                                        }),
                                );
                              },
                            ),
                          ),
                        ),
                      if (compact) SliverToBoxAdapter(child: footer),
                    ],
                  ),
                ),
              ),
              if (!compact) ...[const SizedBox(height: 12), footer],
            ],
          );
        },
      ),
    );
  }
}

class _CleanupCategoryChip extends StatefulWidget {
  const _CleanupCategoryChip({
    required this.category,
    required this.stat,
    required this.selected,
    required this.onTap,
  });

  final PhotoStorageCategory category;
  final PhotoCategoryStat stat;
  final bool selected;
  final VoidCallback? onTap;

  @override
  State<_CleanupCategoryChip> createState() => _CleanupCategoryChipState();
}

class _CleanupCategoryChipState extends State<_CleanupCategoryChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final selected = widget.selected;
    final accentColors = p.accentBadge;
    final bg = selected
        ? accentColors.bg
        : (_hovered ? p.surfaceHover : p.softFill);
    final border = selected
        ? accentColors.border
        : (_hovered ? p.hoverBorder : p.hairline);
    final titleColor = selected ? accentColors.fg : p.textPrimary;
    final subColor = selected
        ? accentColors.fg.withValues(alpha: 0.85)
        : p.textSecondary;

    return MouseRegion(
      cursor: widget.onTap == null
          ? SystemMouseCursors.basic
          : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: KonataTheme.motionFast,
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: KonataTheme.borderRadiusControl,
            border: Border.all(color: border, width: 1),
          ),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.check_box_rounded
                    : Icons.check_box_outline_blank_rounded,
                size: 15,
                color: selected ? accentColors.fg : p.textMuted,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.category.displayLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: titleColor,
                        fontSize: KonataTheme.fontSizeCaption,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      '${PhotosCleanupScanner.formatBytes(widget.stat.bytes)} · ${widget.stat.files} 张',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: subColor,
                        fontSize: KonataTheme.fontSizeBadge,
                        fontFeatures: KonataPlaybackTokens.tabularNumbers,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _WorkPhotoCleanupRow extends StatefulWidget {
  const _WorkPhotoCleanupRow({
    required this.entry,
    required this.checked,
    required this.hitStat,
    required this.onToggle,
  });

  final WorkPhotoStorageEntry entry;
  final bool checked;
  final PhotoCategoryStat hitStat;
  final VoidCallback? onToggle;

  @override
  State<_WorkPhotoCleanupRow> createState() => _WorkPhotoCleanupRowState();
}

class _WorkPhotoCleanupRowState extends State<_WorkPhotoCleanupRow> {
  bool _hovered = false;

  Widget _buildPosterFallback(KonataPalette p, WorkPhotoStorageEntry entry) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.softFill,
        border: Border.all(color: p.hairline, width: 1),
      ),
      child: Icon(
        entry.isOrphan
            ? Icons.folder_delete_outlined
            : Icons.photo_library_outlined,
        size: 16,
        color: p.textMuted,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final entry = widget.entry;
    final checked = widget.checked;
    final poster = entry.posterFilePath?.trim() ?? '';

    final bg = checked
        ? KonataPlaybackTokens.softFill(p)
        : (_hovered ? KonataPlaybackTokens.hoverFill(p) : Colors.transparent);

    return MouseRegion(
      cursor: widget.onToggle == null
          ? SystemMouseCursors.basic
          : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onToggle,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: KonataTheme.borderRadiusControl,
            border: Border.all(
              color: checked ? p.hairline : Colors.transparent,
              width: 1,
            ),
          ),
          child: Row(
            children: [
              IgnorePointer(
                child: Checkbox(
                  value: checked,
                  onChanged: widget.onToggle == null
                      ? null
                      : (_) => widget.onToggle!(),
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                ),
              ),
              const SizedBox(width: 8),
              ClipRRect(
                borderRadius: KonataTheme.borderRadiusChip,
                child: SizedBox(
                  width: 34,
                  height: 51,
                  child: poster.isNotEmpty
                      ? Image.file(
                          File(poster),
                          fit: BoxFit.cover,
                          cacheWidth: 96,
                          errorBuilder: (_, _, _) =>
                              _buildPosterFallback(p, entry),
                        )
                      : _buildPosterFallback(p, entry),
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: EllipsisTextWithTooltip(
                            text: entry.displayTitle,
                            maxLines: 1,
                            style: TextStyle(
                              color: p.textPrimary,
                              fontSize: KonataTheme.fontSizeBody,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (entry.isOrphan) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: p.warningBadge.bg,
                              borderRadius: KonataTheme.borderRadiusPill,
                              border: Border.all(
                                color: p.warningBadge.border,
                                width: 1,
                              ),
                            ),
                            child: Text(
                              '残留目录',
                              style: TextStyle(
                                color: p.warningBadge.fg,
                                fontSize: KonataTheme.fontSizeBadge,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    EllipsisTextWithTooltip(
                      text: entry.workDirKey,
                      maxLines: 1,
                      style: TextStyle(
                        color: p.textMuted,
                        fontSize: KonataTheme.fontSizeCaptionSm,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    PhotosCleanupScanner.formatBytes(widget.hitStat.bytes),
                    style: TextStyle(
                      color: widget.hitStat.files > 0
                          ? p.textPrimary
                          : p.textMuted,
                      fontSize: KonataTheme.fontSizeBodyXs,
                      fontWeight: FontWeight.w600,
                      fontFeatures: KonataPlaybackTokens.tabularNumbers,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    '${widget.hitStat.files} 张',
                    style: TextStyle(
                      color: p.textSecondary,
                      fontSize: KonataTheme.fontSizeCaptionXs,
                      fontFeatures: KonataPlaybackTokens.tabularNumbers,
                    ),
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
