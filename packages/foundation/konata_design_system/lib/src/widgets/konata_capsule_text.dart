import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// 胶囊与标签单行文字的统一视觉居中组件。
///
/// 由于 `KonataNotoCJK` 字体内置较大的下方版式留白（`hhea/win` 上下行距非对称），
/// 默认按文本框几何居中的单行文字在胶囊容器中会显得偏下。
/// 本组件保留字体天然未裁切行高，按实际基线与字号计算字符光学中心，
/// 在绘制阶段将文字对齐至容器视觉中心并按设备像素网格对齐。
class KonataCapsuleText extends StatelessWidget {
  /// 构造直接承载单行文本的胶囊视觉居中组件。
  const KonataCapsuleText(
    this.text, {
    super.key,
    this.style,
    this.textAlign,
    this.maxLines = 1,
    this.overflow = TextOverflow.ellipsis,
    this.softWrap = false,
    this.strutStyle,
    this.centerEnabled = true,
  }) : child = null;

  /// 为既有文本组件（如带省略提示的文本）包装统一的视觉居中对齐。
  const KonataCapsuleText.wrap({
    super.key,
    required this.text,
    required Widget this.child,
    this.style,
    this.maxLines = 1,
    this.centerEnabled = true,
  }) : textAlign = null,
       overflow = TextOverflow.ellipsis,
       softWrap = false,
       strutStyle = null;

  /// 展示的文本内容，用于判断字符脚本视觉中心比例。
  final String text;

  /// 外部提供的显式文本样式。
  final TextStyle? style;

  /// 文本水平对齐方式。
  final TextAlign? textAlign;

  /// 最大行数，仅单行模式启用视觉居中偏移。
  final int? maxLines;

  /// 超出宽度时的溢出处理。
  final TextOverflow? overflow;

  /// 是否允许自动换行。
  final bool softWrap;

  /// 可选支柱样式。
  final StrutStyle? strutStyle;

  /// 包装模式下的子组件。
  final Widget? child;

  /// 是否启用视觉居中校正。
  final bool centerEnabled;

  static final RegExp _cjkOrKanaPattern = RegExp(
    r'[\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]',
  );

  /// 判断文本是否包含中日韩表意文字或假名，以匹配对应光学字心系数。
  static bool containsCjkOrKana(String text) => _cjkOrKanaPattern.hasMatch(text);

  @override
  Widget build(BuildContext context) {
    final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
    final rawFontSize = effectiveStyle.fontSize ?? 14.0;
    final textScaler =
        MediaQuery.maybeTextScalerOf(context) ?? TextScaler.noScaling;
    final scaledEm = textScaler.scale(rawFontSize);

    // 保留天然字高以避免小写或汉字底部被强行压缩的 height 裁切；
    // 若调用方曾传入紧缩 height，则清除以便行框基线与完整字形一致。
    final naturalStyle = effectiveStyle.height == null
        ? effectiveStyle
        : effectiveStyle.copyWith(height: null);

    final inner =
        child ??
        Text(
          text,
          maxLines: maxLines,
          overflow: overflow,
          softWrap: softWrap,
          textAlign: textAlign,
          strutStyle: strutStyle,
          style: naturalStyle,
        );

    final active = centerEnabled && (maxLines == null || maxLines == 1);
    if (!active) {
      return inner;
    }

    // 实测 KonataNotoCJK 单行在天然行高下的光学字心位于基线上方约
    // 0.355 * em（中日韩/假名）与 0.305 * em（纯拉丁/数字）。
    final visualCenterAboveBaseline =
        scaledEm * (containsCjkOrKana(text) ? 0.355 : 0.305);

    return _CapsuleVisualCenterBox(
      visualCenterAboveBaseline: visualCenterAboveBaseline,
      child: inner,
    );
  }
}

class _CapsuleVisualCenterBox extends SingleChildRenderObjectWidget {
  const _CapsuleVisualCenterBox({
    required this.visualCenterAboveBaseline,
    required super.child,
  });

  final double visualCenterAboveBaseline;

  @override
  _RenderCapsuleVisualCenter createRenderObject(BuildContext context) {
    return _RenderCapsuleVisualCenter(visualCenterAboveBaseline);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCapsuleVisualCenter renderObject,
  ) {
    renderObject.visualCenterAboveBaseline = visualCenterAboveBaseline;
  }
}

class _RenderCapsuleVisualCenter extends RenderProxyBox {
  _RenderCapsuleVisualCenter(this._visualCenterAboveBaseline);

  double _visualCenterAboveBaseline;
  double get visualCenterAboveBaseline => _visualCenterAboveBaseline;
  set visualCenterAboveBaseline(double value) {
    if (_visualCenterAboveBaseline == value) {
      return;
    }
    _visualCenterAboveBaseline = value;
    markNeedsLayout();
  }

  double _paintOffsetY = 0.0;

  @override
  void performLayout() {
    super.performLayout();
    final targetChild = child;
    if (targetChild == null) {
      _paintOffsetY = 0.0;
      return;
    }
    final baseline = targetChild.getDistanceToBaseline(
      ui.TextBaseline.alphabetic,
      onlyReal: true,
    );
    if (baseline == null || !baseline.isFinite) {
      _paintOffsetY = 0.0;
      return;
    }
    final visualCenterY = baseline - _visualCenterAboveBaseline;
    final boxMidY = size.height * 0.5;
    final rawShiftUp = visualCenterY - boxMidY;
    if (rawShiftUp <= 0.05) {
      _paintOffsetY = 0.0;
      return;
    }
    _paintOffsetY = -rawShiftUp.clamp(0.0, 4.0);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final targetChild = child;
    if (targetChild == null) {
      return;
    }
    context.paintChild(
      targetChild,
      Offset(offset.dx, offset.dy + _paintOffsetY),
    );
  }
}
