import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/detail_test_fixtures.dart';

Future<Uint8List> _logoPng(Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(const Rect.fromLTWH(36, 24, 48, 16), Paint()..color = color);
  final picture = recorder.endRecording();
  final image = await picture.toImage(120, 64);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  picture.dispose();
  return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
}

void main() {
  for (final dark in [true, false]) {
    testWidgets('透明标题徽标保留角落底色及主题切换身份：$dark', (tester) async {
      final foreground = dark
          ? const Color(0xFF000000)
          : const Color(0xFFFFFFFF);
      final background = dark
          ? const Color(0xFF24252B)
          : const Color(0xFFECEEF3);
      final png = (await tester.runAsync(() => _logoPng(foreground)))!;
      var requests = 0;
      Future<Uint8List> loader(
        String url, {
        int? targetWidth,
        TmdbImageSize? imageSize,
      }) async {
        requests++;
        return png;
      }

      final work = Work(
        id: 'logo-${dark ? 'dark' : 'light'}',
        title: '透明标题测试',
        logoPath: '/transparent-logo-${dark ? 'dark' : 'light'}.png',
      );
      const surfaceKey = ValueKey('logo_test_surface');
      final outline = find.byKey(const ValueKey('detail_title_logo_outline'));
      final raw = find.byKey(const ValueKey('detail_title_logo_image'));
      Widget host(bool themeDark, {bool showLogo = true}) => wrapDetailTestApp(
        dark: themeDark,
        child: Center(
          child: RepaintBoundary(
            key: surfaceKey,
            child: ColoredBox(
              color: background,
              child: SizedBox(
                width: 240,
                height: 128,
                child: DetailStylizedTitleBlock(
                  work: work,
                  imageLoader: loader,
                  isCompactViewport: false,
                  onDarkBackdrop: themeDark,
                  showTitleLogo: showLogo,
                  logoAlignment: Alignment.center,
                  maxLogoWidth: 240,
                  maxLogoHeight: 128,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(host(dark));
      for (var i = 0; i < 30 && outline.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(outline, findsOneWidget);
      await tester.pumpAndSettle();
      final rawElement = tester.element(raw);
      final rect = tester.getRect(raw);
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(surfaceKey),
      );
      final pixels = (await tester.runAsync(() async {
        final image = await boundary.toImage();
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        image.dispose();
        return data;
      }))!;
      int rgbaAt(int x, int y) => pixels.getUint32((y * 240 + x) * 4);
      expect(rgbaAt(6, 6), (background.toARGB32() << 8 | 0xFF) & 0xFFFFFFFF);
      expect(
        rgbaAt(233, 120),
        (background.toARGB32() << 8 | 0xFF) & 0xFFFFFFFF,
      );
      expect(rgbaAt(120, 64), (foreground.toARGB32() << 8 | 0xFF) & 0xFFFFFFFF);
      final beforeRequests = requests;
      await tester.pumpWidget(host(!dark));
      await tester.pumpAndSettle();
      expect(outline, findsNothing);
      expect(tester.element(raw), same(rawElement));
      expect(tester.getRect(raw), rect);
      expect(requests, beforeRequests);
      await tester.pumpWidget(host(!dark, showLogo: false));
      await tester.pumpAndSettle();
      expect(find.text('透明标题测试'), findsOneWidget);
      expect(raw, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
