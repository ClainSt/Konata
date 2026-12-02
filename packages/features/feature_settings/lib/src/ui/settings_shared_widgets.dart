import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

/// 设置页统一 38×38 柔光前缀图标盒（供关于等卡片行统一复用）。
class KonataSettingsLeadingBox extends StatelessWidget {
  /// 创建前缀图标盒。
  const KonataSettingsLeadingBox({
    super.key,
    required this.child,
    this.backgroundColor,
    this.borderColor,
  });

  /// 居中展示的图标或微标文本。
  final Widget child;

  /// 可选底色覆盖（默认 `p.softFill`）。
  final Color? backgroundColor;

  /// 可选边框色覆盖（默认 `p.hairline`）。
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return SizedBox(
      width: 38,
      height: 38,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: backgroundColor ?? p.softFill,
          borderRadius: KonataTheme.borderRadiusControl,
          border: Border.all(color: borderColor ?? p.hairline, width: 1),
        ),
        child: Center(child: child),
      ),
    );
  }
}
