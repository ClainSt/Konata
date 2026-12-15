import 'dart:math' as math;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart'
    show EpisodeTitleFormatter;
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_edit_models.dart';

class _SlotOption {
  const _SlotOption({
    required this.category,
    required this.seasonNumber,
    required this.episodeNumber,
    this.extraType,
    this.episodeId,
    this.end,
    required this.isTmdbSpecial,
    required this.groupHeader,
    required this.label,
  });

  final EpisodeCategory category;
  final int seasonNumber;
  final int episodeNumber;
  final ExtraKind? extraType;
  final String? episodeId;
  final int? end;
  final bool isTmdbSpecial;
  final String groupHeader;
  final String label;

  bool matches(EditableFileMappingRow row) {
    if (category != row.category ||
        seasonNumber != row.seasonNumber ||
        episodeNumber != row.episodeNumber ||
        end != row.episodeNumberEnd ||
        isTmdbSpecial != row.isTmdbSpecial) {
      return false;
    }
    final id =
        row.targetEpisodeId ?? (row.isModified ? null : row.variant.episodeId);
    if (id != null && episodeId != id) return false;
    return category != EpisodeCategory.extra || extraType == row.extraType;
  }
}

String _mainLabel(int season, int start, int? end) {
  final label = EpisodeTitleFormatter.formatEpisodeNumberLabel(start, end);
  if (season == 1) return '正片 · 第 $label 集';
  final s = season.toString().padLeft(2, '0');
  return '正片 · S${s}E$label';
}

_SlotOption _mainOption(int season, int number, [Episode? ep]) {
  final title = ep?.title?.trim() ?? '';
  final suffix = title.isEmpty ? '' : ' · $title';
  return _SlotOption(
    category: EpisodeCategory.main,
    seasonNumber: season,
    episodeNumber: number,
    episodeId: ep?.id,
    end: ep?.episodeNumberEnd,
    isTmdbSpecial: false,
    groupHeader: 'TMDB 正片分集',
    label: '${_mainLabel(season, number, ep?.episodeNumberEnd)}$suffix',
  );
}

/// 单行文件映射槽位选择器按钮（一键选定正片分集、保持原识别特典或 `TMDB Season 0` 特别篇）。
class EpisodeSlotPickerButton extends StatefulWidget {
  /// 创建文件映射槽位选择器按钮。
  const EpisodeSlotPickerButton({
    super.key,
    required this.row,
    required this.referenceEpisodes,
    required this.defaultMainSeason,
    required this.enabled,
    this.rows = const [],
    this.onPicked,
    this.onMappingPicked,
  }) : assert((onPicked == null) != (onMappingPicked == null));

  /// 当前文件映射行状态。
  final EditableFileMappingRow row;

  /// 参考正片与特别篇剧集目录。
  final List<Episode> referenceEpisodes;

  /// 默认正片季号。
  final int defaultMainSeason;

  /// 是否允许修改。
  final bool enabled;

  /// 其他正在编辑的行，分配新特典时需要保留它们的编号。
  final List<EditableFileMappingRow> rows;

  /// 返回精确的目标身份和区间，保存时再次核对。
  final void Function(EpisodeFileMappingEdit edit, bool special)?
  onMappingPicked;

  /// 用户点选槽位后的回调。
  final void Function(
    EpisodeCategory category,
    int seasonNumber,
    int episodeNumber,
    ExtraKind? extraType,
    bool isTmdbSpecial,
  )?
  onPicked;

  @override
  State<EpisodeSlotPickerButton> createState() =>
      _EpisodeSlotPickerButtonState();
}

class _EpisodeSlotPickerButtonState extends State<EpisodeSlotPickerButton> {
  final LayerLink _link = LayerLink();
  final OverlayPortalController _overlayController = OverlayPortalController();
  late ({
    bool openUpward,
    double width,
    double maxHeight,
    double horizontalShift,
  })
  _geometry;

  void _dismiss() {
    if (_overlayController.isShowing) _overlayController.hide();
  }

  List<_SlotOption> _buildOptions() {
    final row = widget.row;
    final season = widget.defaultMainSeason < 0 ? 1 : widget.defaultMainSeason;
    final mains = <Episode>[];
    final reserved = <int>{};
    final specials = <Episode>[];
    final seen = <String>{};
    for (final ep in widget.referenceEpisodes) {
      final num = ep.episodeNumber;
      if (ep.workId != row.variant.workId ||
          num == null ||
          num < 1 ||
          !seen.add(ep.id)) {
        continue;
      }
      if (ep.category == EpisodeCategory.main) {
        mains.add(ep);
        if (ep.seasonNumber == season && !ep.isEpisodeRange) reserved.add(num);
      } else if (ep.category == EpisodeCategory.extra &&
          ep.seasonNumber == 0 &&
          (ep.extraType == null || ep.extraType == ExtraKind.sp)) {
        specials.add(ep);
      }
    }
    final keep =
        row.initialCategory == EpisodeCategory.extra &&
        row.initialEpisodeNumber > 0;
    final number = keep
        ? row.initialEpisodeNumber
        : row.category == EpisodeCategory.extra &&
              !row.isTmdbSpecial &&
              row.episodeNumber > 0
        ? row.episodeNumber
        : EditableFileMappingRow.nextSpecialNumber(
            widget.referenceEpisodes,
            widget.rows,
          );
    final kind = keep ? row.initialExtraType : ExtraKind.sp;
    final recognized = row.recognizedExtraLabel.trim();
    final label = keep && recognized.isNotEmpty
        ? recognized
        : '${kind.name.toUpperCase()}${number.toString().padLeft(2, '0')}';
    final options = <_SlotOption>[
      _SlotOption(
        category: EpisodeCategory.extra,
        seasonNumber: 0,
        episodeNumber: number,
        episodeId: keep ? row.variant.episodeId : null,
        extraType: kind,
        isTmdbSpecial: keep && row.initialIsTmdbSpecial,
        groupHeader: keep ? '特典（按原识别保留）' : '普通特典',
        label: '特典 · $label',
      ),
    ];
    // 只为常用集号补齐空位，稀疏的高集号始终保留，并允许搜索指定任意空位。
    final mainLimit = reserved.fold<int>(12, math.max).clamp(12, 256);
    final mainOptions =
        [
          for (final ep in mains)
            _mainOption(ep.seasonNumber, ep.episodeNumber!, ep),
          for (var i = 1; i <= mainLimit; i++)
            if (!reserved.contains(i)) _mainOption(season, i),
          if (row.category == EpisodeCategory.main &&
              row.episodeNumber > mainLimit &&
              row.seasonNumber == season &&
              !reserved.contains(row.episodeNumber) &&
              row.episodeNumberEnd == null)
            _mainOption(season, row.episodeNumber),
        ]..sort((a, b) {
          final cmp = a.seasonNumber.compareTo(b.seasonNumber);
          if (cmp != 0) return cmp;
          final start = a.episodeNumber.compareTo(b.episodeNumber);
          if (start != 0) return start;
          final end = (a.end ?? 0).compareTo(b.end ?? 0);
          if (end != 0) return end;
          return (a.episodeId ?? '').compareTo(b.episodeId ?? '');
        });
    options.addAll(mainOptions);
    specials.sort((a, b) => a.episodeNumber!.compareTo(b.episodeNumber!));
    for (var i = 0; i < (specials.isEmpty ? 4 : specials.length); i++) {
      final sp = specials.isEmpty ? null : specials[i];
      final num = sp?.episodeNumber ?? i + 1;
      final eStr = num.toString().padLeft(2, '0');
      final title = sp?.title?.trim() ?? '';
      final suffix = title.isEmpty ? '' : ' · $title';
      options.add(
        _SlotOption(
          category: EpisodeCategory.extra,
          seasonNumber: 0,
          episodeNumber: num,
          episodeId: sp?.id,
          extraType: ExtraKind.sp,
          isTmdbSpecial: true,
          groupHeader: 'TMDB 特别篇 (Season 0)',
          label: '特别篇 · 第 $eStr 集$suffix',
        ),
      );
    }
    return options;
  }

  String _formatClosedLabel(EditableFileMappingRow r) {
    if (r.category == EpisodeCategory.main) {
      if (r.episodeNumber < 1) return '正片 · 未编号';
      return _mainLabel(r.seasonNumber, r.episodeNumber, r.episodeNumberEnd);
    }
    if (r.isTmdbSpecial && r.episodeNumber > 0) {
      final eStr = r.episodeNumber.toString().padLeft(2, '0');
      return '特别篇 · 第 $eStr 集';
    }
    return r.displayRecognizedExtra;
  }

  void _toggle() {
    if (!widget.enabled) return;
    if (_overlayController.isShowing) {
      _dismiss();
      return;
    }

    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final pos = box.localToGlobal(Offset.zero);
    final screen = MediaQuery.sizeOf(context);
    final width = math.min(300.0, screen.width - 24);
    final above = math.max(0.0, pos.dy - 16);
    final below = math.max(0.0, screen.height - pos.dy - box.size.height - 16);
    final openUpward = below < 320 && above > below;
    final maxHeight = math.min(320.0, openUpward ? above : below);
    final shift =
        pos.dx.clamp(12.0, math.max(12.0, screen.width - 12 - width)) - pos.dx;
    _geometry = (
      openUpward: openUpward,
      width: width,
      maxHeight: maxHeight,
      horizontalShift: shift,
    );
    _overlayController.show();
  }

  // 浮层仍在根覆盖层绘制，但由触发控件持有，继承弹窗文字、主题与输入上下文。
  // 触发控件卸载时由浮层门户同步回收，避免残留搜索焦点或孤立浮层。
  Widget _buildPopover(BuildContext context) => _SlotPopoverOverlay(
    link: _link,
    openUpward: _geometry.openUpward,
    width: _geometry.width,
    maxHeight: _geometry.maxHeight,
    horizontalShift: _geometry.horizontalShift,
    options: _buildOptions(),
    season: widget.defaultMainSeason < 0 ? 1 : widget.defaultMainSeason,
    currentRow: widget.row,
    onDismiss: _dismiss,
    onPick: (opt) {
      _dismiss();
      if (!widget.enabled) return;
      widget.onMappingPicked?.call(
        EpisodeFileMappingEdit(
          variantId: widget.row.variant.id,
          category: opt.category,
          seasonNumber: opt.seasonNumber,
          episodeNumber: opt.episodeNumber,
          extraType: opt.extraType,
          target: (id: opt.episodeId, end: opt.end),
        ),
        opt.isTmdbSpecial,
      );
      widget.onPicked?.call(
        opt.category,
        opt.seasonNumber,
        opt.episodeNumber,
        opt.extraType,
        opt.isTmdbSpecial,
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final label = _formatClosedLabel(widget.row);
    final isMain = widget.row.category == EpisodeCategory.main;

    final trigger = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.enabled ? _toggle : null,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: p.softFill,
          borderRadius: KonataTheme.borderRadiusSm,
          border: Border.all(
            color: widget.row.isModified ? p.accent : p.hairline,
            width: 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: isMain ? p.accent : p.warning,
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: p.textPrimary,
                  fontSize: KonataTheme.fontSizeCaption,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 16,
              color: p.textSecondary,
            ),
          ],
        ),
      ),
    );
    return CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _overlayController,
        overlayLocation: OverlayChildLocation.rootOverlay,
        overlayChildBuilder: _buildPopover,
        child: trigger,
      ),
    );
  }
}

class _SlotPopoverOverlay extends StatefulWidget {
  const _SlotPopoverOverlay({
    required this.link,
    required this.openUpward,
    required this.width,
    required this.maxHeight,
    required this.horizontalShift,
    required this.options,
    required this.season,
    required this.currentRow,
    required this.onDismiss,
    required this.onPick,
  });

  final LayerLink link;
  final bool openUpward;
  final double width, maxHeight, horizontalShift;
  final List<_SlotOption> options;
  final int season;
  final EditableFileMappingRow currentRow;
  final VoidCallback onDismiss;
  final ValueChanged<_SlotOption> onPick;

  @override
  State<_SlotPopoverOverlay> createState() => _SlotPopoverOverlayState();
}

class _SlotPopoverOverlayState extends State<_SlotPopoverOverlay> {
  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  int? _hoveredIndex;
  List<_SlotOption>? _filtered;

  List<_SlotOption> _filter() {
    final query = _searchCtrl.text.trim().toLowerCase();
    if (query.isEmpty) return widget.options;
    final matches = widget.options
        .where(
          (o) =>
              o.label.toLowerCase().contains(query) ||
              o.groupHeader.toLowerCase().contains(query),
        )
        .toList();
    final number = int.tryParse(query, radix: 10);
    if (number != null &&
        number > 0 &&
        !widget.options.any(
          (o) =>
              o.category == EpisodeCategory.main &&
              o.seasonNumber == widget.season &&
              o.episodeNumber == number &&
              o.end == null,
        )) {
      matches.insert(0, _mainOption(widget.season, number));
    }
    return matches;
  }

  @override
  void didUpdateWidget(_SlotPopoverOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.options != widget.options ||
        oldWidget.season != widget.season) {
      _filtered = null;
    }
  }

  void _search(String value) {
    if (_scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
    setState(() {
      _hoveredIndex = null;
      _filtered = null;
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final filtered = _filtered ??= _filter();

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: widget.onDismiss,
          ),
        ),
        CompositedTransformFollower(
          link: widget.link,
          showWhenUnlinked: false,
          targetAnchor: widget.openUpward
              ? Alignment.topLeft
              : Alignment.bottomLeft,
          followerAnchor: widget.openUpward
              ? Alignment.bottomLeft
              : Alignment.topLeft,
          offset: Offset(widget.horizontalShift, widget.openUpward ? -4 : 4),
          child: KonataGlassPanel(
            corners: KonataTheme.borderRadiusCard,
            backdropFilter: KonataTheme.blurFilterOverlay,
            width: widget.width,
            constraints: BoxConstraints(maxHeight: widget.maxHeight),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
                  child: KonataSoftTextField(
                    controller: _searchCtrl,
                    dense: true,
                    prefixIcon: Icons.search_rounded,
                    hintText: '搜索集数、标题或特典...',
                    onChanged: _search,
                  ),
                ),
                Flexible(
                  child: KonataDraggableScrollbar(
                    controller: _scrollCtrl,
                    builder: (_, ctrl) => ListView.builder(
                      controller: ctrl,
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
                      itemCount: filtered.length,
                      itemBuilder: (_, index) {
                        final opt = filtered[index];
                        final selected = opt.matches(widget.currentRow);
                        final showHeader =
                            index == 0 ||
                            filtered[index - 1].groupHeader != opt.groupHeader;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (showHeader)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
                                child: Text(
                                  opt.groupHeader,
                                  style: TextStyle(
                                    color: p.textMuted,
                                    fontSize: KonataTheme.fontSizeCaptionXs,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            KonataPopoverOptionTile(
                              hovered: _hoveredIndex == index,
                              selected: selected,
                              onHoverEnter: () =>
                                  setState(() => _hoveredIndex = index),
                              onHoverExit: () {
                                if (_hoveredIndex == index) {
                                  setState(() => _hoveredIndex = null);
                                }
                              },
                              onTap: () => widget.onPick(opt),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      opt.label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: selected
                                            ? p.accent
                                            : p.textPrimary,
                                        fontSize: KonataTheme.fontSizeCaption,
                                        fontWeight: selected
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                                  if (selected)
                                    Icon(
                                      Icons.check_rounded,
                                      size: 14,
                                      color: p.accent,
                                    ),
                                ],
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
