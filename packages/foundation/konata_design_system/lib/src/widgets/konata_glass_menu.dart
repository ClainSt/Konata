import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../shell/konata_modal_layer_registry.dart';
import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_overlay_style.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import 'konata_glass_panel.dart';
import 'konata_popover_option_tile.dart';

/// 菜单测量与绘制共用几何参数。
abstract final class _GlassMenuGeometry {
  static const double outerPadding = 6;
  static const double rowPadding = 10;
  static const double rowVerticalPadding = 4;
  static const double iconSize = 18;
  static const double iconGap = 8;
  static const double screenMargin = 12;
  static const double anchorGap = 8;
  static const double desktopRowHeight = 36;
  static double widthFor(double labelWidth, bool hasIcon) =>
      labelWidth +
      2 * (outerPadding + rowPadding) +
      (hasIcon ? iconSize + iconGap : 0);
}

/// 全站统一毛玻璃弹出菜单项描述。
@immutable
class KonataGlassMenuItem<T> {
  /// 创建毛玻璃菜单项。
  const KonataGlassMenuItem({
    this.key,
    required this.value,
    required this.label,
    this.icon,
    this.isDanger = false,
  });

  /// 可选测试与组件定位键。
  final Key? key;

  /// 选中后返回的值。
  final T value;

  /// 菜单项简体中文文案。
  final String label;

  /// 可选前置图标。
  final IconData? icon;

  /// 是否以危险告警语义高亮显示。
  final bool isDanger;
}

/// 在指定锚点附近弹出全站唯一毛玻璃菜单（内置安全区防溢出定位与模态层级隔离，严禁使用实心原生 `showMenu`）。
Future<T?> showKonataGlassMenu<T>({
  required BuildContext anchorContext,
  required List<KonataGlassMenuItem<T>> items,
  double minWidth = 176.0,
}) async {
  if (items.isEmpty) return null;
  final renderBox = anchorContext.findRenderObject();
  final overlayBox = Overlay.maybeOf(
    anchorContext,
    rootOverlay: true,
  )?.context.findRenderObject();
  if (renderBox is! RenderBox ||
      !renderBox.hasSize ||
      overlayBox is! RenderBox ||
      !overlayBox.hasSize) {
    return null;
  }
  final topLeft = renderBox.localToGlobal(Offset.zero, ancestor: overlayBox);
  final anchorRect = topLeft & renderBox.size;

  return Navigator.of(anchorContext, rootNavigator: true).push<T>(
    RawDialogRoute<T>(
      barrierDismissible: true,
      barrierColor: Colors.transparent,
      transitionDuration: KonataOverlayStyle.reduced(anchorContext)
          ? Duration.zero
          : KonataOverlayStyle.enterDuration,
      pageBuilder: (routeCtx, _, _) => KonataModalRouteScope(
        child: _KonataGlassMenuOverlay<T>(
          anchorRect: anchorRect,
          items: items,
          minWidth: minWidth,
        ),
      ),
      transitionBuilder: (ctx, animation, _, child) {
        if (KonataOverlayStyle.reduced(ctx)) return child;
        return FadeTransition(
          opacity: animation.drive(
            CurveTween(curve: KonataOverlayStyle.enterCurve),
          ),
          child: child,
        );
      },
    ),
  );
}

class _KonataGlassMenuOverlay<T> extends StatefulWidget {
  const _KonataGlassMenuOverlay({
    required this.anchorRect,
    required this.items,
    required this.minWidth,
  });

  final Rect anchorRect;
  final List<KonataGlassMenuItem<T>> items;
  final double minWidth;

  @override
  State<_KonataGlassMenuOverlay<T>> createState() =>
      _KonataGlassMenuOverlayState<T>();
}

class _KonataGlassMenuOverlayState<T>
    extends State<_KonataGlassMenuOverlay<T>> {
  int? _hoveredIndex;
  ({
    TextStyle style,
    TextScaler scaler,
    TextDirection direction,
    Locale? locale,
    double maxWidth,
    double minRowHeight,
  })?
  _measured;
  double _menuWidth = 0;
  List<double> _rowHeights = const [];
  double _estimatedHeight = 0;

  void _measure(BuildContext context, double maxWidth, double minRowHeight) {
    final inputs = (
      style: KonataTheme.bodyLabelStyle(
        context.palette,
        fontSize: KonataTheme.fontSizeBodySm,
      ).copyWith(inherit: false),
      scaler: MediaQuery.textScalerOf(context),
      direction: Directionality.of(context),
      locale: Localizations.maybeLocaleOf(context),
      maxWidth: maxWidth,
      minRowHeight: minRowHeight,
    );
    if (_measured == inputs) return;
    _measured = inputs;

    // 先测自然文字宽度，再按实际可用净宽计算换行高度。
    final painters = [
      for (final item in widget.items)
        TextPainter(
          text: TextSpan(text: item.label, style: inputs.style),
          textDirection: inputs.direction,
          textScaler: inputs.scaler,
          locale: inputs.locale,
        )..layout(),
    ];
    var preferredWidth = math.max(widget.minWidth, widget.anchorRect.width);
    for (var i = 0; i < painters.length; i++) {
      preferredWidth = math.max(
        preferredWidth,
        _GlassMenuGeometry.widthFor(
          painters[i].width,
          widget.items[i].icon != null,
        ).ceilToDouble(),
      );
    }
    _menuWidth = math.min(preferredWidth, maxWidth);
    _rowHeights = [
      for (var i = 0; i < painters.length; i++)
        (() {
          final painter = painters[i];
          final hasIcon = widget.items[i].icon != null;
          final textWidth = math.max(
            0.0,
            _menuWidth - _GlassMenuGeometry.widthFor(0, hasIcon),
          );
          painter.layout(maxWidth: textWidth);
          final height = math.max(
            painter.height,
            hasIcon ? _GlassMenuGeometry.iconSize : 0.0,
          );
          painter.dispose();
          return math.max(
            minRowHeight,
            height.ceilToDouble() + 2 * _GlassMenuGeometry.rowVerticalPadding,
          );
        })(),
    ];
    _estimatedHeight = _rowHeights.fold(
      2 * _GlassMenuGeometry.outerPadding,
      (a, b) => a + b,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final media = MediaQuery.of(context);
    final viewport = media.size;
    // 键盘与系统安全区取并集；锚点可能在菜单打开后被遮挡。
    final safe = EdgeInsets.fromLTRB(
      math.max(media.viewPadding.left, media.viewInsets.left),
      math.max(media.viewPadding.top, media.viewInsets.top),
      math.max(media.viewPadding.right, media.viewInsets.right),
      math.max(media.viewPadding.bottom, media.viewInsets.bottom),
    );
    final itemHeight = KonataAdaptiveTokens.isAndroid
        ? KonataAdaptiveTokens.touchTarget
        : _GlassMenuGeometry.desktopRowHeight;
    final maxWidth = math.max(
      0.0,
      viewport.width - safe.horizontal - 2 * _GlassMenuGeometry.screenMargin,
    );
    _measure(context, maxWidth, itemHeight);
    final menuWidth = _menuWidth;
    final estimatedHeight = _estimatedHeight;
    final minLeft = safe.left + _GlassMenuGeometry.screenMargin;
    final maxLeft = math.max(
      minLeft,
      viewport.width - safe.right - menuWidth - _GlassMenuGeometry.screenMargin,
    );
    final preferredLeft = (widget.anchorRect.right - menuWidth).clamp(
      minLeft,
      maxLeft,
    );

    // 优先在锚点上下完整容纳菜单；空间不足时只缩短滚动视口。
    const gap = _GlassMenuGeometry.anchorGap;
    final minTop = math.min(
      viewport.height,
      safe.top + _GlassMenuGeometry.screenMargin,
    );
    final maxBottom = math.max(
      minTop,
      viewport.height - safe.bottom - _GlassMenuGeometry.screenMargin,
    );
    final aboveBottom = (widget.anchorRect.top - gap).clamp(minTop, maxBottom);
    final belowTop = (widget.anchorRect.bottom + gap).clamp(minTop, maxBottom);
    final spaceAbove = aboveBottom - minTop;
    final spaceBelow = maxBottom - belowTop;
    final openDown =
        spaceBelow >= estimatedHeight ||
        (spaceAbove < estimatedHeight && spaceBelow >= spaceAbove);
    final menuHeight = math.min(
      estimatedHeight,
      openDown ? spaceBelow : spaceAbove,
    );
    final top = openDown ? belowTop : aboveBottom - menuHeight;

    const radius = KonataOverlayStyle.menuCorners;

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => Navigator.of(context).pop(),
          ),
        ),
        Positioned(
          left: preferredLeft,
          top: top,
          width: menuWidth,
          height: menuHeight,
          child: KonataOverlayStyle.scalePanel(
            context,
            alignment: openDown ? Alignment.topRight : Alignment.bottomRight,
            child: Material(
              color: Colors.transparent,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  boxShadow: KonataOverlayStyle.shadows(p),
                ),
                child: KonataGlassPanel(
                  corners: radius,
                  insetContentForBorder: false,
                  backdropFilter: KonataTheme.blurFilterCapsule,
                  child: MouseRegion(
                    onExit: (_) {
                      if (_hoveredIndex != null) {
                        setState(() => _hoveredIndex = null);
                      }
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: _GlassMenuGeometry.outerPadding,
                        horizontal: _GlassMenuGeometry.outerPadding,
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var i = 0; i < widget.items.length; i++)
                              _KonataGlassMenuTile<T>(
                                item: widget.items[i],
                                height: _rowHeights[i],
                                hovered: _hoveredIndex == i,
                                onHoverEnter: () {
                                  if (_hoveredIndex != i) {
                                    setState(() => _hoveredIndex = i);
                                  }
                                },
                                onHoverExit: () {
                                  if (_hoveredIndex == i) {
                                    setState(() => _hoveredIndex = null);
                                  }
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _KonataGlassMenuTile<T> extends StatelessWidget {
  const _KonataGlassMenuTile({
    required this.item,
    required this.height,
    required this.hovered,
    required this.onHoverEnter,
    required this.onHoverExit,
  });

  final KonataGlassMenuItem<T> item;
  final double height;
  final bool hovered;
  final VoidCallback onHoverEnter;
  final VoidCallback onHoverExit;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final fg = item.isDanger ? p.danger : p.textPrimary;

    return KonataPopoverOptionTile(
      key: item.key,
      hovered: hovered,
      onHoverEnter: onHoverEnter,
      onHoverExit: onHoverExit,
      onTap: () => Navigator.of(context).pop(item.value),
      borderRadius: KonataTheme.borderRadiusControl,
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.symmetric(
        horizontal: _GlassMenuGeometry.rowPadding,
        vertical: _GlassMenuGeometry.rowVerticalPadding,
      ),
      minHeight: height,
      child: Row(
        children: [
          if (item.icon != null) ...[
            Icon(item.icon, size: _GlassMenuGeometry.iconSize, color: fg),
            const SizedBox(width: _GlassMenuGeometry.iconGap),
          ],
          Expanded(
            child: Text(
              item.label,
              softWrap: true,
              style: KonataTheme.bodyLabelStyle(
                p,
                fontSize: KonataTheme.fontSizeBodySm,
                color: fg,
              ).copyWith(inherit: false),
            ),
          ),
        ],
      ),
    );
  }
}
