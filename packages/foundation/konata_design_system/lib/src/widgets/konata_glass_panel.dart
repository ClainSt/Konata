import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import '../tokens/konata_overlay_style.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import 'konata_adaptive_blur.dart';

/// 浮层、抽屉与业务浮动控件共用的光学面板。
///
/// 仅负责裁剪、独立背景采样和材质，不拥有路由、输入状态或动画。
/// 保留内容几何及已有采样强度，避免为嵌套面板叠加额外模糊。
class KonataGlassPanel extends StatelessWidget {
  const KonataGlassPanel({
    super.key,
    required this.child,
    this.corners = KonataOverlayStyle.dialogCorners,
    this.backdropFilter,
    this.surfaceColor,
    this.borderColor,
    this.bottomSheet = false,
    this.insetContentForBorder = true,
    this.width,
    this.height,
    this.constraints,
    this.padding,
    this.navigationRefraction,
  });

  final Widget child;
  final BorderRadius corners;
  final ImageFilter? backdropFilter;
  final Color? surfaceColor;
  final Color? borderColor;
  final bool bottomSheet;

  /// 是否让描边参与内容内边距；已有菜单测量包含完整留白，不应重复计入描边。
  final bool insetContentForBorder;
  final double? width;
  final double? height;
  final BoxConstraints? constraints;
  final EdgeInsetsGeometry? padding;

  /// 是否启用受控液态玻璃边缘折射；为空时自动继承作用域开关。
  final bool? navigationRefraction;

  @override
  Widget build(BuildContext context) {
    final effectiveRefraction =
        navigationRefraction ?? KonataNavigationRefractionScope.isOptedIn(context);
    final decoration = KonataOverlayStyle.panel(
      context.palette,
      corners: corners,
      surfaceColor: surfaceColor,
      borderColor: borderColor,
      bottomSheet: bottomSheet,
    );
    final contentPadding = (padding ?? EdgeInsets.zero).add(
      insetContentForBorder ? decoration.padding : EdgeInsets.zero,
    );
    return ClipRRect(
      borderRadius: corners,
      child: KonataAdaptiveBackdropBlur(
        grouped: false,
        filter: backdropFilter ?? KonataTheme.blurFilterOverlay,
        navigationRefraction: effectiveRefraction,
        navigationFallbackBlur: true,
        cornerRadius: corners.topLeft.x,
        child: Container(
          width: width,
          height: height,
          constraints: constraints,
          child: DecoratedBox(
            decoration: decoration,
            child: Padding(padding: contentPadding, child: child),
          ),
        ),
      ),
    );
  }
}
