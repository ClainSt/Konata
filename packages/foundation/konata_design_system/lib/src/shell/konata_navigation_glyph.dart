import 'dart:math' as math;
import 'dart:ui' as ui;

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
  static const _duration = Duration(milliseconds: 800);
  static const _animatedIds = {'library', 'sources', 'history', 'settings'};
  late final AnimationController _gesture;
  bool get _reduced => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  @override
  void initState() {
    super.initState();
    _gesture = AnimationController(
      vsync: this,
      duration: _duration,
      value: widget.selected ? 1 : 0,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced) _gesture.value = widget.selected ? 1 : 0;
  }

  @override
  void didUpdateWidget(covariant KonataNavigationGlyph oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 只有当前选中项保持结束态；失选即取消动作并复位。
    if (!widget.selected || _reduced || oldWidget.id != widget.id) {
      _gesture.value = widget.selected ? 1 : 0;
      return;
    }
    if (!oldWidget.selected) {
      if (_animatedIds.contains(widget.id)) {
        _gesture.forward(from: 0);
      } else {
        _gesture.value = 1;
      }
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
      // 专用导航原画已在资产中清理外围星点，静态轮廓不再依赖裁剪遮挡。
      Widget mark({Color? tint}) => Image.asset(
        'assets/konata_navigation_mark.png',
        package: 'konata_design_system',
        width: size,
        height: size,
        fit: BoxFit.contain,
        color: tint,
        colorBlendMode: tint == null ? null : BlendMode.srcIn,
        excludeFromSemantics: true,
      );
      final face = AnimatedBuilder(
        animation: _gesture,
        child: mark(),
        builder: (_, child) => CustomPaint(
          key: const ValueKey('nav_glyph_art_settings'),
          foregroundPainter: _KonataWinkPainter(_gesture.value),
          child: child,
        ),
      );
      // 缩放角色与飞星整体而非单独移动眼睛，保持统一的视觉基线。
      return Opacity(
        opacity: color.a,
        child: Transform.translate(
          offset: Offset(0, -size * .8 / 24),
          child: Transform.scale(
            scale: 20.4 / 24,
            child: Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                if (context.palette.isDark)
                  RepaintBoundary(
                    child: ImageFiltered(
                      imageFilter: ui.ImageFilter.dilate(
                        radiusX: size * 1.35 / 128,
                        radiusY: size * 1.35 / 128,
                      ),
                      child: mark(tint: const Color(0x998B939F)),
                    ),
                  ),
                face,
              ],
            ),
          ),
        ),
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
}

class _KonataWinkPainter extends CustomPainter {
  const _KonataWinkPainter(this.progress);
  final double progress;

  double get closure {
    if (progress <= .12) return 0;
    if (progress < .35) {
      return Curves.easeInOut.transform((progress - .12) / .23);
    }
    return 1;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final close = closure;
    final starTime = ((progress - .33) / .61).clamp(0.0, 1.0);
    if (close == 0 && (starTime == 0 || starTime == 1)) return;
    canvas.save();
    canvas.scale(size.width / 128, size.height / 128);
    if (close > 0) {
      // 角色左眼位于画面右侧；遮住原眼形，保留刘海及另一只眼睛。
      final lid = Path()
        ..moveTo(65.5, 67.7)
        ..lineTo(81.5, 64.8)
        ..lineTo(84.5, 69.1)
        ..lineTo(86.5, 77.0)
        ..lineTo(87.0, 82.8)
        ..quadraticBezierTo(82, 84, 75.4, 83)
        ..quadraticBezierTo(70, 82, 68, 76)
        ..lineTo(65.5, 70)
        ..close();
      canvas.drawPath(
        lid,
        Paint()..color = const Color(0xFFF7F7F7).withValues(alpha: close),
      );
      final lash = Path()
        ..moveTo(82, 67.6)
        ..lineTo(68.8, 74.1)
        ..lineTo(81.2, 80.1);
      canvas.drawPath(
        lash,
        Paint()
          ..color = Colors.black.withValues(alpha: close)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.5
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round,
      );
    }
    if (starTime > 0 && starTime < 1) {
      // 轨迹高度略低于水平跨度的一半，飞星沿浅弧先升后落。
      final travel = starTime;
      final alpha = (math.sin(math.pi * starTime) * 1.55).clamp(0.0, 1.0);
      final radius = 16.0 * math.sin(math.pi * starTime);
      final center = Offset(
        88 + 28 * travel,
        69 - 48 * travel * (1 - travel) - 2 * travel,
      );
      final star = Path();
      for (var i = 0; i < 10; i++) {
        final angle = -math.pi / 2 + i * math.pi / 5 + travel * .38;
        final r = i.isEven ? radius : radius * .46;
        final p = center + Offset(math.cos(angle), math.sin(angle)) * r;
        if (i == 0) {
          star.moveTo(p.dx, p.dy);
        } else {
          star.lineTo(p.dx, p.dy);
        }
      }
      star.close();
      canvas.drawPath(
        star,
        Paint()..color = Colors.white.withValues(alpha: alpha),
      );
      canvas.drawPath(
        star,
        Paint()
          ..color = Colors.black.withValues(alpha: alpha)
          ..strokeWidth = 1.4
          ..style = PaintingStyle.stroke
          ..strokeJoin = StrokeJoin.round,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _KonataWinkPainter oldDelegate) =>
      progress != oldDelegate.progress;
}

class _NavigationGlyphPainter extends CustomPainter {
  const _NavigationGlyphPainter(this.id, this.color, this.progress);

  final String id;
  final Color color;
  final double progress;

  static final RRect _filmFrame = RRect.fromLTRBR(
    2.65,
    2.65,
    21.35,
    21.35,
    const Radius.circular(3.15),
  );
  static final RRect _caseSpine = RRect.fromLTRBR(
    -2.55,
    -18,
    2.55,
    0,
    const Radius.circular(1.65),
  );
  static final Path _playTriangle = Path()
    ..moveTo(-2.65, -4.2)
    ..quadraticBezierTo(-3.1, -4.45, -3.1, -3.65)
    ..lineTo(-3.1, 3.65)
    ..quadraticBezierTo(-3.1, 4.45, -2.35, 4)
    ..lineTo(4, .65)
    ..quadraticBezierTo(5.1, 0, 4, -.65)
    ..close();

  void _paintLibrary(Canvas canvas) {
    const body = Color(0xFFE4E6EC);
    const ink = Color(0xFF292D35);
    final vanish = Curves.easeInOut.transform((progress / .42).clamp(0.0, 1.0));
    final enter = Curves.easeOutCubic.transform(
      ((progress - .24) / .76).clamp(0.0, 1.0),
    );
    canvas.drawRRect(_filmFrame, Paint()..color = body);
    canvas.save();
    canvas.clipRRect(_filmFrame);
    if (vanish < 1) {
      canvas.save();
      canvas.translate(12, 12);
      final scale = 1 - .35 * vanish;
      canvas.scale(scale, scale);
      canvas.drawPath(
        _playTriangle,
        Paint()..color = ink.withValues(alpha: 1 - vanish),
      );
      canvas.restore();
    }
    if (enter > 0) {
      // 整条胶片从右侧横向卷入，上下齿孔同步移动。
      canvas.save();
      canvas.translate(18.7 * (1 - enter), 0);
      for (final y in [2.65, 17.2]) {
        canvas.drawRect(
          Rect.fromLTWH(2.65, y, 18.7, 4.15),
          Paint()..color = ink,
        );
        for (var i = 0; i < 4; i++) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(4.25 + i * 4, y + 1.1, 3, 1.95),
              const Radius.circular(.45),
            ),
            Paint()..color = body,
          );
        }
      }
      canvas.drawRect(
        const Rect.fromLTWH(4.3, 7.8, 15.4, 8.4),
        Paint()..color = const Color(0xFFAFB7C4).withValues(alpha: .24),
      );
      canvas.restore();
    }
    canvas.restore();
    canvas.drawRRect(
      _filmFrame,
      Paint()
        ..color = ink
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.05,
    );
  }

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
    switch (id) {
      case 'library':
        if (color.a < 1) {
          canvas.saveLayer(
            const Rect.fromLTWH(0, 0, 24, 24),
            Paint()..color = Colors.white.withValues(alpha: color.a),
          );
        }
        _paintLibrary(canvas);
        if (color.a < 1) canvas.restore();
      case 'sources':
        // 三册盒体错峰摇摆，选中后保留轻微错落的收藏姿态。
        for (var i = 0; i < 3; i++) {
          final x = [4.55, 11.35, 18.6][i];
          final w = _wave(i * .09);
          canvas.save();
          final pose = Curves.easeInOut.transform(progress);
          canvas.translate(x, 21 - w.abs() * 1.2 - (i == 1 ? .8 * pose : 0));
          canvas.rotate(
            (i == 2 ? -.17 : 0) + w * .20 + [0.08, -.06, -.09][i] * pose,
          );
          canvas.drawRRect(_caseSpine, fill);
          canvas.restore();
        }
      case 'history':
        // 完整圆形表盘去除回溯箭头，时分针在同一圆角轴心连续绘制。
        final dial = Path()..addOval(const Rect.fromLTWH(3.5, 3.5, 17, 17));
        final t = Curves.easeInOutCubic.transform(progress);
        const center = Offset(12, 12);
        final minute = progress == 1
            ? -math.pi / 2
            : -math.pi / 2 + 2 * math.pi * t;
        final hour = math.pi / 6 * t;
        Offset tip(double angle, double length) =>
            center + Offset(math.cos(angle), math.sin(angle)) * length;
        dial
          ..moveTo(tip(minute, 5.5).dx, tip(minute, 5.5).dy)
          ..lineTo(center.dx, center.dy)
          ..lineTo(tip(hour, 4.2).dx, tip(hour, 4.2).dy);
        canvas.drawPath(dial, stroke..strokeWidth = 1.9);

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
