import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../tokens/konata_adaptive_tokens.dart';

/// Android 系统栏前景跟随页面实际安全区底色，不依赖系统主题或播放器全屏状态。
class KonataSystemBars extends StatelessWidget {
  const KonataSystemBars({
    super.key,
    required this.statusSurface,
    required this.navigationSurface,
    required this.child,
    this.paintSafeArea = true,
  });

  /// 状态栏下方的实色对比基准。
  final Color statusSurface;

  /// 导航栏下方的实色对比基准。
  final Color navigationSurface;

  /// 全屏页面绘制安全区底色；宿主兜底标注不覆盖路由自己的画面。
  final bool paintSafeArea;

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
              if (padding.top > 0)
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
              if (padding.bottom > 0)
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
