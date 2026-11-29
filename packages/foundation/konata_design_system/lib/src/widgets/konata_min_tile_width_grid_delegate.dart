import 'package:flutter/rendering.dart';

import '../tokens/konata_layout_space.dart';

/// 由网格真实横轴净宽决定列数，保证每个预览尽可能满足最小可读宽度。
final class KonataMinTileWidthGridDelegate extends SliverGridDelegate {
  const KonataMinTileWidthGridDelegate({
    required this.minTileWidth,
    required this.childAspectRatio,
    this.crossAxisSpacing = 0,
    this.mainAxisSpacing = 0,
  });

  final double minTileWidth;
  final double childAspectRatio;
  final double crossAxisSpacing;
  final double mainAxisSpacing;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) =>
      SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: KonataLayoutSpace.columnsFor(
          usableWidth: constraints.crossAxisExtent,
          minTileWidth: minTileWidth,
          spacing: crossAxisSpacing,
        ),
        childAspectRatio: childAspectRatio,
        crossAxisSpacing: crossAxisSpacing,
        mainAxisSpacing: mainAxisSpacing,
      ).getLayout(constraints);

  @override
  bool shouldRelayout(covariant KonataMinTileWidthGridDelegate oldDelegate) =>
      minTileWidth != oldDelegate.minTileWidth ||
      childAspectRatio != oldDelegate.childAspectRatio ||
      crossAxisSpacing != oldDelegate.crossAxisSpacing ||
      mainAxisSpacing != oldDelegate.mainAxisSpacing;
}
