import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../shell/konata_modal_layer_registry.dart';
import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_overlay_style.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import 'konata_glass_dialog.dart';
import 'konata_glass_panel.dart';

/// 悬浮内嵌圆角毛玻璃侧栏（桌面距顶 56px 避开窗口控制键，触屏自适应安全区与矮屏高度）。
class KonataGlassSideSheet extends StatefulWidget {
  /// 创建悬浮毛玻璃侧栏。
  const KonataGlassSideSheet({
    super.key,
    this.title = '',
    this.header,
    required this.onClose,
    required this.child,
    this.width = 420,
    this.bottomInset = 16.0,
    this.fillSafeHeight = false,
    this.prioritizeBodyOnKeyboard = false,
  });

  /// 顶部主标题（纯文字 20px Bold，无左侧图标与下方硬分割线）。
  final String title;

  /// 自定义顶部操作区，替代文字标题。
  final Widget? header;

  /// 关闭回调（收起动画完成后触发）。
  final VoidCallback onClose;

  /// 主体内容区域。
  final Widget child;

  /// 侧栏基准宽度（默认 420px）。
  final double width;

  /// 距容器底部的安全避让间距。
  final double bottomInset;

  /// 使用安全区内的全部高度，键盘出现时仍避让尚未消费的键盘区域。
  final bool fillSafeHeight;

  /// 极矮键盘视口优先保留输入和完整结果；键盘收起后恢复原头部。
  final bool prioritizeBodyOnKeyboard;

  @override
  State<KonataGlassSideSheet> createState() => _KonataGlassSideSheetState();
}

class _KonataGlassSideSheetState extends State<KonataGlassSideSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<Offset> _slideAnimation;
  late final CurvedAnimation _fadeAnimation;
  final ValueNotifier<double> _dragDx = ValueNotifier<double>(0.0);
  bool _closing = false;
  bool _started = false;
  bool _closeDelivered = false;

  @override
  void initState() {
    super.initState();
    _controller =
        AnimationController(
          vsync: this,
          duration: KonataOverlayStyle.enterDuration,
          reverseDuration: KonataOverlayStyle.exitDuration,
        )..addStatusListener((status) {
          if (_closing && status == AnimationStatus.dismissed) _finishClose();
        });
    _fadeAnimation = CurvedAnimation(
      parent: _controller,
      curve: KonataOverlayStyle.enterCurve,
      reverseCurve: KonataOverlayStyle.exitCurve,
    );
    _slideAnimation = Tween<Offset>(
      begin: const Offset(1.06, 0),
      end: Offset.zero,
    ).animate(_fadeAnimation);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = KonataOverlayStyle.reduced(context);
    if (!_started) {
      _started = true;
      if (reduced) {
        _controller.value = 1;
      } else {
        _controller.forward();
      }
    } else if (reduced && _controller.isAnimating) {
      _controller.value = _closing ? 0 : 1;
    }
  }

  @override
  void dispose() {
    _dragDx.dispose();
    _fadeAnimation.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _finishClose() {
    if (_closeDelivered) return;
    _closeDelivered = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onClose();
    });
  }

  void _handleClose() {
    if (_closing) return;
    _closing = true;
    if (KonataOverlayStyle.reduced(context) || _controller.value == 0) {
      _controller.value = 0;
      _finishClose();
    } else {
      _controller.reverse();
    }
  }

  void _onHeaderHorizontalDragUpdate(DragUpdateDetails details) {
    if (_closing) return;
    _dragDx.value = (_dragDx.value + details.delta.dx).clamp(0.0, 500.0);
  }

  void _onHeaderHorizontalDragEnd(DragEndDetails details) {
    if (_closing) return;
    final velocity = details.primaryVelocity ?? 0.0;
    if (_dragDx.value > 56.0 || velocity > 380.0) {
      _handleClose();
      return;
    }
    _dragDx.value = 0.0;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _buildSheet);

  Widget _buildSheet(BuildContext context, BoxConstraints constraints) {
    final p = context.palette;
    final media = MediaQuery.of(context);
    final safe = media.padding;
    final isAndroid = KonataAdaptiveTokens.isAndroid;
    // 父级已缩去键盘时不重复扣减；全屏舞台不缩放时主动避让键盘。
    final width = constraints.hasBoundedWidth
        ? constraints.maxWidth
        : media.size.width;
    final height = constraints.hasBoundedHeight
        ? constraints.maxHeight
        : media.size.height;
    final availableHeight = math.max(
      0.0,
      math.min(height, media.size.height - media.viewInsets.bottom),
    );
    final keyboardOverlap = height - availableHeight;
    final hideHeader =
        widget.prioritizeBodyOnKeyboard &&
        availableHeight < 220 * (media.textScaler.scale(12) / 12) &&
        (media.viewInsets.bottom > 0 || View.of(context).viewInsets.bottom > 0);
    final isShort = availableHeight < KonataAdaptiveTokens.shortViewportHeight;
    final rightInset = math.min(
      math.max(isAndroid ? 12.0 : 16.0, safe.right + 12.0),
      width / 4,
    );
    final leftInset = math.min(safe.left + 12.0, width / 4);
    final effectiveWidth = math.min(
      widget.width,
      math.max(0.0, width - leftInset - rightInset),
    );
    final desiredTop = isShort
        ? math.max(8.0, safe.top + 8.0)
        : isAndroid
        ? math.max(KonataAdaptiveTokens.tabletTopSafeMin, safe.top + 12.0)
        : math.max(56.0, safe.top + 12.0);
    // 内容区不足时先让出宿主播控避让距离，再压缩外围留白。
    final topInset = math.min(
      desiredTop,
      math.max(0.0, availableHeight - 96.0),
    );
    final minimumBottom = math.max(8.0, safe.bottom + 8.0);
    final desiredBottom = media.viewInsets.bottom > 0
        ? minimumBottom
        : math.max(safe.bottom + 12.0, widget.bottomInset);
    final bottomInset =
        keyboardOverlap +
        math.min(
          desiredBottom,
          math.max(0.0, availableHeight - topInset - 96.0),
        );

    final barrierColor = KonataTheme.glassSideSheetBarrier(p.isDark);

    final sheetStack = Stack(
      children: [
        Positioned.fill(
          child: FadeTransition(
            opacity: _fadeAnimation,
            child: GestureDetector(
              onTap: _handleClose,
              child: Container(color: barrierColor),
            ),
          ),
        ),
        Positioned(
          top: widget.fillSafeHeight ? safe.top : topInset,
          right: rightInset,
          bottom: widget.fillSafeHeight
              ? keyboardOverlap + safe.bottom
              : bottomInset,
          width: effectiveWidth,
          child: ValueListenableBuilder<double>(
            valueListenable: _dragDx,
            builder: (context, dx, child) =>
                Transform.translate(offset: Offset(dx, 0), child: child),
            child: SlideTransition(
              position: _slideAnimation,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: KonataOverlayStyle.dialogCorners,
                  boxShadow: KonataOverlayStyle.shadows(p),
                ),
                child: KonataGlassPanel(
                  corners: KonataOverlayStyle.dialogCorners,
                  backdropFilter: KonataTheme.blurFilterSheet,
                  child: Material(
                    type: MaterialType.transparency,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (!hideHeader)
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onHorizontalDragUpdate:
                                _onHeaderHorizontalDragUpdate,
                            onHorizontalDragEnd: _onHeaderHorizontalDragEnd,
                            child: Padding(
                              padding: EdgeInsets.fromLTRB(
                                isShort ? 16 : 22,
                                isShort ? 10 : 16,
                                isShort ? 10 : 14,
                                isShort ? 6 : 10,
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child:
                                        widget.header ??
                                        Text(
                                          widget.title,
                                          style: TextStyle(
                                            color: p.textPrimary,
                                            fontSize: isShort ? 17 : 20,
                                            fontWeight: FontWeight.w700,
                                            letterSpacing: -0.2,
                                          ),
                                        ),
                                  ),
                                  if (widget.header != null)
                                    const SizedBox(width: 8),
                                  KonataGlassCloseButton(
                                    onPressed: _handleClose,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        Expanded(
                          key: const ValueKey('glass_side_sheet_body'),
                          child: widget.child,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );

    if (Navigator.maybeOf(context) != null) {
      return KonataModalRouteScope(
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) {
              _handleClose();
            }
          },
          child: sheetStack,
        ),
      );
    }
    return sheetStack;
  }
}
