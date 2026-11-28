import 'package:material_ui/material_ui.dart';

import '../tokens/konata_palette.dart';

/// 导航语义图形：使用同一圆角、面性和视觉尺寸，未知扩展项保留声明图标。
class KonataNavigationGlyph extends StatelessWidget {
  const KonataNavigationGlyph({
    super.key,
    required this.id,
    required this.fallback,
    required this.color,
    required this.size,
  });

  final String id;
  final IconData fallback;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (id == 'settings') {
      final mark = Image.asset(
        'assets/konata_mark_mono.png',
        package: 'konata_design_system',
        width: size,
        height: size,
        fit: BoxFit.contain,
        opacity: AlwaysStoppedAnimation(color.a),
        excludeFromSemantics: true,
      );
      // 暗色画布反转黑白，保留原透明轮廓和面部识别特征。
      return context.palette.isDark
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
              child: mark,
            )
          : mark;
    }
    if (!const {'library', 'sources', 'history', 'sync'}.contains(id)) {
      return Icon(fallback, size: size, color: color);
    }
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(painter: _NavigationGlyphPainter(id, color)),
    );
  }
}

class _NavigationGlyphPainter extends CustomPainter {
  const _NavigationGlyphPainter(this.id, this.color);

  final String id;
  final Color color;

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
        // 两册蓝光盒和一册斜靠的收藏品。
        canvas.drawRRect(rr(2.0, 3.0, 7.1, 21.0, 1.7), fill);
        canvas.drawRRect(rr(8.8, 3.0, 13.9, 21.0, 1.7), fill);
        canvas.save();
        canvas.translate(17.0, 4.0);
        canvas.rotate(-0.17);
        canvas.drawRRect(rr(-1.7, 0.0, 3.2, 17.0, 1.6), fill);
        canvas.restore();
      case 'sources':
        final folder = Path()
          ..moveTo(2, 8)
          ..quadraticBezierTo(2, 4, 6, 4)
          ..lineTo(10, 4)
          ..quadraticBezierTo(11, 4, 13, 6.5)
          ..lineTo(18, 6.5)
          ..quadraticBezierTo(22, 6.5, 22, 10)
          ..lineTo(22, 17)
          ..quadraticBezierTo(22, 21, 18, 21)
          ..lineTo(6, 21)
          ..quadraticBezierTo(2, 21, 2, 17)
          ..close();
        canvas.drawPath(folder, fill);
      case 'history':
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
        final hands = Path()
          ..moveTo(12, 7)
          ..lineTo(12, 12)
          ..lineTo(15.5, 14);
        canvas.drawPath(hands, stroke);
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
      id != oldDelegate.id || color != oldDelegate.color;
}
