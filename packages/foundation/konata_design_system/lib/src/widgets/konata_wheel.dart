import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// 让命中路径中最内层可处理滚轮的控件独占事件。
abstract final class KonataWheel {
  static void vertical(PointerSignalEvent event, ValueChanged<double> action) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      action(event.scrollDelta.dy);
    });
  }

  /// 原生横向信号由列表自行处理。内容放得下时，将纵向滚轮留给外页。
  static void horizontalList(
    PointerSignalEvent event,
    ScrollController controller,
  ) {
    if (!controller.hasClients) return;
    final position = controller.position;
    if (!position.hasContentDimensions ||
        position.maxScrollExtent <= position.minScrollExtent) {
      return;
    }
    vertical(event, position.pointerScroll);
  }
}
