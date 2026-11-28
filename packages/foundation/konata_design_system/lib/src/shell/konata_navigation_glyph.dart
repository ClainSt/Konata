import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../tokens/konata_palette.dart';

/// 四个主导航共享图形语言，选中时只在图形内部播放一次专属动作。
class KonataNavigationGlyph extends StatefulWidget {
  const KonataNavigationGlyph({
    super.key,
    required this.id,
    required this.fallback,
    required this.color,
    required this.size,
    required this.selected,
  });

  static const double phoneSize = 30;
  static const double tabletSize = 34;
  static const double desktopSize = 24;

  final String id;
  final IconData fallback;
  final Color color;
  final double size;
  final bool selected;

  @override
  State<KonataNavigationGlyph> createState() => _KonataNavigationGlyphState();
}

class _KonataNavigationGlyphState extends State<KonataNavigationGlyph>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 480);
  static const _animatedIds = {'library', 'sources', 'history', 'settings'};
  late final AnimationController _gesture;
  bool get _reduced => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  @override
  void initState() {
    super.initState();
    _gesture = AnimationController(vsync: this, duration: _duration, value: 1);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced && _gesture.isAnimating) _gesture.value = 1;
  }

  @override
  void didUpdateWidget(covariant KonataNavigationGlyph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_reduced || oldWidget.id != widget.id) {
      _gesture.value = 1;
      return;
    }
    if (!oldWidget.selected &&
        widget.selected &&
        _animatedIds.contains(widget.id)) {
      _gesture.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _gesture.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.id;
    final color = widget.color;
    final size = widget.size;
    if (id == 'settings') {
      final mark = Image.asset(
        'assets/konata_mark_mono.png',
        package: 'konata_design_system',
        width: size,
        height: size,
        fit: BoxFit.contain,
        excludeFromSemantics: true,
      );
      final face = AnimatedBuilder(
        animation: _gesture,
        child: mark,
        builder: (_, child) => CustomPaint(
          key: const ValueKey('nav_glyph_art_settings'),
          foregroundPainter: _KonataWinkPainter(_wink(_gesture.value)),
          child: child,
        ),
      );
      // 原画与眼睑统一反相和透明度，避免眨眼时出现突兀的白块。
      return Opacity(
        opacity: color.a,
        child: context.palette.isDark
            ? ColorFiltered(
                colorFilter: const ColorFilter.matrix([
                  -1,
                  0,
                  0,
                  0,
                  255,
                  0,
                  -1,
                  0,
                  0,
                  255,
                  0,
                  0,
                  -1,
                  0,
                  255,
                  0,
                  0,
                  0,
                  1,
                  0,
                ]),
                child: face,
              )
            : face,
      );
    }
    if (!const {'library', 'sources', 'history', 'sync'}.contains(id)) {
      return Icon(widget.fallback, size: size, color: color);
    }
    return SizedBox.square(
      dimension: size,
      child: AnimatedBuilder(
        animation: _gesture,
        builder: (_, _) => CustomPaint(
          key: ValueKey('nav_glyph_art_$id'),
          painter: _NavigationGlyphPainter(id, color, _gesture.value),
        ),
      ),
    );
  }

  double _wink(double t) {
    if (t <= .1 || t >= .9) return 0;
    if (t < .35) return Curves.easeInOut.transform((t - .1) / .25);
    if (t <= .57) return 1;
    return 1 - Curves.easeInOut.transform((t - .57) / .33);
  }
}

class _KonataWinkPainter extends CustomPainter {
  const _KonataWinkPainter(this.closure);
  final double closure;

  @override
  void paint(Canvas canvas, Size size) {
    if (closure <= 0) return;
    canvas.save();
    canvas.scale(size.width / 128, size.height / 128);
    // 坐标依据仓内128像素原画左眼轮廓，保留头发、右眼与脸部其余细节。
    final lid = Path()
      ..moveTo(37.2, 77.6)
      ..lineTo(47.6, 73.9)
      ..quadraticBezierTo(50.4, 79.4, 50.6, 86.5)
      ..quadraticBezierTo(49.1, 90.1, 44.2, 90)
      ..quadraticBezierTo(38.0, 90.0, 36.8, 83.0)
      ..close();
    canvas.drawPath(
      lid,
      Paint()..color = Colors.white.withValues(alpha: closure),
    );
    final lash = Path()
      ..moveTo(33.8, 78.1)
      ..quadraticBezierTo(42.2, 81.9, 48.8, 75.1);
    canvas.drawPath(
      lash,
      Paint()
        ..color = Colors.black.withValues(alpha: closure)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.8
        ..strokeCap = StrokeCap.round,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _KonataWinkPainter oldDelegate) =>
      closure != oldDelegate.closure;
}

class _NavigationGlyphPainter extends CustomPainter {
  const _NavigationGlyphPainter(this.id, this.color, this.progress);

  final String id;
  final Color color;
  final double progress;

  double _wave(double delay) {
    final t = ((progress - delay) / (1 - delay)).clamp(0.0, 1.0);
    if (t == 0 || t == 1) return 0;
    return math.sin(t * math.pi * 2) * math.sin(t * math.pi);
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final fill = Paint()..color = color;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    RRect rr(double l, double t, double r, double b, double radius) =>
        RRect.fromRectAndRadius(
          Rect.fromLTRB(l, t, r, b),
          Radius.circular(radius),
        );
    switch (id) {
      case 'library':
        // 三册盒体各自围绕底端摇摆，起始和结束保持收藏排列。
        for (var i = 0; i < 3; i++) {
          final x = [4.55, 11.35, 18.6][i];
          final w = _wave(i * .09);
          canvas.save();
          canvas.translate(x, 21 - w.abs() * 1.2);
          canvas.rotate((i == 2 ? -0.17 : 0) + w * .20);
          canvas.drawRRect(rr(-2.55, -18, 2.55, 0, 1.65), fill);
          canvas.restore();
        }
      case 'sources':
        final pulse = progress == 0 || progress == 1
            ? 0.0
            : math.sin(math.pi * progress);
        final shake = _wave(.25);
        canvas.save();
        canvas.translate(12, 20);
        canvas.rotate(shake * .08);
        canvas.translate(-12, -20);
        final back = Path()
          ..moveTo(3, 12)
          ..lineTo(3, 7)
          ..quadraticBezierTo(3, 4.5, 6, 4.5)
          ..lineTo(9.5, 4.5)
          ..lineTo(12, 7)
          ..lineTo(19, 7)
          ..quadraticBezierTo(21, 7, 21, 10)
          ..lineTo(21, 13);
        canvas.drawPath(back, stroke..strokeWidth = 1.7);
        // 纸片先从夹层露出，再滑入前片后方。
        final paperTop = 5.8 - pulse * 4.1;
        canvas.drawRRect(
          rr(9, paperTop, 17.5, 15, 1),
          stroke..strokeWidth = 1.4,
        );
        canvas.drawLine(
          Offset(11, paperTop + 3),
          Offset(15.4, paperTop + 3),
          stroke,
        );
        final lip = 11.5 + pulse * 1.7;
        final front = Path()
          ..moveTo(2.2, lip)
          ..quadraticBezierTo(2.2, lip - 1.8, 4.2, lip - 1.8)
          ..lineTo(19.8, lip - 1.8)
          ..quadraticBezierTo(22, lip - 1.8, 21.8, lip)
          ..lineTo(20.5, 19)
          ..quadraticBezierTo(20.2, 21, 18.1, 21)
          ..lineTo(5.9, 21)
          ..quadraticBezierTo(3.8, 21, 3.5, 19)
          ..close();
        canvas.drawPath(front, fill);
        canvas.restore();
      case 'history':
        // 回溯箭头保持静止，分针顺时针走满一圈，时针同步从三点走到四点。
        canvas.drawArc(
          const Rect.fromLTWH(3.5, 3.5, 17, 17),
          -2.6,
          5.8,
          false,
          stroke,
        );
        final arrow = Path()
          ..moveTo(2.5, 4)
          ..lineTo(2.5, 9)
          ..lineTo(7.5, 9);
        canvas.drawPath(arrow, stroke);
        final t = Curves.easeInOutCubic.transform(progress);
        const center = Offset(12, 12);
        final minute = progress == 1
            ? -math.pi / 2
            : -math.pi / 2 + 2 * math.pi * t;
        final hour = math.pi / 6 * t;
        Offset tip(double angle, double length) =>
            center + Offset(math.cos(angle), math.sin(angle)) * length;
        canvas.drawLine(center, tip(minute, 6), stroke);
        canvas.drawLine(center, tip(hour, 4.5), stroke);
      case 'sync':
        final top = Path()
          ..moveTo(4, 9)
          ..cubicTo(6, 3, 15, 2.5, 19.5, 8)
          ..moveTo(19.5, 3.5)
          ..lineTo(19.5, 8)
          ..lineTo(15, 8);
        final bottom = Path()
          ..moveTo(20, 15)
          ..cubicTo(18, 21, 9, 21.5, 4.5, 16)
          ..moveTo(4.5, 20.5)
          ..lineTo(4.5, 16)
          ..lineTo(9, 16);
        canvas.drawPath(top, stroke);
        canvas.drawPath(bottom, stroke);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _NavigationGlyphPainter oldDelegate) =>
      id != oldDelegate.id ||
      color != oldDelegate.color ||
      progress != oldDelegate.progress;
}
