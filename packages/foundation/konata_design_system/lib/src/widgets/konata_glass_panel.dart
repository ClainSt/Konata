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
    this.width,
    this.height,
    this.constraints,
    this.padding,
  });

  final Widget child;
  final BorderRadius corners;
  final ImageFilter? backdropFilter;
  final Color? surfaceColor;
  final Color? borderColor;
  final bool bottomSheet;
  final double? width;
  final double? height;
  final BoxConstraints? constraints;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: corners,
      child: KonataAdaptiveBackdropBlur(
        grouped: false,
        filter: backdropFilter ?? KonataTheme.blurFilterOverlay,
        child: Container(
          width: width,
          height: height,
          constraints: constraints,
          padding: padding,
          decoration: KonataOverlayStyle.panel(
            context.palette,
            corners: corners,
            surfaceColor: surfaceColor,
            borderColor: borderColor,
            bottomSheet: bottomSheet,
          ),
          child: child,
        ),
      ),
    );
  }
}
