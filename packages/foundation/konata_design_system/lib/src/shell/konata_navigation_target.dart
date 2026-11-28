import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import '../widgets/konata_tooltip.dart';

/// 主导航选中表面与交互状态在所有布局中共享。
abstract final class KonataNavigationVisuals {
  static BoxDecoration selection(KonataPalette p, double height) =>
      BoxDecoration(
        color: p.textPrimary.withValues(alpha: p.isDark ? .13 : .09),
        border: Border.all(color: p.textPrimary.withValues(alpha: .08)),
        borderRadius: BorderRadius.circular(height / 2),
      );
}

/// 导航目标负责稳定热区、键盘激活、语义及指针反馈。
class KonataNavigationTarget extends StatefulWidget {
  const KonataNavigationTarget({
    super.key,
    required this.label,
    required this.size,
    required this.selected,
    required this.onTap,
    required this.child,
  });

  final String label;
  final Size size;
  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<KonataNavigationTarget> createState() => _KonataNavigationTargetState();
}

class _KonataNavigationTargetState extends State<KonataNavigationTarget> {
  bool _pressed = false;
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return KonataTooltip(
      message: widget.label,
      child: Semantics(
        label: widget.label,
        selected: widget.selected,
        button: true,
        onTap: widget.onTap,
        child: FocusableActionDetector(
          mouseCursor: SystemMouseCursors.click,
          onShowHoverHighlight: (value) => setState(() => _hovered = value),
          onShowFocusHighlight: (value) => setState(() => _focused = value),
          shortcuts: const {
            SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          },
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                widget.onTap();
                return null;
              },
            ),
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: widget.onTap,
            onTapDown: (_) => setState(() => _pressed = true),
            onTapUp: (_) => setState(() => _pressed = false),
            onTapCancel: () => setState(() => _pressed = false),
            child: SizedBox(
              width: widget.size.width,
              height: widget.size.height,
              child: AnimatedContainer(
                duration: reduced ? Duration.zero : KonataTheme.motionFast,
                decoration: BoxDecoration(
                  color: !widget.selected && (_hovered || _focused)
                      ? p.textPrimary.withValues(alpha: .07)
                      : Colors.transparent,
                  border: Border.all(
                    color: _focused
                        ? p.textPrimary.withValues(alpha: .5)
                        : Colors.transparent,
                  ),
                  borderRadius: BorderRadius.circular(
                    widget.size.shortestSide / 2,
                  ),
                ),
                child: Center(
                  child: AnimatedScale(
                    duration: reduced ? Duration.zero : KonataTheme.motionFast,
                    scale: _pressed && !reduced ? .96 : 1,
                    child: ExcludeSemantics(child: widget.child),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
