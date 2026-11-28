import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

/// 详情尺寸动效统一遵循系统减少动态效果设置。
/// 禁用动效时直接布局，避免零时长 AnimatedSize 在布局中同步通知监听器。
class DetailMotionSize extends StatefulWidget {
  const DetailMotionSize({
    super.key,
    required this.alignment,
    required this.child,
  });

  final AlignmentGeometry alignment;
  final Widget child;

  @override
  State<DetailMotionSize> createState() => _DetailMotionSizeState();
}

class _DetailMotionSizeState extends State<DetailMotionSize> {
  // 切换动画容器时保留内容元素及其焦点、滚动位置和局部状态。
  final _contentKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final content = KeyedSubtree(key: _contentKey, child: widget.child);
    if (KonataTheme.motionDuration(context, KonataTheme.motionNormal) ==
        Duration.zero) {
      return content;
    }
    return AnimatedSize(
      duration: KonataTheme.motionNormal,
      curve: KonataTheme.interactionCurve,
      alignment: widget.alignment,
      child: content,
    );
  }
}
