import 'dart:ui' as ui;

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
    await tester.pump(const Duration(milliseconds: 240));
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
      final image = tester.widget<Image>(
        find.descendant(of: _target('settings'), matching: find.byType(Image)),
      );
      expect(image.image, isA<AssetImage>());
      final asset = image.image as AssetImage;
      expect(asset.assetName, 'assets/konata_mark_mono.png');
      expect(asset.package, 'konata_design_system');
      expect(tester.takeException(), isNull);
    }
  });
}
