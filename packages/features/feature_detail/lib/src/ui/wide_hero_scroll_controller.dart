import 'package:flutter/widgets.dart';

/// 详情宽幅滚动区的私有滚动控制器，保留框架原有滚动物理和监听语义。
///
/// 布局内无通知的像素纠正只允许失效同一个绘制目标。注册方应传当前目标的
/// `markNeedsPaint`（不构建、不改布局），并在该目标解绑时主动解除注册。
final class WideHeroScrollController extends ScrollController {
  /// 创建不改变框架常规滚动行为的宽幅控制器。
  WideHeroScrollController({
    super.initialScrollOffset,
    super.keepScrollOffset,
    super.debugLabel,
    super.onAttach,
    super.onDetach,
  });

  ({Object identity, VoidCallback invalidate})? _target;
  bool _disposed = false;

  /// 为当前绘制目标注册一次失效回调；返回的解绑函数可重复调用。
  VoidCallback bindSilentGeometryPaint(VoidCallback invalidate) {
    if (_disposed || _target != null) {
      throw StateError('宽幅滚动绘制目标已绑定或控制器已释放');
    }
    final identity = Object();
    _target = (identity: identity, invalidate: invalidate);
    return () {
      if (identical(_target?.identity, identity)) _target = null;
    };
  }

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _WideHeroScrollPosition(
        physics: physics,
        context: context,
        initialPixels: initialScrollOffset,
        keepScrollOffset: keepScrollOffset,
        oldPosition: oldPosition,
        debugLabel: debugLabel,
        onCorrection: _invalidateAfterCorrection,
      );

  void _invalidateAfterCorrection(ScrollPosition source) {
    if (positions.length == 1 && identical(positions.single, source)) {
      _target?.invalidate();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _target = null;
    super.dispose();
  }
}

final class _WideHeroScrollPosition extends ScrollPositionWithSingleContext {
  _WideHeroScrollPosition({
    required super.physics,
    required super.context,
    required super.initialPixels,
    required super.keepScrollOffset,
    required super.oldPosition,
    required super.debugLabel,
    required this.onCorrection,
  });

  final void Function(ScrollPosition source) onCorrection;

  @override
  void correctBy(double correction) {
    final before = pixels;
    super.correctBy(correction);
    if (pixels != before) onCorrection(this);
  }

  @override
  void correctPixels(double value) {
    final before = hasPixels ? pixels : null;
    super.correctPixels(value);
    if (before != null && pixels != before) onCorrection(this);
  }
}
