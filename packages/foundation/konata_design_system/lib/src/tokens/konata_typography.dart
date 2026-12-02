import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'konata_theme.dart';

/// 以当前窗口净空间解析语义字号，与系统无障碍缩放分别计算。
final class KonataTypography {
  const KonataTypography._(this._room);

  /// 矮横屏和分屏使用紧凑排版，宽裕视口平滑增加各层级的字号。
  /// 不使用物理像素、设备型号或键盘遮挡高度决定字号。
  factory KonataTypography.forSpace(Size size) {
    final shortest = math.min(size.width, size.height);
    return KonataTypography._(((shortest - 360) / 440).clamp(0.0, 1.0));
  }

  /// 局部受限组件可提供父约束净宽；系统安全区只用于宿主尺寸。
  static KonataTypography of(BuildContext context, {double? availableWidth}) {
    final size = MediaQuery.sizeOf(context);
    final safe = MediaQuery.viewPaddingOf(context);
    final width = math.max(0.0, size.width - safe.horizontal);
    final height = math.max(0.0, size.height - safe.vertical);
    return KonataTypography.forSpace(
      Size(math.min(width, availableWidth ?? width), height),
    );
  }

  final double _room;

  /// 一级页面标题，紧凑空间保留内容优先的标题层级。
  double get pageTitle => 24 + 4 * _room;

  /// 弹窗和分区标题。
  double get dialogTitle => 16.5 + 1.5 * _room;

  /// 设置分类及重要卡片标题。
  double get categoryTitle => KonataTheme.fontSizeTitleLg + _room;

  /// 正文与输入文字。
  double get body => KonataTheme.fontSizeBody + 1.5 * _room;

  /// 辅助说明与输入标签。
  double get bodySmall => KonataTheme.fontSizeBodySm + _room;

  double get caption => KonataTheme.fontSizeCaption + _room;

  /// 控件文字只适度增长，留出图标与触控区域。
  double control({required bool compact}) =>
      (compact ? KonataTheme.fontSizeBodyXs : KonataTheme.fontSizeBody) + _room;
}
