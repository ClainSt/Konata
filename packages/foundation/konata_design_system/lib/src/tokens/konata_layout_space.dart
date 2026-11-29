import 'dart:math' as math;

import 'package:flutter/rendering.dart';

/// 组件在当前父约束内可分配的净空间，独立于设备名称及屏幕尺寸。
final class KonataLayoutSpace {
  const KonataLayoutSpace(this.size);

  /// 仅无界的轴回退至宿主视口；调用方只扣除尚未被父布局消费的空间。
  factory KonataLayoutSpace.fromConstraints(
    BoxConstraints constraints, {
    required Size fallback,
    EdgeInsets reserved = EdgeInsets.zero,
  }) {
    return KonataLayoutSpace(
      Size(
        math.max(
          0.0,
          (constraints.hasBoundedWidth
                  ? constraints.maxWidth
                  : fallback.width) -
              reserved.horizontal,
        ),
        math.max(
          0.0,
          (constraints.hasBoundedHeight
                  ? constraints.maxHeight
                  : fallback.height) -
              reserved.vertical,
        ),
      ),
    );
  }

  final Size size;

  /// 各组件提供自身内容的最小合理宽高，必要时附加构图比例。
  bool fits({
    required double minWidth,
    double minHeight = 0,
    double minAspectRatio = 0,
  }) =>
      size.width >= minWidth &&
      size.height >= minHeight &&
      size.width >= size.height * minAspectRatio;

  /// 最小卡宽优先；窄至不足一张卡宽时仍保留一列，不虚增视口。
  static int columnsFor({
    required double usableWidth,
    required double minTileWidth,
    required double spacing,
  }) {
    assert(usableWidth.isFinite && usableWidth >= 0);
    assert(minTileWidth.isFinite && minTileWidth > 0);
    assert(spacing.isFinite && spacing >= 0);
    return math.max(
      1,
      ((usableWidth + spacing) / (minTileWidth + spacing)).floor(),
    );
  }
}
