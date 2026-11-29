import 'dart:ui' show lerpDouble;

import 'package:material_ui/material_ui.dart';

import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import '../widgets/konata_glass_capsule.dart';
import 'capsule_navigation.dart';
import 'konata_navigation_glyph.dart';
import 'konata_navigation_target.dart';

/// 桌面主导航保留文字识别，使用与触屏相同的选中表面和图形语言。
class KonataDesktopNavigation extends StatefulWidget {
  const KonataDesktopNavigation({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelectedIndexChanged,
  });

  final List<KonataNavItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelectedIndexChanged;

  @override
  State<KonataDesktopNavigation> createState() =>
      _KonataDesktopNavigationState();
}

class _KonataDesktopNavigationState extends State<KonataDesktopNavigation> {
  static const _height = 36.0;
  static const _glassInset = 4.0;
  static const _gap = 4.0;
  static const _iconSize = KonataNavigationGlyph.desktopSize;
  static const _iconGap = 7.0;
  static const _horizontalPadding = 12.0;

  ({
    TextStyle style,
    TextScaler scaler,
    TextDirection direction,
    Locale? locale,
    List<String> labels,
  })?
  _measured;
  List<Rect> _bounds = const [];

  void _measure(BuildContext context, TextStyle reserveStyle) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);
    final labels = [for (final item in widget.items) item.label];
    final previous = _measured;
    if (previous != null &&
        previous.style == reserveStyle &&
        previous.scaler == scaler &&
        previous.direction == direction &&
        previous.locale == locale &&
        previous.labels.length == labels.length &&
        Iterable<int>.generate(
          labels.length,
        ).every((i) => previous.labels[i] == labels[i])) {
      return;
    }

    // 按最大字重预留宽度，只有标签或排版环境改变时重新测量。
    var left = 0.0;
    _bounds = [
      for (final label in labels)
        (() {
          final painter = TextPainter(
            text: TextSpan(text: label, style: reserveStyle),
            textScaler: scaler,
            textDirection: direction,
            locale: locale,
            maxLines: 1,
          )..layout();
          final width =
              (painter.width +
                      _horizontalPadding * 2 +
                      _iconSize +
                      _iconGap +
                      3)
                  .ceilToDouble();
          painter.dispose();
          final rect = Rect.fromLTWH(left, 0, width, _height);
          left += width + _gap;
          return rect;
        })(),
    ];
    _measured = (
      style: reserveStyle,
      scaler: scaler,
      direction: direction,
      locale: locale,
      labels: labels,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    final p = context.palette;
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final duration = reduced ? Duration.zero : KonataTheme.navSliderDuration;
    final baseStyle = DefaultTextStyle.of(context).style.merge(
      KonataTheme.textStyle(fontSize: KonataTheme.fontSizeBodyMd, weight: 700),
    );
    _measure(context, baseStyle);
    final selected = widget.selectedIndex.clamp(0, widget.items.length - 1);
    final indicator = IgnorePointer(
      child: DecoratedBox(
        key: const ValueKey('top_nav_fluid_indicator'),
        decoration: KonataNavigationVisuals.selection(p, _height),
      ),
    );
    // 顶栏位于独立工作区，原生材质及柔化环境光直接透过玻璃表面。
    return KonataGlassCapsule(
      key: const ValueKey('desktop_navigation_glass'),
      radius: (_height + _glassInset * 2) / 2,
      padding: const EdgeInsets.all(_glassInset),
      alreadySoftBackdrop: true,
      child: SizedBox(
        width: _bounds.last.right,
        height: _height,
        child: Stack(
          children: [
            if (reduced)
              Positioned.fromRect(rect: _bounds[selected], child: indicator)
            else
              TweenAnimationBuilder<Rect?>(
                duration: duration,
                curve: Curves.easeOutQuart,
                tween: RectTween(end: _bounds[selected]),
                child: indicator,
                builder: (context, rect, child) =>
                    Positioned.fromRect(rect: rect!, child: child!),
              ),
            for (var i = 0; i < widget.items.length; i++)
              Positioned.fromRect(
                key: ValueKey('desktop_nav_${widget.items[i].id}'),
                rect: _bounds[i],
                child: KonataNavigationTarget(
                  label: widget.items[i].label,
                  size: _bounds[i].size,
                  selected: selected == i,
                  onTap: () => widget.onSelectedIndexChanged(i),
                  child: TweenAnimationBuilder<double>(
                    key: ValueKey(reduced),
                    duration: duration,
                    curve: Curves.easeOutQuart,
                    tween: Tween(end: selected == i ? 1 : 0),
                    builder: (context, weight, _) {
                      final color = Color.lerp(
                        p.textSecondary,
                        p.textPrimary,
                        weight,
                      )!;
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: _horizontalPadding,
                        ),
                        child: Row(
                          children: [
                            Transform.scale(
                              scale: lerpDouble(.96, 1, weight)!,
                              child: KonataNavigationGlyph(
                                id: widget.items[i].id,
                                fallback: widget.items[i].icon,
                                selected: selected == i,
                                color: p.textPrimary.withValues(
                                  alpha: lerpDouble(.80, 1, weight)!,
                                ),
                                size: _iconSize,
                              ),
                            ),
                            const SizedBox(width: _iconGap),
                            Expanded(
                              child: Text(
                                widget.items[i].label,
                                style: KonataTheme.textStyle(
                                  color: color,
                                  fontSize: KonataTheme.fontSizeBodyMd,
                                  weight: lerpDouble(
                                    KonataTheme.weightRegularLabel,
                                    KonataTheme.weightActive,
                                    weight,
                                  )!,
                                ),
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
