import 'dart:ui' show lerpDouble;

import 'package:material_ui/material_ui.dart';

import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import '../widgets/konata_glass_capsule.dart';
import 'konata_navigation_glyph.dart';
import 'konata_navigation_target.dart';

/// 主导航项轻量描述符（桌面顶栏与移动胶囊共用，支持由扩展点动态映射）。
@immutable
class KonataNavItem {
  /// 创建主导航项描述符。
  const KonataNavItem({
    required this.id,
    required this.label,
    required this.icon,
  });

  /// 稳定导航分区标识（如 `library`、`sources`、`history`、`settings`）。
  final String id;

  /// 中文导航展示名称。
  final String label;

  /// 移动端悬浮胶囊显示的图标。
  final IconData icon;

  /// 默认四主页标准导航集合。
  static const List<KonataNavItem> defaults = <KonataNavItem>[
    KonataNavItem(
      id: 'library',
      label: '媒体库',
      icon: Icons.video_library_outlined,
    ),
    KonataNavItem(id: 'sources', label: '媒体源', icon: Icons.folder_open_rounded),
    KonataNavItem(id: 'history', label: '播放记录', icon: Icons.history_rounded),
    KonataNavItem(id: 'settings', label: '设置', icon: Icons.settings_outlined),
  ];
}

/// 移动端紧凑悬浮胶囊导航（平板左竖排 / 手机底横排共用同一组触控入口，热区 `>= 48dp`）。
class CapsuleNavigation extends StatefulWidget {
  /// 创建悬浮胶囊导航。
  const CapsuleNavigation({
    super.key,
    required this.vertical,
    required this.selectedIndex,
    required this.onSelected,
    this.items = KonataNavItem.defaults,
    this.alreadySoftBackdrop = false,
    this.navigationRefraction = false,
  });

  /// 是否纵向排布（平板左侧悬浮胶囊为 `true`，手机底部悬浮胶囊为 `false`）。
  final bool vertical;

  /// 当前激活项下标。
  final int selectedIndex;

  /// 点击切换回调。
  final ValueChanged<int> onSelected;

  /// 导航条目集合（缺省为标准四主页）。
  final List<KonataNavItem> items;

  /// 由宿主保证导航仅覆盖连续低频光场时开启，独立使用时默认实时采样。
  final bool alreadySoftBackdrop;

  /// 宿主提供受控渲染域时才可申请折射。
  final bool navigationRefraction;

  @override
  State<CapsuleNavigation> createState() => _CapsuleNavigationState();
}

class _CapsuleNavigationState extends State<CapsuleNavigation>
    with SingleTickerProviderStateMixin {
  late final AnimationController _motion;
  late double _from;
  late double _target;
  late List<double> _fromWeights;

  double get _t => Curves.easeOutQuart.transform(_motion.value);
  double get _position => lerpDouble(_from, _target, _t)!;
  int get _selected => widget.items.isEmpty
      ? 0
      : widget.selectedIndex.clamp(0, widget.items.length - 1);
  double _weight(int i) =>
      lerpDouble(_fromWeights[i], i == _target ? 1 : 0, _t)!;
  bool get _reduced => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  @override
  void initState() {
    super.initState();
    _motion = AnimationController(
      vsync: this,
      duration: KonataTheme.navSliderDuration,
      value: 1,
    );
    _reset();
  }

  void _reset() {
    _from = _target = _selected.toDouble();
    _fromWeights = List.generate(
      widget.items.length,
      (i) => i == _selected ? 1 : 0,
    );
    _motion.value = 1;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced && _motion.isAnimating) _motion.value = 1;
  }

  @override
  void didUpdateWidget(covariant CapsuleNavigation oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sameItems =
        oldWidget.items.length == widget.items.length &&
        Iterable<int>.generate(
          widget.items.length,
        ).every((i) => oldWidget.items[i].id == widget.items[i].id);
    if (!sameItems || _reduced) {
      _reset();
      return;
    }
    if (_selected != _target) {
      // 快速反向或连续点击从当前显示位置和图标权重续接。
      _from = _position;
      _fromWeights = List.generate(widget.items.length, _weight);
      _target = _selected.toDouble();
      _motion.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    final p = context.palette;
    final vertical = widget.vertical;
    final size = vertical
        ? KonataAdaptiveTokens.tabletNavItemSize
        : KonataAdaptiveTokens.touchTarget;
    final gap = vertical ? KonataAdaptiveTokens.tabletNavItemGap : 0.0;
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.15,
      child: KonataGlassCapsule(
        alreadySoftBackdrop: widget.alreadySoftBackdrop,
        navigationRefraction: widget.navigationRefraction,
        showShadow: true,
        child: Padding(
          padding: EdgeInsets.all(
            vertical
                ? KonataAdaptiveTokens.tabletNavPadding
                : KonataAdaptiveTokens.navigationPadding,
          ),
          child: Stack(
            children: [
              Positioned(
                left: 0,
                top: 0,
                width: size,
                height: size,
                child: AnimatedBuilder(
                  animation: _motion,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      key: const ValueKey('capsule_nav_selection'),
                      decoration: KonataNavigationVisuals.selection(p, size),
                    ),
                  ),
                  builder: (context, child) {
                    final offset = _position * (size + gap);
                    // 固定布局槽，逐帧只改变绘制位置。
                    return Transform.translate(
                      offset: vertical ? Offset(0, offset) : Offset(offset, 0),
                      child: child,
                    );
                  },
                ),
              ),
              Flex(
                direction: vertical ? Axis.vertical : Axis.horizontal,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < widget.items.length; i++) ...[
                    if (i > 0 && gap > 0) SizedBox(height: gap),
                    KonataNavigationTarget(
                      key: ValueKey('capsule_nav_${widget.items[i].id}'),
                      label: widget.items[i].label,
                      size: Size.square(size),
                      selected: _selected == i,
                      onTap: () => widget.onSelected(i),
                      child: AnimatedBuilder(
                        animation: _motion,
                        builder: (context, _) {
                          final weight = _weight(i);
                          return Transform.scale(
                            scale: lerpDouble(.96, 1, weight)!,
                            child: KonataNavigationGlyph(
                              id: widget.items[i].id,
                              fallback: widget.items[i].icon,
                              selected: _selected == i,
                              color: p.textPrimary.withValues(
                                alpha: lerpDouble(.80, 1, weight)!,
                              ),
                              size: vertical
                                  ? KonataNavigationGlyph.tabletSize
                                  : KonataNavigationGlyph.phoneSize,
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
