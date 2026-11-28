import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  for (final reduced in [false, true]) {
    testWidgets('扫图页码和悬停标题遵循动效设置：$reduced', (tester) async {
      final root = Directory.systemTemp.createTempSync('konata_scan_motion_');
      addTearDown(() => root.deleteSync(recursive: true));
      final scheduler = ScanThumbnailScheduler(
        photosStorage: PhotosStorage(overrideRoot: root),
      );
      addTearDown(scheduler.dispose);
      var taps = 0;
      var holds = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
              child: Center(
                child: SizedBox(
                  width: 180,
                  child: ScanThumbnailCard(
                    variant: const MediaVariant(
                      id: 'scan-motion',
                      workId: 'w-motion',
                      sourceId: 's-motion',
                      relativePath: 'Scans/01.png',
                      fileName: '01.png',
                      fileSize: 1024,
                      assetKind: AssetKind.scanGallery,
                    ),
                    source: null,
                    scheduler: scheduler,
                    showSeriesSharedBadge: false,
                    pageIndex: 1,
                    onTap: () => taps++,
                    onLongPressInfo: () => holds++,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final card = find.byType(ScanThumbnailCard);
      final frame = find.descendant(
        of: card,
        matching: find.byType(AnimatedContainer),
      );
      final captions = find.descendant(
        of: card,
        matching: find.byType(AnimatedOpacity),
      );
      expect(captions, findsNWidgets(2));
      final bounds = tester.getSize(card);
      final initial = tester.widget<AnimatedContainer>(frame).decoration;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1, 1));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(card));
      await tester.pump();
      final expected = reduced ? Duration.zero : KonataTheme.motionFast;
      expect(tester.widget<AnimatedContainer>(frame).duration, expected);
      expect(
        tester.widget<AnimatedContainer>(frame).decoration,
        isNot(initial),
      );
      for (final caption in tester.widgetList<AnimatedOpacity>(captions)) {
        expect(caption.duration, expected);
      }
      List<double> opacity() => tester
          .widgetList<FadeTransition>(
            find.descendant(
              of: captions,
              matching: find.byType(FadeTransition),
            ),
          )
          .map((w) => w.opacity.value)
          .toList();
      if (reduced) {
        expect(opacity(), [0, 1]);
      } else {
        await tester.pump(const Duration(milliseconds: 40));
        expect(opacity().first, allOf(greaterThan(0), lessThan(.92)));
        expect(opacity().last, allOf(greaterThan(0), lessThan(1)));
      }
      await tester.pump(KonataTheme.motionFast);
      expect(opacity(), [0, 1]);
      expect(tester.getSize(card), bounds);
      await mouse.moveTo(const Offset(1, 1));
      await tester.pumpAndSettle();
      expect(opacity(), [.92, 0]);
      expect(tester.widget<AnimatedContainer>(frame).decoration, initial);
      expect(tester.getSize(card), bounds);
      await tester.tap(card);
      await tester.longPress(card);
      await tester.pumpAndSettle();
      expect(taps, 1);
      expect(holds, 1);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
