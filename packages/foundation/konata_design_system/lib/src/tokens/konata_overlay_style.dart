import 'package:material_ui/material_ui.dart';

import 'konata_palette.dart';
import 'konata_theme.dart';

/// 同源悬浮界面材质：弹窗、菜单和抽屉共用色面、细描边与无超调动效。
abstract final class KonataOverlayStyle {
  static const double cardRadius = 16;
  static const double dialogRadius = 24;
  static const double menuRadius = 20;
  static const double sheetRadius = 24;
  static const double closeRadius = 999;
  static const Duration enterDuration = Duration(milliseconds: 200);
  static const Duration exitDuration = Duration(milliseconds: 160);
  static const Curve enterCurve = Curves.easeOutCubic;
  static const Curve exitCurve = Curves.easeInCubic;
  static const double initialScale = .97;

  static const BorderRadius dialogCorners = BorderRadius.all(
    Radius.circular(dialogRadius),
  );
  static const BorderRadius menuCorners = BorderRadius.all(
    Radius.circular(menuRadius),
  );

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static AnimationStyle animationStyle(BuildContext context) => reduced(context)
      ? AnimationStyle.noAnimation
      : const AnimationStyle(
          duration: enterDuration,
          reverseDuration: exitDuration,
          curve: enterCurve,
          reverseCurve: exitCurve,
        );

  static BoxDecoration panel(
    KonataPalette palette, {
    required BorderRadius corners,
    Color? surfaceColor,
    Color? borderColor,
    bool bottomSheet = false,
  }) {
    final edge = BorderSide(
      color: borderColor ?? KonataTheme.glassDialogBorder(palette),
      width: 1,
    );
    return BoxDecoration(
      gradient: KonataTheme.opticalSheenGradient(
        palette,
        baseColor: surfaceColor ?? KonataTheme.glassDialogSurface(palette),
      ),
      borderRadius: corners,
      border: bottomSheet
          ? Border(top: edge, left: edge, right: edge)
          : Border.fromBorderSide(edge),
    );
  }

  static List<BoxShadow> shadows(KonataPalette palette) => [
    BoxShadow(
      color: KonataTheme.glassDialogShadow(palette),
      blurRadius: 28,
      offset: const Offset(0, 10),
    ),
  ];

  /// 只缩放真实浮层，不改变锚点、路由命中范围或内容测量约束。
  static Widget scalePanel(
    BuildContext context, {
    required Widget child,
    Alignment alignment = Alignment.center,
  }) {
    final route = ModalRoute.of(context);
    final animation = route is PopupRoute && !reduced(context)
        ? route.animation
        : null;
    return ScaleTransition(
      alignment: alignment,
      scale:
          animation
              ?.drive(CurveTween(curve: enterCurve))
              .drive(Tween<double>(begin: initialScale, end: 1)) ??
          const AlwaysStoppedAnimation<double>(1),
      child: child,
    );
  }
}
