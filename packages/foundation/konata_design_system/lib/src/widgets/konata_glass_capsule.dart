import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_playback_tokens.dart';
import '../tokens/konata_theme.dart';
import 'konata_adaptive_blur.dart';

/// 跨端共用的圆角毛玻璃表面，保持桌面播控的材质与描边。
class KonataGlassCapsule extends StatelessWidget {
  /// 创建圆角毛玻璃胶囊表面。
  const KonataGlassCapsule({
    super.key,
    required this.child,
    this.radius,
    this.padding,
    this.enableBackdropBlur = true,
    this.alreadySoftBackdrop = false,
    this.solidBackdropColor,
    this.showShadow = false,
    this.showBorder = true,
    this.backdropFilter,
    this.groupBackdrop = true,
    this.navigationRefraction = false,
  });

  /// 子内容。
  final Widget child;

  /// 可选圆角半径覆写（默认使用 `KonataAdaptiveTokens.capsuleRadius`）。
  final double? radius;

  /// 可选内部边距。
  final EdgeInsetsGeometry? padding;

  /// 是否启用底层高斯模糊采样（在硬件视频层前景或纯色底画布避让区可关闭以省去离屏全幅拷贝）。
  final bool enableBackdropBlur;

  /// 底层已是连续低频光场时直接透出原有背景，保持玻璃填充、反光和描边一致。
  final bool alreadySoftBackdrop;

  /// 当底层为纯单色画布且关闭 `BackdropFilter` 时，以 `Color.alphaBlend` 预混出像素级等价毛玻璃底色。
  final Color? solidBackdropColor;

  /// 是否附加柔和光学环境阴影（供独立悬浮导航与播控胶囊使用）。
  final bool showShadow;

  /// 是否由胶囊容器自身绘制静态外描边（当子级需自绘与边框浑然一体的进度轮廓时可关闭避免双层白边）。
  final bool showBorder;

  /// 可选择已有滤镜令牌，在统一表面材质时保持原采样强度。
  final ImageFilter? backdropFilter;

  /// 与其他采样区域重叠的浮层应独立采样。
  final bool groupBackdrop;

  /// 主导航受控渲染域的实验折射；普通胶囊继续使用原滤镜。
  final bool navigationRefraction;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final effectiveRefraction =
        navigationRefraction || KonataNavigationRefractionScope.isOptedIn(context);
    final effectiveRadius = radius ?? KonataAdaptiveTokens.capsuleRadius;
    final cornerRadiusPx = effectiveRadius >= 900 ? 0.0 : effectiveRadius;
    final borderRadius = BorderRadius.circular(effectiveRadius);
    final body = padding != null
        ? Padding(padding: padding!, child: child)
        : child;
    final surfaceColor = enableBackdropBlur || alreadySoftBackdrop
        ? KonataPlaybackTokens.glassSurface(p)
        : (solidBackdropColor != null
              ? Color.alphaBlend(
                  KonataPlaybackTokens.glassSurface(p),
                  solidBackdropColor!,
                )
              : KonataTheme.capsuleDarkSurface(p));
    final decorated = DecoratedBox(
      decoration: BoxDecoration(
        gradient: KonataTheme.opticalSheenGradient(p, baseColor: surfaceColor),
        borderRadius: borderRadius,
        border: showBorder
            ? Border.all(
                color: KonataPlaybackTokens.glassBorder(p),
                width: KonataAdaptiveTokens.borderWidth,
              )
            : null,
      ),
      child: body,
    );
    Widget capsule =
        enableBackdropBlur && (!alreadySoftBackdrop || effectiveRefraction)
        ? ClipRRect(
            borderRadius: borderRadius,
            child: KonataAdaptiveBackdropBlur(
              filter: backdropFilter ?? KonataTheme.blurFilterCapsule,
              grouped: groupBackdrop,
              navigationRefraction: effectiveRefraction,
              navigationFallbackBlur: !alreadySoftBackdrop,
              cornerRadius: cornerRadiusPx,
              child: decorated,
            ),
          )
        : ClipRRect(borderRadius: borderRadius, child: decorated);
    if (showShadow) {
      capsule = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          boxShadow: [
            BoxShadow(
              color: KonataPlaybackTokens.shadowColor(p),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: capsule,
      );
    }
    return capsule;
  }
}
