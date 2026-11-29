import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

Finder _target(String id) => find.byKey(ValueKey('capsule_nav_$id'));
final _selection = find.byKey(const ValueKey('capsule_nav_selection'));

Widget _host({
  required int index,
  required bool vertical,
  required bool reduce,
  required ValueChanged<int> onSelected,
  bool light = false,
}) => MaterialApp(
  theme: light ? KonataTheme.lightTheme() : KonataTheme.darkTheme(),
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
      child: Center(
        child: CapsuleNavigation(
          vertical: vertical,
          selectedIndex: index,
          onSelected: onSelected,
        ),
      ),
    ),
  ),
);

void main() {
  for (final vertical in [false, true]) {
    testWidgets('选中图形定格，失选立即复位，快速切换无残留：$vertical', (tester) async {
      Future<void> show(int index, {bool reduce = false, bool light = false}) =>
          tester.pumpWidget(
            _host(
              index: index,
              vertical: vertical,
              reduce: reduce,
              light: light,
              onSelected: (_) {},
            ),
          );
      const ids = ['library', 'sources', 'history', 'settings'];
      Finder art(String id) => find.byKey(ValueKey('nav_glyph_art_$id'));
      double progress(String id) {
        final builder = find
            .ancestor(of: art(id), matching: find.byType(AnimatedBuilder))
            .first;
        return (tester.widget<AnimatedBuilder>(builder).animation
                as Animation<double>)
            .value;
      }

      Future<List<int>> shape(String id) async {
        final widget = tester.widget<CustomPaint>(art(id));
        final painter = widget.painter ?? widget.foregroundPainter!;
        return (await tester.runAsync(() async {
          final recorder = ui.PictureRecorder();
          painter.paint(Canvas(recorder), const Size(128, 128));
          final picture = recorder.endRecording();
          final image = await picture.toImage(128, 128);
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          final mask = [
            for (var i = 0; i < bytes.lengthInBytes; i += 4) bytes.getUint32(i),
          ];
          image.dispose();
          picture.dispose();
          return mask;
        }))!;
      }

      await show(3);
      await tester.pumpAndSettle();
      expect(ids.map(progress), [0, 0, 0, 1]);
      for (var i = 0; i < ids.length; i++) {
        final id = ids[i];
        final idle = await shape(id);
        await show(i);
        await tester.pump(const Duration(milliseconds: 400));
        expect(progress(id), closeTo(.5, .02));
        await tester.pumpAndSettle();
        final held = await shape(id);
        expect(held, isNot(equals(idle)), reason: '选中图形须有独立结束态 $id');
        expect(progress(id), 1);
        await tester.pump(const Duration(seconds: 2));
        expect(await shape(id), held);
        expect(tester.binding.transientCallbackCount, 0);
        await show(i, light: true);
        await tester.pumpAndSettle();
        expect(progress(id), 1);
        await show((i + 1) % 4, light: true);
        await tester.pumpAndSettle();
        expect(progress(id), 0);
        await show((i + 1) % 4);
        await tester.pumpAndSettle();
        expect(await shape(id), idle);
        // 下一轮先切到其他项，确保测试真实的进入动作。
        await show((i + 2) % 4);
        await tester.pumpAndSettle();
      }
      await show(3);
      await tester.pump(const Duration(milliseconds: 400));
      await show(1);
      expect(progress('settings'), 0);
      await tester.pump(const Duration(milliseconds: 100));
      await show(2, reduce: true);
      await tester.pumpAndSettle();
      expect(ids.map(progress), [0, 0, 1, 0]);
      await show(3, reduce: true);
      await tester.pumpAndSettle();
      expect(ids.map(progress), [0, 0, 0, 1]);
      await show(3);
      await tester.pumpAndSettle();
      expect(progress('settings'), 1);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('角色左眼眨动与星星飞出只执行一次，装饰星不常驻', (tester) async {
    final art = find.byKey(const ValueKey('nav_glyph_art_settings'));
    Future<void> show(int index, {bool reduce = false}) => tester.pumpWidget(
      _host(index: index, vertical: false, reduce: reduce, onSelected: (_) {}),
    );
    Future<List<int>> pixels() async {
      final painter = tester.widget<CustomPaint>(art).foregroundPainter!;
      return (await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        painter.paint(Canvas(recorder), const Size(128, 128));
        final picture = recorder.endRecording();
        final image = await picture.toImage(128, 128);
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        int alpha(int x, int y) => data.getUint8((y * 128 + x) * 4 + 3);
        final result = [
          alpha(69, 74),
          alpha(44, 81),
          alpha(96, 59),
          alpha(82, 68),
          alpha(81, 80),
          alpha(85, 81),
          data.getUint8((81 * 128 + 85) * 4),
          alpha(85, 82),
          data.getUint8((82 * 128 + 85) * 4),
        ];
        image.dispose();
        picture.dispose();
        return result;
      }))!;
    }

    await show(0);
    await tester.pumpAndSettle();
    final asset = await tester.runAsync(() async {
      final bytes = await rootBundle.load(
        'packages/konata_design_system/assets/konata_navigation_mark.png',
      );
      final codec = await ui.instantiateImageCodec(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
      final image = (await codec.getNextFrame()).image;
      final data = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      final rgba = [
        for (var i = 0; i < data.lengthInBytes; i++) data.getUint8(i),
      ];
      image.dispose();
      codec.dispose();
      return rgba;
    });
    int alpha(int x, int y) => asset![(y * 128 + x) * 4 + 3];
    int red(int x, int y) => asset![(y * 128 + x) * 4];
    for (final star in const [
      Offset(17, 21),
      Offset(107, 15),
      Offset(114, 26),
    ]) {
      expect(alpha(star.dx.toInt(), star.dy.toInt()), 0);
    }
    for (var y = 8; y <= 33; y++) {
      for (var x = 0; x < 128; x++) {
        if (x <= 27 || x >= 97) {
          expect(
            alpha(x, y) == 0 || red(x, y) <= 65,
            isTrue,
            reason: '外围星点残留 $x,$y',
          );
        }
      }
    }
    for (final detail in const [
      Offset(64, 25),
      Offset(77, 91),
      Offset(83, 31),
    ]) {
      expect(alpha(detail.dx.toInt(), detail.dy.toInt()), greaterThan(180));
    }
    expect(red(83, 31), greaterThan(180), reason: '头发内部原有星形保持');
    expect(
      find.descendant(of: art, matching: find.byType(ClipPath)),
      findsNothing,
    );
    expect(await pixels(), everyElement(0));
    await show(3);
    await tester.pump(const Duration(milliseconds: 400));
    final peak = await pixels();
    expect(peak[0], greaterThan(200));
    expect(peak[1], 0, reason: '角色右眼保持原状');
    expect(peak[2], greaterThan(100), reason: '弹出的星星');
    expect(peak[3], greaterThan(200));
    expect(peak[4], greaterThan(200));
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pumpAndSettle();
    final held = await pixels();
    expect(held[0], greaterThan(200));
    expect(held[1], 0);
    expect(held[2], 0, reason: '飞星消失，左眼保持闭合');
    expect(held[3], greaterThan(200));
    expect(held[4], greaterThan(200));
    expect(
      held.sublist(5),
      everyElement(greaterThan(220)),
      reason: '原眼右侧残点完全被面部填色覆盖',
    );
    expect(tester.binding.transientCallbackCount, 0);
    await show(0);
    expect(await pixels(), everyElement(0));
    await tester.pumpAndSettle();
    await show(3, reduce: true);
    await tester.pumpAndSettle();
    expect(await pixels(), held);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('飞星在图标边界内先上升后下落且峰值足够大', (tester) async {
    Future<void> show(int index) => tester.pumpWidget(
      _host(index: index, vertical: false, reduce: false, onSelected: (_) {}),
    );
    Future<Rect> starBounds() async {
      final art = find.byKey(const ValueKey('nav_glyph_art_settings'));
      final painter = tester.widget<CustomPaint>(art).foregroundPainter!;
      return (await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        painter.paint(Canvas(recorder), const Size(128, 128));
        final picture = recorder.endRecording();
        final image = await picture.toImage(128, 128);
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        var left = 128, top = 128, right = 0, bottom = 0;
        for (var y = 0; y < 128; y++) {
          for (var x = 88; x < 128; x++) {
            if (data.getUint8((y * 128 + x) * 4 + 3) < 100) continue;
            if (x < left) left = x;
            if (y < top) top = y;
            if (x > right) right = x;
            if (y > bottom) bottom = y;
          }
        }
        image.dispose();
        picture.dispose();
        return Rect.fromLTRB(
          left.toDouble(),
          top.toDouble(),
          right + 1.0,
          bottom + 1.0,
        );
      }))!;
    }

    await show(0);
    await tester.pumpAndSettle();
    await show(3);
    await tester.pump(const Duration(milliseconds: 328));
    final rising = await starBounds();
    await tester.pump(const Duration(milliseconds: 180));
    final apex = await starBounds();
    await tester.pump(const Duration(milliseconds: 180));
    final falling = await starBounds();
    for (final bounds in [rising, apex, falling]) {
      expect(bounds.isEmpty, isFalse);
      expect(bounds.right, lessThan(128));
      expect(bounds.top, greaterThan(0));
    }
    expect(apex.center.dy, lessThan(rising.center.dy - 5));
    expect(falling.center.dy, greaterThan(apex.center.dy + 5));
    expect(falling.center.dx, greaterThan(rising.center.dx));
    expect(apex.center.dy, inInclusiveRange(53, 61), reason: '浅弧峰值不得高于半圆');
    expect(apex.width, greaterThanOrEqualTo(25));
    expect(apex.height, greaterThanOrEqualTo(25));
    await tester.pumpAndSettle();
    expect((await starBounds()).isEmpty, isTrue);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('泉此方明暗主题都保留原画的深色头发和明亮脸部', (tester) async {
    for (final light in [false, true]) {
      const boundaryKey = ValueKey('mark_visual_boundary');
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundaryKey,
          child: _host(
            index: 3,
            vertical: false,
            reduce: true,
            onSelected: (_) {},
            light: light,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final art = find.byKey(const ValueKey('nav_glyph_art_settings'));
      await tester.runAsync(
        () => precacheImage(
          const AssetImage(
            'assets/konata_navigation_mark.png',
            package: 'konata_design_system',
          ),
          tester.element(art),
        ),
      );
      await tester.pumpAndSettle();
      final bounds = tester.getRect(art);
      final origin = tester.getTopLeft(find.byKey(boundaryKey));
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(boundaryKey),
      );
      final colors = await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 4);
        final bytes = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        int gray(double x, double y) {
          final px = ((bounds.left - origin.dx + bounds.width * x) * 4).round();
          final py = ((bounds.top - origin.dy + bounds.height * y) * 4).round();
          return bytes.getUint8((py * image.width + px) * 4);
        }

        final values = [gray(.5, .20), gray(.60, .71)];
        image.dispose();
        return values;
      });
      expect(colors, isNotNull);
      expect(colors![0], lessThan(90), reason: '头发保留黑色，不得反相');
      expect(colors[1], greaterThan(190), reason: '脸部保留白色');
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('胶片横向卷入，原版三盒定格并复位', (tester) async {
    Future<void> show(int index, {bool light = false}) => tester.pumpWidget(
      _host(
        index: index,
        vertical: false,
        reduce: false,
        onSelected: (_) {},
        light: light,
      ),
    );
    Future<List<int>> samples(
      String id,
      List<Offset> points, {
      bool alpha = false,
    }) async {
      final painter = tester
          .widget<CustomPaint>(find.byKey(ValueKey('nav_glyph_art_$id')))
          .painter!;
      return (await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        painter.paint(Canvas(recorder), const Size(240, 240));
        final picture = recorder.endRecording();
        final image = await picture.toImage(240, 240);
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        final result = [
          for (final point in points)
            data.getUint8(
              (point.dy.toInt() * 240 + point.dx.toInt()) * 4 + (alpha ? 3 : 0),
            ),
        ];
        image.dispose();
        picture.dispose();
        return result;
      }))!;
    }

    const film = [
      Offset(120, 120),
      Offset(60, 35),
      Offset(180, 35),
      Offset(60, 177),
      Offset(180, 177),
    ];
    const boxes = [
      Offset(45, 130),
      Offset(113, 130),
      Offset(170, 90),
      Offset(198, 190),
      Offset(65, 180),
    ];
    for (final light in [false, true]) {
      await show(1, light: light);
      await tester.pumpAndSettle();
      final idle = await samples('library', film);
      expect(idle[0], lessThan(100), reason: '常态播放三角存在');
      expect(idle.sublist(1), everyElement(greaterThan(150)));
      await show(0, light: light);
      await tester.pump(const Duration(milliseconds: 320));
      final moving = await samples('library', film);
      expect(moving[1], greaterThan(moving[2]), reason: '右侧胶片先进入');
      expect(moving[3], greaterThan(moving[4]), reason: '上下齿孔同向卷入');
      await tester.pumpAndSettle();
      final held = await samples('library', film);
      expect(held[0], greaterThan(150), reason: '三角在选中后消失');
      expect(held.sublist(1), everyElement(lessThan(100)));
      await tester.pump(const Duration(seconds: 2));
      expect(await samples('library', film), held);
      await show(2, light: light);
      await tester.pumpAndSettle();
      final sourceIdle = await samples('sources', boxes, alpha: true);
      await show(1, light: light);
      await tester.pump(const Duration(milliseconds: 250));
      final sourceMoving = await samples('sources', boxes, alpha: true);
      expect(sourceMoving, isNot(equals(sourceIdle)));
      await tester.pumpAndSettle();
      final sourceHeld = await samples('sources', boxes, alpha: true);
      expect(sourceHeld, isNot(equals(sourceIdle)));
      await tester.pump(const Duration(seconds: 2));
      expect(await samples('sources', boxes, alpha: true), sourceHeld);
      await show(2, light: light);
      await tester.pumpAndSettle();
      expect(await samples('sources', boxes, alpha: true), sourceIdle);
      expect(await samples('library', film), idle);
      expect(tester.binding.transientCallbackCount, 0);
    }
  });

  testWidgets('播放记录分针走满一圈，时针从三点走到四点', (tester) async {
    Future<void> show(int index, {bool reduce = false}) => tester.pumpWidget(
      _host(index: index, vertical: false, reduce: reduce, onSelected: (_) {}),
    );
    final art = find.byKey(const ValueKey('nav_glyph_art_history'));
    Future<List<int>> pixels() async {
      final painter = tester.widget<CustomPaint>(art).painter!;
      final result = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        painter.paint(Canvas(recorder), const Size(240, 240));
        final picture = recorder.endRecording();
        final image = await picture.toImage(240, 240);
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        image.dispose();
        picture.dispose();
        int alpha(int x, int y) => data.getUint8((y * 240 + x) * 4 + 3);
        return [
          alpha(120, 62),
          alpha(160, 120),
          alpha(120, 178),
          alpha(78, 120),
          alpha(154, 140),
          alpha(120, 35),
          alpha(120, 120),
          alpha(35, 120),
          alpha(205, 120),
          alpha(120, 205),
          alpha(13, 76),
        ];
      });
      return result!;
    }

    await show(0);
    await tester.pumpAndSettle();
    await show(2);
    final start = await pixels();
    expect(start[0], greaterThan(100));
    expect(start[1], greaterThan(100));
    expect(start[4], 0);
    expect(start[6], start[0], reason: '指针轴心不能重复叠加透明度');
    expect(start[0], start[5], reason: '表盘与指针保持一致颜色');
    expect(start.sublist(5, 10), everyElement(greaterThan(100)));
    expect(start[10], 0, reason: '圆形表盘外不得残留箭头');
    await tester.pump(const Duration(milliseconds: 400));
    final middle = await pixels();
    expect(middle[2], greaterThan(100));
    expect(middle[0], 0);
    expect(middle[5], greaterThan(100));
    await tester.pumpAndSettle();
    final end = await pixels();
    expect(end[0], greaterThan(100));
    expect(end[4], greaterThan(100));
    expect(end[1], 0);
    expect(end[5], greaterThan(100));
    await show(0, reduce: true);
    expect(await pixels(), start, reason: '失选恢复三点整');
    await show(2, reduce: true);
    expect(await pixels(), end);
    await tester.pumpAndSettle();
    expect(tester.binding.transientCallbackCount, 0);
  });

  for (final vertical in [false, true]) {
    testWidgets('四个主导航使用独立图形动效且触控槽稳定：$vertical', (tester) async {
      Future<void> show(int index, {bool reduce = false}) => tester.pumpWidget(
        _host(
          index: index,
          vertical: vertical,
          reduce: reduce,
          onSelected: (_) {},
        ),
      );
      await show(3);
      await tester.pumpAndSettle();
      final ids = ['library', 'sources', 'history', 'settings'];
      final slots = [for (final id in ids) tester.getRect(_target(id))];
      for (var i = 0; i < ids.length; i++) {
        final art = find.byKey(ValueKey('nav_glyph_art_${ids[i]}'));
        await show(i);
        await tester.pump(const Duration(milliseconds: 300));
        expect(art, findsOneWidget);
        expect(
          tester.getSize(art).width,
          greaterThanOrEqualTo(vertical ? 34 : 30),
        );
        final moving = tester.widget<CustomPaint>(art);
        final painter = moving.painter ?? moving.foregroundPainter!;
        await tester.pump(const Duration(milliseconds: 100));
        final changed = tester.widget<CustomPaint>(art);
        expect(
          (changed.painter ?? changed.foregroundPainter!).shouldRepaint(
            painter,
          ),
          isTrue,
        );
        await tester.pumpAndSettle();
        final idle = tester.widget<CustomPaint>(art);
        final idlePainter = idle.painter ?? idle.foregroundPainter!;
        await tester.pump(const Duration(milliseconds: 100));
        final later = tester.widget<CustomPaint>(art);
        expect(
          (later.painter ?? later.foregroundPainter!).shouldRepaint(
            idlePainter,
          ),
          isFalse,
        );
        expect([for (final id in ids) tester.getRect(_target(id))], slots);
        expect(tester.binding.transientCallbackCount, 0);
      }
      await show(1);
      await tester.pump(const Duration(milliseconds: 80));
      await show(1, reduce: true);
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
      expect(
        tester.getCenter(_selection),
        tester.getCenter(_target('sources')),
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final vertical in [false, true]) {
    testWidgets('导航选中背景只改变绘制位置而不更新布局槽：$vertical', (tester) async {
      Future<void> show(int next) => tester.pumpWidget(
        _host(
          index: next,
          vertical: vertical,
          reduce: false,
          onSelected: (_) {},
        ),
      );
      await show(0);
      await tester.pumpAndSettle();
      final slot = find
          .ancestor(of: _selection, matching: find.byType(Positioned))
          .first;
      final start = tester.getCenter(_selection);
      final target = tester.getCenter(_target('settings'));
      final before = tester.widget<Positioned>(slot);
      await show(3);
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 8));
        final now = tester.widget<Positioned>(slot);
        expect(
          [now.left, now.top, now.width, now.height],
          [before.left, before.top, before.width, before.height],
        );
      }
      expect(tester.getCenter(_selection), isNot(start));
      expect(tester.getCenter(_selection), isNot(target));
      await tester.pumpAndSettle();
      expect(tester.getCenter(_selection), target);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
    });
  }

  for (final vertical in [false, true]) {
    testWidgets('滑动选中背景、快速反向连续且热区不移动：$vertical', (tester) async {
      var index = 0;
      Future<void> show(int next, {bool reduce = false}) async {
        await tester.pumpWidget(
          _host(
            index: next,
            vertical: vertical,
            reduce: reduce,
            onSelected: (value) => index = value,
          ),
        );
      }

      await show(0);
      await tester.pumpAndSettle();
      final initial = tester.getCenter(_selection);
      final end = tester.getCenter(_target('settings'));
      final original = tester.getRect(_target('history'));
      expect(
        tester.getSize(_target('library')).shortestSide,
        greaterThanOrEqualTo(48),
      );
      await tester.tap(_target('settings'));
      expect(index, 3);
      await show(index);
      expect(tester.getCenter(_selection), initial);
      await tester.pump(const Duration(milliseconds: 70));
      final middle = tester.getCenter(_selection);
      expect(middle, isNot(initial));
      expect(middle, isNot(end));
      await show(0);
      expect(tester.getCenter(_selection), middle);
      await tester.pumpAndSettle();
      expect(tester.getCenter(_selection), initial);
      expect(tester.getRect(_target('history')), original);
      await show(3);
      await tester.pump(const Duration(milliseconds: 40));
      await show(3, reduce: true);
      expect(tester.getCenter(_selection), end);
      await show(1, reduce: true);
      expect(
        tester.getCenter(_selection),
        tester.getCenter(_target('sources')),
      );
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('设置导航使用原画黑白资源，亮暗主题保留相同资源', (tester) async {
    for (final light in [false, true]) {
      await tester.pumpWidget(
        _host(
          index: 3,
          vertical: false,
          reduce: true,
          onSelected: (_) {},
          light: light,
        ),
      );
      await tester.pumpAndSettle();
      final images = tester.widgetList<Image>(
        find.descendant(of: _target('settings'), matching: find.byType(Image)),
      );
      expect(images, hasLength(light ? 1 : 2));
      for (final image in images) {
        expect(image.image, isA<AssetImage>());
        final asset = image.image as AssetImage;
        expect(asset.assetName, 'assets/konata_navigation_mark.png');
        expect(asset.package, 'konata_design_system');
      }
      expect(tester.takeException(), isNull);
    }
  });
}
