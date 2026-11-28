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
      Widget mark({Color? tint}) => ClipPath(
        clipper: const _MarkWithoutStars(),
        child: Image.asset(
          'assets/konata_mark_mono.png',
          package: 'konata_design_system',
          width: size,
          height: size,
          fit: BoxFit.contain,
          color: tint,
          colorBlendMode: tint == null ? null : BlendMode.srcIn,
          excludeFromSemantics: true,
        ),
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
      // 原画黑发白脸保持不变；深色主题仅增加细轮廓。
      return Opacity(
        opacity: color.a,
        child: Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            if (context.palette.isDark)
              RepaintBoundary(
                child: ImageFiltered(
                  imageFilter: ui.ImageFilter.dilate(radiusX: .8, radiusY: .8),
                  child: mark(tint: const Color(0xFFDADEE6)),
                ),
              ),
            face,
          ],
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

class _MarkWithoutStars extends CustomClipper<Path> {
  const _MarkWithoutStars();

  @override
  Path getClip(Size size) {
    Path polygon(List<Offset> points) => Path()
      ..addPolygon([
        for (final p in points)
          Offset(p.dx * size.width / 128, p.dy * size.height / 128),
      ], true);
    final left = polygon(const [
      Offset(8, 12),
      Offset(22, 12),
      Offset(26, 17),
      Offset(26, 21),
      Offset(24, 24),
      Offset(20, 27),
      Offset(16, 30),
      Offset(10, 30),
      Offset(8, 25),
    ]);
    final right = polygon(const [
      Offset(97, 0),
      Offset(128, 0),
      Offset(128, 35),
      Offset(113, 34),
      Offset(110, 31),
      Offset(108, 28),
      Offset(106, 25),
      Offset(104, 23),
      Offset(102, 21),
      Offset(99, 18),
      Offset(97, 16),
    ]);
    return Path.combine(
      PathOperation.difference,
      Path()..addRect(Offset.zero & size),
      Path.combine(PathOperation.union, left, right),
    );
  }

  @override
  bool shouldReclip(covariant _MarkWithoutStars oldClipper) => false;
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
        ..lineTo(84.3, 78.0)
        ..quadraticBezierTo(80, 83, 75.4, 83)
        ..quadraticBezierTo(70, 82, 68, 76)
        ..lineTo(65.5, 70)
        ..close();
      canvas.drawPath(
        lid,
        Paint()..color = Colors.white.withValues(alpha: close),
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
      // 从眼角向外上方弹出，先长大，再收小淡出，不占用布局空间。
      final travel = Curves.easeOutCubic.transform(starTime);
      final alpha = (math.sin(math.pi * starTime) * 1.55).clamp(0.0, 1.0);
      final radius = 8.2 * math.sin(math.pi * starTime);
      final center = Offset(88 + 30 * travel, 70 - 25 * travel);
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

  // 固定夹层轮廓和前片；透明度只在合成后的单一形状上应用一次。
  static final Path _folderFront = Path()
    ..moveTo(4.5, 10.8)
    ..lineTo(19.5, 10.8)
    ..quadraticBezierTo(21.7, 10.8, 21.3, 13)
    ..lineTo(20.1, 19)
    ..quadraticBezierTo(19.8, 21, 17.8, 21)
    ..lineTo(6.2, 21)
    ..quadraticBezierTo(4.2, 21, 3.9, 19)
    ..lineTo(2.7, 13)
    ..quadraticBezierTo(2.3, 10.8, 4.5, 10.8)
    ..close();

  static final Path _folderBack = Path.combine(
    PathOperation.difference,
    Path()
      ..moveTo(3.1, 12.2)
      ..lineTo(3.1, 7.1)
      ..quadraticBezierTo(3.1, 4.7, 5.5, 4.7)
      ..lineTo(9.4, 4.7)
      ..quadraticBezierTo(10.1, 4.7, 10.6, 5.2)
      ..lineTo(12.6, 7.3)
      ..lineTo(18.8, 7.3)
      ..quadraticBezierTo(21.1, 7.3, 21.1, 9.6)
      ..lineTo(21.1, 12.2)
      ..close(),
    Path()
      ..moveTo(4.8, 12.3)
      ..lineTo(4.8, 7.1)
      ..quadraticBezierTo(4.8, 6.4, 5.5, 6.4)
      ..lineTo(9.3, 6.4)
      ..lineTo(11.9, 9)
      ..lineTo(18.8, 9)
      ..quadraticBezierTo(19.4, 9, 19.4, 9.6)
      ..lineTo(19.4, 12.3)
      ..close(),
  );

  static final Path _folderClosed = Path.combine(
    PathOperation.union,
    _folderBack,
    _folderFront,
  );

  static final Path _folderOpening = Path()
    ..addRect(const Rect.fromLTRB(0, 0, 24, 11));

  Path _folderShape() {
    // 纸片先从上方弹出，再落到已插入的稳定位置，失选后才完全收纳。
    final top = progress < .5
        ? 11.9 - 9.1 * Curves.easeOutCubic.transform(progress * 2)
        : 2.8 + 4.8 * Curves.easeInOut.transform((progress - .5) * 2);
    if (top >= 10.8) return _folderClosed;
    final rect = Rect.fromLTWH(8.6, top, 8.8, 10.4);
    final paper = Path()
      ..addRRect(RRect.fromRectAndRadius(rect, const Radius.circular(1.2)));
    final paperHole = Path()
      ..addRRect(
        RRect.fromRectAndRadius(rect.deflate(1.4), const Radius.circular(.3)),
      );
    final outline = Path.combine(PathOperation.difference, paper, paperHole);
    final ruledLine = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(10.9, top + 3.2, 4.2, 1.25),
          const Radius.circular(.625),
        ),
      );
    final visiblePaper = Path.combine(
      PathOperation.intersect,
      Path.combine(PathOperation.union, outline, ruledLine),
      _folderOpening,
    );
    // 纸片遮住后夹层，但始终由实心前片遮住纸片下半部。
    final rear = Path.combine(PathOperation.difference, _folderBack, paper);
    return Path.combine(
      PathOperation.union,
      Path.combine(PathOperation.union, rear, visiblePaper),
      _folderFront,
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
    RRect rr(double l, double t, double r, double b, double radius) =>
        RRect.fromRectAndRadius(
          Rect.fromLTRB(l, t, r, b),
          Radius.circular(radius),
        );
    switch (id) {
      case 'library':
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
          canvas.drawRRect(rr(-2.55, -18, 2.55, 0, 1.65), fill);
          canvas.restore();
        }
      case 'sources':
        canvas.drawPath(_folderShape(), fill);
      case 'history':
        // 圆弧和回溯箭头相连，时分针通过同一圆角轴心连续绘制。
        final dial = Path()
          ..moveTo(1.3, 7.6)
          ..lineTo(3.5, 12)
          ..arcTo(const Rect.fromLTWH(3.5, 3.5, 17, 17), math.pi, 5.35, false)
          ..moveTo(3.5, 12)
          ..lineTo(6.0, 8.0);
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
