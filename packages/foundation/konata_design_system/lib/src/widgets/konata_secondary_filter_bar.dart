import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_playback_tokens.dart';
import '../tokens/konata_theme.dart';
import 'ellipsis_text_with_tooltip.dart';
import 'konata_adaptive_blur.dart';

/// 横向二级筛选条，共享胶囊视觉、数量文案、触控热区和滚轮滚动行为。
class KonataSecondaryFilterBar<T> extends StatefulWidget {
  const KonataSecondaryFilterBar({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelected,
    this.onDarkBackdrop = false,
    this.compact = false,
  });

  final List<({T value, String label})> items;
  final T selected;
  final ValueChanged<T> onSelected;
  final bool onDarkBackdrop;
  final bool compact;

  /// 轨道及外层布局共同使用的实际筛选行高。
  static double heightFor(BuildContext context, {bool compact = false}) {
    if (KonataAdaptiveTokens.isAndroid) return KonataAdaptiveTokens.touchTarget;
    return compact ? 30 : 32;
  }

  @override
  State<KonataSecondaryFilterBar<T>> createState() =>
      _KonataSecondaryFilterBarState<T>();
}

class _KonataSecondaryFilterBarState<T>
    extends State<KonataSecondaryFilterBar<T>> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    final touch = KonataAdaptiveTokens.isAndroid;
    final compact =
        widget.compact ||
        (touch &&
            MediaQuery.sizeOf(context).shortestSide <
                KonataAdaptiveTokens.tabletBreakpoint);
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.15,
      child: SizedBox(
        height: KonataSecondaryFilterBar.heightFor(context, compact: compact),
        child: Listener(
          onPointerSignal: (event) {
            if (event is! PointerScrollEvent || !_scrollController.hasClients) {
              return;
            }
            final position = _scrollController.position;
            final delta = event.scrollDelta.dy != 0
                ? event.scrollDelta.dy
                : event.scrollDelta.dx;
            GestureBinding.instance.pointerSignalResolver.register(event, (_) {
              if (!_scrollController.hasClients) return;
              final target = (position.pixels + delta).clamp(
                position.minScrollExtent,
                position.maxScrollExtent,
              );
              _scrollController.jumpTo(target);
            });
          },
          child: SingleChildScrollView(
            controller: _scrollController,
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.items.length; i++) ...[
                  if (i > 0) SizedBox(width: compact ? 6 : 8),
                  KonataFilterPill(
                    label: widget.items[i].label,
                    selected: widget.selected == widget.items[i].value,
                    compact: compact,
                    onDarkBackdrop: widget.onDarkBackdrop,
                    sampleBackdrop: true,
                    onTap: () => widget.onSelected(widget.items[i].value),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 共用筛选胶囊，页面背景直接透光，原画浮层按需实时采样。
class KonataFilterPill extends StatefulWidget {
  const KonataFilterPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.compact = false,
    this.onDarkBackdrop = false,
    this.sampleBackdrop = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;
  final bool compact;
  final bool onDarkBackdrop;
  final bool sampleBackdrop;

  @override
  State<KonataFilterPill> createState() => _KonataFilterPillState();
}

class _KonataFilterPillState extends State<KonataFilterPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.onDarkBackdrop ? KonataPalette.dark : context.palette;
    final touch = KonataAdaptiveTokens.isAndroid;
    final foreground = KonataPlaybackTokens.secondaryFilterPillText(
      p,
      selected: widget.selected,
      hovered: _hovered,
    );
    final label = EllipsisTextWithTooltip(
      text: widget.label,
      maxLines: 1,
      centerVisualInBox: true,
      style: KonataTheme.detailTextStyle(
        palette: p,
        color: foreground,
        fontSize: widget.compact
            ? KonataTheme.fontSizeCaptionSm
            : KonataTheme.fontSizeCaption,
        fontWeight: widget.selected ? FontWeight.w600 : FontWeight.w500,
      ),
    );
    final surface = AnimatedContainer(
      duration: KonataTheme.motionDuration(context, KonataTheme.motionStandard),
      curve: KonataTheme.interactionCurve,
      constraints: BoxConstraints(
        minWidth: touch ? KonataAdaptiveTokens.touchTarget : 0,
        maxWidth: widget.compact ? 210 : 280,
      ),
      padding: EdgeInsets.symmetric(
        horizontal: widget.compact ? 11 : 13,
        vertical: widget.compact ? 5.5 : 6,
      ),
      decoration: BoxDecoration(
        gradient: KonataTheme.opticalSheenGradient(
          p,
          hovered: _hovered,
          baseColor: KonataPlaybackTokens.secondaryFilterPillBg(
            p,
            selected: widget.selected,
            hovered: _hovered,
          ),
        ),
        borderRadius: KonataTheme.borderRadiusPill,
        border: Border.all(
          color: KonataPlaybackTokens.secondaryFilterPillBorder(
            p,
            selected: widget.selected,
          ),
          width: KonataAdaptiveTokens.borderWidth,
        ),
      ),
      child: widget.icon == null
          ? label
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(widget.icon, size: 14, color: foreground),
                const SizedBox(width: 5),
                Flexible(child: label),
              ],
            ),
    );
    final pill = widget.sampleBackdrop
        ? ClipRRect(
            borderRadius: KonataTheme.borderRadiusPill,
            child: KonataAdaptiveBackdropBlur(
              filter: KonataTheme.blurFilterMedium,
              child: surface,
            ),
          )
        : surface;
    return Semantics(
      button: true,
      selected: widget.selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: touch
              ? ConstrainedBox(
                  constraints: const BoxConstraints(
                    minWidth: KonataAdaptiveTokens.touchTarget,
                    minHeight: KonataAdaptiveTokens.touchTarget,
                  ),
                  child: Center(widthFactor: 1, heightFactor: 1, child: pill),
                )
              : pill,
        ),
      ),
    );
  }
}
