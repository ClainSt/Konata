import 'package:flutter/widgets.dart';

/// 由桌面外壳层向页面子树透传悬浮玻璃顶栏顶部避让高度的纯 Flutter 作用域。
class KonataTopClearanceScope extends InheritedWidget {
  /// 创建顶部安全避让高度作用域。
  const KonataTopClearanceScope({
    super.key,
    required this.topClearance,
    required super.child,
  });

  /// 当前生效的顶部防遮挡避让高度（逻辑像素）。
  final double topClearance;

  /// 读取祖先节点透传的顶部避让高度（未包覆时返回 `null`）。
  static double? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<KonataTopClearanceScope>()
        ?.topClearance;
  }

  /// 读取祖先节点透传的顶部避让高度（未包覆时安全回退为 `0.0`）。
  static double of(BuildContext context) => maybeOf(context) ?? 0.0;

  @override
  bool updateShouldNotify(KonataTopClearanceScope oldWidget) {
    return (topClearance - oldWidget.topClearance).abs() > 0.25;
  }
}
