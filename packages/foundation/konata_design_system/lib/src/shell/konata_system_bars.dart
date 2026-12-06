import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../tokens/konata_adaptive_tokens.dart';

/// 状态栏底色由页面的实际背景决定，而非系统主题。
enum KonataStatusBarTreatment {
  /// 安全区需要独立纯色底面。
  solid,

  /// 页面已绘制连续且具有可靠对比度的背景。
  continuous,

  /// 不确定亮度的原画上保留渐隐的前景保护层。
  artworkScrim,
}

/// 底部系统手势区的背景由系统栏容器或其宿主绘制。
enum KonataNavigationBarTreatment {
  /// 独立路由保证手势标记始终盖在已知实色上。
  solid,

  /// 宿主已将自己的底色连续延伸过手势区，避免覆盖为另一条色带。
  continuous,
}

/// Android 系统栏前景跟随页面实际安全区底色，不依赖系统主题或播放器全屏状态。
class KonataSystemBars extends StatelessWidget {
  const KonataSystemBars({
    super.key,
    required this.statusSurface,
    required this.navigationSurface,
    required this.child,
    this.paintSafeArea = true,
    this.statusTreatment = KonataStatusBarTreatment.solid,
    this.navigationTreatment = KonataNavigationBarTreatment.solid,
  });

  /// 状态栏下方的实色对比基准。
  final Color statusSurface;

  /// 导航栏下方的实色对比基准。
  final Color navigationSurface;

  /// 全屏页面绘制安全区底色；宿主兜底标注不覆盖路由自己的画面。
  final bool paintSafeArea;

  /// 顶部背景处理；不改变内容安全区及底部导航栏。
  final KonataStatusBarTreatment statusTreatment;

  /// 底部背景处理；两种方式均使用 [navigationSurface] 决定手势前景。
  final KonataNavigationBarTreatment navigationTreatment;

  final Widget child;

  /// 黑白前景选择以更高的相对亮度对比度为准。
  static Brightness foregroundFor(Color surface) =>
      surface.computeLuminance() >= 0.179 ? Brightness.dark : Brightness.light;

  @override
  Widget build(BuildContext context) {
    if (!KonataAdaptiveTokens.isAndroid) return child;
    final status = foregroundFor(statusSurface);
    final navigation = foregroundFor(navigationSurface);
    final padding = MediaQuery.paddingOf(context);
    final content = paintSafeArea
        ? Stack(
            fit: StackFit.passthrough,
            children: [
              child,
              if (padding.top > 0 &&
                  statusTreatment == KonataStatusBarTreatment.solid)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: padding.top,
                  child: IgnorePointer(
                    child: ColoredBox(
                      key: const ValueKey('konata_status_bar_surface'),
                      color: statusSurface,
                    ),
                  ),
                ),
              if (padding.top > 0 &&
                  statusTreatment == KonataStatusBarTreatment.artworkScrim)
                _ArtworkStatusScrim(inset: padding.top, foreground: status),
              if (padding.bottom > 0 &&
                  navigationTreatment == KonataNavigationBarTreatment.solid)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: padding.bottom,
                  child: IgnorePointer(
                    child: ColoredBox(
                      key: const ValueKey('konata_navigation_bar_surface'),
                      color: navigationSurface,
                    ),
                  ),
                ),
            ],
          )
        : child;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: const Color(0x00000000),
        statusBarIconBrightness: status,
        statusBarBrightness: status == Brightness.light
            ? Brightness.dark
            : Brightness.light,
        systemNavigationBarColor: const Color(0x00000000),
        systemNavigationBarDividerColor: const Color(0x00000000),
        systemNavigationBarIconBrightness: navigation,
        systemStatusBarContrastEnforced: paintSafeArea ? false : null,
        systemNavigationBarContrastEnforced: paintSafeArea ? false : null,
      ),
      child: content,
    );
  }
}

/// 安全区内维持最坏背景的前景对比度，边缘渐隐以保留原画连续性。
class _ArtworkStatusScrim extends StatelessWidget {
  const _ArtworkStatusScrim({required this.inset, required this.foreground});

  final double inset;
  final Brightness foreground;

  @override
  Widget build(BuildContext context) {
    final color = foreground == Brightness.light
        ? const Color(0xFF000000).withValues(alpha: 0.62)
        : const Color(0xFFFFFFFF).withValues(alpha: 0.52);
    final height = inset + inset.clamp(0.0, 24.0);
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      height: height,
      child: IgnorePointer(
        child: DecoratedBox(
          key: const ValueKey('konata_status_bar_scrim'),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [color, color, color.withValues(alpha: 0)],
              stops: [0, inset / height, 1],
            ),
          ),
        ),
      ),
    );
  }
}
