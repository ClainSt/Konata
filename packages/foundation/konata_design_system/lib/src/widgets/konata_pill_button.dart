import 'dart:ui' as ui;

import 'package:flutter/rendering.dart'
    show MatrixUtils, PaintingContext, PipelineOwner, RenderBox, RenderProxyBox;
import 'package:material_ui/material_ui.dart';

import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import '../tokens/konata_typography.dart';
import 'konata_capsule_text.dart';

/// 胶囊按钮视觉变体。
enum KonataPillVariant {
  /// 高对比度主操作按钮（暗色纯白底黑字 / 亮色深墨黑底白字）。
  primary,

  /// 无边框半透明柔和融合次级按钮。
  secondary,

  /// 无底色纯文字轻量按钮。
  ghost,

  /// 告警/危险操作语义胶囊按钮（二次确认清理/删除）。
  danger,
}

/// 仅在主按钮自身的同步绘制中解析可选填充，不应保留消费者或绘制帧。
///
/// 画笔使用按钮局部逻辑坐标，左上角为原点。
/// 返回空值时原底色、透明度和描边保持不变。
typedef KonataPillSurfaceResolver =
    KonataPillSurfaceFill? Function(RenderBox consumer);

/// 一次同步主按钮绘制所借用的填充材料。
///
/// 无论采用或拒绝画笔，按钮都会在本次绘制中释放租约，不留到下一帧。
final class KonataPillSurfaceFill {
  /// 创建一份仅供当次绘制消费的填充租约。
  const KonataPillSurfaceFill({required Paint paint, VoidCallback? release})
    : this._(paint, null, release);

  /// 当前绘制借用一份以按钮左上为原点的局部图片。
  ///
  /// [release] 必须同步释放这份图片；无论能否绘制均调用一次。
  const KonataPillSurfaceFill.picture({
    required ui.Picture picture,
    required VoidCallback release,
  }) : this._(null, picture, release);

  const KonataPillSurfaceFill._(this._paint, this._picture, this.release);

  final ui.Picture? _picture;
  final Paint? _paint;

  /// 使用按钮局部逻辑坐标的填充画笔。
  Paint get paint =>
      _paint ?? (throw StateError('Picture fill has no replacement Paint'));

  /// 当次绘制后可选的同步资源释放，例如销毁这次创建的着色器。
  final VoidCallback? release;
}

/// 全站统一全圆角胶囊按钮。
class KonataPillButton extends StatefulWidget {
  /// 创建主操作高对比胶囊按钮。
  const KonataPillButton.primary({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.trailing,
    this.compact = false,
    this.padding,
    this.height,
    this.borderColor,
    this.activeSurfaceResolver,
    this.activeSurfaceRepaint,
  }) : variant = KonataPillVariant.primary;

  /// 创建次级无边框柔和融合胶囊按钮。
  const KonataPillButton.secondary({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.trailing,
    this.compact = false,
    this.padding,
    this.height,
    this.borderColor,
  }) : variant = KonataPillVariant.secondary,
       activeSurfaceResolver = null,
       activeSurfaceRepaint = null;

  /// 创建无底色文字胶囊按钮。
  const KonataPillButton.ghost({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.trailing,
    this.compact = false,
    this.padding,
    this.height,
    this.borderColor,
  }) : variant = KonataPillVariant.ghost,
       activeSurfaceResolver = null,
       activeSurfaceRepaint = null;

  /// 创建告警危险语义胶囊按钮。
  const KonataPillButton.danger({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.trailing,
    this.compact = false,
    this.padding,
    this.height,
    this.borderColor,
  }) : variant = KonataPillVariant.danger,
       activeSurfaceResolver = null,
       activeSurfaceRepaint = null;

  /// 按钮文案。
  final String label;

  /// 可选前置图标。
  final IconData? icon;

  /// 可选尾部自定义控件（如动态旋转箭头）。
  final Widget? trailing;

  /// 点击回调（为 `null` 时进入禁用态）。
  final VoidCallback? onPressed;

  /// 按钮样式变体。
  final KonataPillVariant variant;

  /// 是否使用紧凑内边距。
  final bool compact;

  /// 可选自定义内边距（覆盖默认宽松/紧凑内边距）。
  final EdgeInsetsGeometry? padding;

  /// 可选固定高度（用于与同排输入框严格等高居中对齐）。
  final double? height;

  /// 可选显式描边色。
  final Color? borderColor;

  /// 可选的主按钮填充；未提供时无额外绘制节点。
  final KonataPillSurfaceResolver? activeSurfaceResolver;

  /// 可选的主按钮重绘信号；仅在界面线程正式绘制之前发出。
  ///
  /// 禁用或未提供填充解析器时不订阅。信号只让当前填充绘制失效，不重建布局。
  final Listenable? activeSurfaceRepaint;

  @override
  State<KonataPillButton> createState() => _KonataPillButtonState();
}

class _KonataPillButtonState extends State<KonataPillButton> {
  bool _hovered = false;
  _PillSurfaceScope? _surfaceScope;

  Widget _buildLabel(BuildContext context, Color color, bool enabled) {
    final fontSize = KonataTypography.of(
      context,
    ).control(compact: widget.compact);
    return KonataCapsuleText(
      widget.label,
      style: TextStyle(
        color: color,
        fontSize: fontSize,
        fontWeight:
            widget.variant == KonataPillVariant.primary ||
                widget.variant == KonataPillVariant.danger
            ? FontWeight.w600
            : FontWeight.w500,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final enabled = widget.onPressed != null;

    final Color bgColor;
    final Color fgColor;
    Color? borderColor;
    switch (widget.variant) {
      case KonataPillVariant.primary:
        bgColor = _hovered && enabled
            ? p.primaryButtonHoverBg
            : p.primaryButtonBg;
        fgColor = p.primaryButtonFg;
      case KonataPillVariant.secondary:
        bgColor = _hovered && enabled
            ? p.secondaryButtonHoverBg
            : p.secondaryButtonBg;
        fgColor = p.textPrimary;
      case KonataPillVariant.ghost:
        bgColor = _hovered && enabled
            ? p.secondaryButtonBg
            : Colors.transparent;
        fgColor = _hovered && enabled ? p.textPrimary : p.textSecondary;
      case KonataPillVariant.danger:
        bgColor = _hovered && enabled
            ? Color.lerp(p.dangerBadge.bg, p.danger, 0.16)!
            : p.dangerBadge.bg;
        fgColor = p.dangerBadge.fg;
        borderColor = widget.borderColor ?? p.dangerBadge.border;
    }
    if (widget.variant != KonataPillVariant.danger &&
        widget.borderColor != null) {
      borderColor = widget.borderColor;
    }

    final padding =
        widget.padding ??
        (widget.height != null
            ? EdgeInsets.symmetric(horizontal: widget.compact ? 14 : 18)
            : (widget.compact
                  ? const EdgeInsets.symmetric(horizontal: 13, vertical: 7)
                  : const EdgeInsets.symmetric(horizontal: 18, vertical: 10)));

    final duration = KonataTheme.motionDuration(
      context,
      KonataTheme.motionFast,
    );
    final secondary = widget.variant == KonataPillVariant.secondary;
    final decoration = BoxDecoration(
      color: secondary ? null : bgColor,
      gradient: secondary
          ? KonataTheme.controlSheenGradient(
              p,
              baseColor: bgColor,
              hovered: _hovered && enabled,
            )
          : null,
      borderRadius: KonataTheme.borderRadiusPill,
      border: borderColor == null
          ? null
          : Border.all(color: borderColor, width: 1),
    );
    final resolve = widget.activeSurfaceResolver;
    final scope = resolve == null
        ? null
        : (_surfaceScope ??= _PillSurfaceScope());
    Widget pill = AnimatedContainer(
      duration: duration,
      curve: KonataTheme.interactionCurve,
      height: widget.height,
      padding: padding,
      decoration: scope == null
          ? decoration
          : _PillSurfaceDecoration(decoration, scope),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (widget.icon != null) ...[
            Icon(widget.icon, size: widget.compact ? 15 : 17, color: fgColor),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: _buildLabel(context, fgColor, enabled),
            ),
          ),
          if (widget.trailing != null) ...[
            const SizedBox(width: 2),
            widget.trailing!,
          ],
        ],
      ),

    );
    if (scope != null) {
      pill = _PillSurfaceConsumer(
        scope: scope,
        resolve: enabled ? resolve : null,
        repaint: widget.activeSurfaceRepaint,
        child: pill,
      );
    }
    Widget visualPill = AnimatedOpacity(
      duration: duration,
      opacity: enabled ? 1.0 : 0.45,
      child: pill,
    );

    if (KonataAdaptiveTokens.isAndroid) {
      // Android 仅在最外层扩展 48dp 透明触控热区，内层染色胶囊严格保留 Windows 同源修长比例。
      visualPill = ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: KonataAdaptiveTokens.touchTarget,
          minWidth: KonataAdaptiveTokens.touchTarget,
        ),
        child: Center(widthFactor: 1, heightFactor: 1, child: visualPill),
      );
    }

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.15,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          child: visualPill,
        ),
      ),
    );
  }
}

final class _PillSurfaceScope {
  _PillSurfacePass? active;
}

final class _PillSurfacePass {
  _PillSurfacePass(this.consumer, this.bounds, this.resolve);

  final RenderBox consumer;
  final Rect bounds;
  final KonataPillSurfaceResolver? resolve;
  bool _consumed = false;

  KonataPillSurfaceFill? take(Rect requestedBounds) {
    if (_consumed || requestedBounds != bounds) return null;
    _consumed = true;
    return resolve?.call(consumer);
  }
}

final class _PillSurfaceConsumer extends SingleChildRenderObjectWidget {
  const _PillSurfaceConsumer({
    required this.scope,
    required this.resolve,
    required this.repaint,
    required super.child,
  });

  final _PillSurfaceScope scope;
  final KonataPillSurfaceResolver? resolve;
  final Listenable? repaint;

  @override
  _RenderPillSurface createRenderObject(BuildContext context) =>
      _RenderPillSurface(scope, resolve, repaint);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPillSurface renderObject,
  ) {
    renderObject
      ..scope = scope
      ..updateSurfaceInputs(resolve, repaint);
  }
}

final class _RenderPillSurface extends RenderProxyBox {
  _RenderPillSurface(this._scope, this._resolve, this._repaint);

  _PillSurfaceScope _scope;
  KonataPillSurfaceResolver? _resolve;
  Listenable? _repaint;
  Listenable? _listeningToRepaint;
  late final VoidCallback _repaintListener = _handleRepaint;

  set scope(_PillSurfaceScope value) {
    if (identical(value, _scope)) return;
    _scope = value;
    markNeedsPaint();
  }

  void updateSurfaceInputs(
    KonataPillSurfaceResolver? resolve,
    Listenable? repaint,
  ) {
    if (identical(resolve, _resolve) && identical(repaint, _repaint)) return;
    _resolve = resolve;
    _repaint = repaint;
    _updateRepaintSubscription();
    markNeedsPaint();
  }

  void _updateRepaintSubscription() {
    final desired = attached && _resolve != null ? _repaint : null;
    if (identical(desired, _listeningToRepaint)) return;
    _removeRepaintSubscription();
    _listeningToRepaint = desired;
    desired?.addListener(_repaintListener);
  }

  void _removeRepaintSubscription() {
    final previous = _listeningToRepaint;
    _listeningToRepaint = null;
    previous?.removeListener(_repaintListener);
  }

  void _handleRepaint() {
    if (attached && _listeningToRepaint != null) markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _updateRepaintSubscription();
  }

  @override
  void detach() {
    _removeRepaintSubscription();
    super.detach();
  }

  @override
  void dispose() {
    _removeRepaintSubscription();
    super.dispose();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final scope = _scope;
    // 仅让同一绘制栈中的原装饰借用本按钮，绝不跨帧保留。
    final previous = scope.active;
    scope.active = previous == null
        ? _PillSurfacePass(this, offset & size, _resolve)
        : null;
    try {
      super.paint(context, offset);
    } finally {
      scope.active = previous;
    }
  }
}

final class _PillSurfaceDecoration extends Decoration {
  const _PillSurfaceDecoration(this.base, this.scope);

  final BoxDecoration base;
  final _PillSurfaceScope scope;

  @override
  EdgeInsetsGeometry get padding => base.padding;

  @override
  bool get isComplex => base.isComplex;

  @override
  bool debugAssertIsValid() => base.debugAssertIsValid();

  @override
  Path getClipPath(Rect rect, TextDirection textDirection) =>
      base.getClipPath(rect, textDirection);

  @override
  bool hitTest(Size size, Offset position, {TextDirection? textDirection}) =>
      base.hitTest(size, position, textDirection: textDirection);

  @override
  Decoration? lerpFrom(Decoration? a, double t) => _lerp(a, t, from: true);

  @override
  Decoration? lerpTo(Decoration? b, double t) => _lerp(b, t, from: false);

  Decoration? _lerp(Decoration? other, double t, {required bool from}) {
    if (other is _PillSurfaceDecoration) {
      final colorAndBorder = from
          ? BoxDecoration.lerp(other.base, base, t)!
          : BoxDecoration.lerp(base, other.base, t)!;
      // 不让不同按钮的装饰在过渡中共享绘制作用域。
      return identical(other.scope, scope)
          ? _PillSurfaceDecoration(colorAndBorder, scope)
          : colorAndBorder;
    }
    if (other is BoxDecoration) {
      return from
          ? BoxDecoration.lerp(other, base, t)
          : BoxDecoration.lerp(base, other, t);
    }
    if (other != null) return null;
    return from
        ? BoxDecoration.lerp(null, base, t)
        : BoxDecoration.lerp(base, null, t);
  }

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) =>
      _PillSurfacePainter(base, scope, onChanged);

  @override
  bool operator ==(Object other) =>
      other is _PillSurfaceDecoration &&
      identical(other.scope, scope) &&
      other.base == base;

  @override
  int get hashCode => Object.hash(identityHashCode(scope), base);
}

final class _PillSurfacePainter extends BoxPainter {
  _PillSurfacePainter(this._base, this._scope, VoidCallback? onChanged)
    : _fallback = _base.createBoxPainter(onChanged),
      _border = BoxDecoration(
        border: _base.border,
        borderRadius: _base.borderRadius,
      ).createBoxPainter(onChanged),
      super(onChanged);

  final BoxDecoration _base;
  final _PillSurfaceScope _scope;
  final BoxPainter _fallback;
  final BoxPainter _border;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final rect = offset & configuration.size!;
    final pass = _scope.active;
    final fill = pass?.take(rect);
    if (fill == null) {
      _fallback.paint(canvas, offset, configuration);
      return;
    }

    try {
      final picture = fill._picture;
      if (picture != null) {
        _fallback.paint(canvas, offset, configuration);
        _paintOwnedPicture(canvas, configuration, rect, pass!.consumer, picture);
        return;
      }

      final paint = fill.paint;
      if (paint.style != PaintingStyle.fill ||
          paint.blendMode != BlendMode.srcOver ||
          paint.imageFilter != null ||
          paint.maskFilter != null) {
        _fallback.paint(canvas, offset, configuration);
        return;
      }

      final localRect = Offset.zero & rect.size;
      final rounded = _base.borderRadius!
          .resolve(configuration.textDirection)
          .toRRect(localRect);

      // 有效材料只替换底色，先收好裁剪，再画旧描边与原有前景。
      canvas.save();
      try {
        canvas.translate(rect.left, rect.top);
        canvas.clipRRect(rounded);
        canvas.drawRect(localRect, paint);
      } finally {
        canvas.restore();
      }
      _border.paint(canvas, offset, configuration);
    } finally {
      fill.release?.call();
    }
  }

  void _paintOwnedPicture(
    Canvas canvas,
    ImageConfiguration configuration,
    Rect rect,
    RenderBox consumer,
    ui.Picture picture,
  ) {
    final radius = _base.borderRadius;
    final direction = configuration.textDirection;
    final dpr = configuration.devicePixelRatio;
    if (_base.shape != BoxShape.rectangle ||
        radius == null ||
        direction == null ||
        dpr == null ||
        !dpr.isFinite ||
        dpr <= 0 ||
        !consumer.attached) {
      return;
    }
    final translation = MatrixUtils.getAsTranslation(
      consumer.getTransformTo(null),
    );
    if (translation == null || !translation.isFinite) return;

    final border = _base.border;
    if (border != null && (border is! Border || !border.isUniform)) return;
    final side = border is Border ? border.top : BorderSide.none;
    // 给真实边线和最少一物理像素的抗锯齿范围让位。
    final inset =
        (side.style == BorderStyle.none ? 0.0 : side.strokeInset) +
        (dpr < 1 ? 1 / dpr : 1.0);
    if (!inset.isFinite ||
        inset <= 0 ||
        !rect.width.isFinite ||
        !rect.height.isFinite ||
        rect.width <= 2 * inset ||
        rect.height <= 2 * inset) {
      return;
    }

    final rounded = radius
        .resolve(direction)
        .toRRect(Offset.zero & rect.size)
        .scaleRadii()
        .deflate(inset);
    canvas.save();
    try {
      canvas.translate(rect.left, rect.top);
      canvas.clipRRect(rounded);
      // 局部隔离允许透明、清除等指令，不把擦除传播到已经绘制的底板。
      canvas.saveLayer(rounded.outerRect, Paint());
      try {
        canvas.drawPicture(picture);
      } finally {
        canvas.restore();
      }
    } finally {
      canvas.restore();
    }
  }

  @override
  void dispose() {
    _fallback.dispose();
    _border.dispose();
    super.dispose();
  }
}

/// 源文件名 / 目录提取词的一键快捷填入胶囊栏（供手动匹配与混合匹配工作台共用）。
class KonataQuickFillRow extends StatelessWidget {
  /// 创建一键快捷填入胶囊栏。
  const KonataQuickFillRow({
    super.key,
    required this.terms,
    required this.onPick,
    this.disabled = false,
  });

  /// 提取出的清洗关键词列表；为空时不渲染任何内容。
  final List<String> terms;

  /// 点击任意胶囊时的回调（传入对应关键词）。
  final ValueChanged<String> onPick;

  /// 是否禁用交互。
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    if (terms.isEmpty) return const SizedBox.shrink();
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '快捷填入：',
            style: TextStyle(
              color: p.textMuted,
              fontSize: KonataTheme.fontSizeCaptionSm,
            ),
          ),
          for (final term in terms)
            KonataPillButton.secondary(
              label: term,
              compact: true,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              onPressed: disabled ? null : () => onPick(term),
            ),
        ],
      ),
    );
  }
}
