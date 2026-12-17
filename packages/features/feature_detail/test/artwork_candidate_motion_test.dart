import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _work = Work(id: 'artwork-motion', title: '候选图片测试', bangumiPosterPath: '/motion-poster.png');

Widget _host(Widget child, bool reduced) => wrapDetailTestApp(
  child: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
      child: Center(child: child),
    ),
  ),
);

void main() {
  testWidgets('双倍字号的长时间码和已选标记在窄抽帧卡片中互不遮挡', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final sample = VideoFrameSample(
      timestampSeconds: 3912,
      imageBytes: kMinimalValidPngBytes,
      score: 1,
      width: 1440,
      height: 1080,
    );
    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 240,
          height: 135,
          child: VideoFrameCandidateTile(sample: sample, selected: true, onTap: () {}),
        ),
        false,
      ),
    );
    await tester.pumpAndSettle();
    final bounds = tester.getRect(find.byType(VideoFrameCandidateTile));
    final labels = ['视频抽帧', sample.formattedTimestamp, '已选', '1440×1080'];
    final badges = <Rect>[];
    for (final text in labels) {
      final rect = tester.getRect(find.text(text));
      expect(rect.intersect(bounds), rect, reason: '$text 超出卡片');
      expect(badges.any(rect.overlaps), isFalse, reason: '$text 与其他角标重叠');
      badges.add(rect);
    }
    expect(tester.widget<Image>(find.byType(Image)).fit, BoxFit.contain);
    expect(tester.takeException(), isNull);
  });

  for (final reduced in [false, true]) {
    testWidgets('抽帧候选选中不改变图片大小（减弱动效：$reduced）', (tester) async {
      var selected = false;
      final sample = VideoFrameSample(
        timestampSeconds: 15,
        imageBytes: kMinimalValidPngBytes,
        score: 1,
        width: 1,
        height: 1,
      );
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) => SizedBox(
              width: 240,
              height: 135,
              child: VideoFrameCandidateTile(
                sample: sample,
                selected: selected,
                onTap: () => setState(() => selected = !selected),
              ),
            ),
          ),
          reduced,
        ),
      );
      await tester.pumpAndSettle();
      final tile = find.byType(VideoFrameCandidateTile);
      final surface = find.descendant(of: tile, matching: find.byType(AnimatedContainer));
      final image = find.descendant(of: tile, matching: find.byType(Image));
      final bounds = tester.getRect(image);
      await tester.tap(tile);
      await tester.pump();
      final animation = tester.widget<AnimatedContainer>(surface);
      expect(animation.duration, reduced ? Duration.zero : KonataTheme.motionFast);
      expect(selected, isTrue);
      await tester.pumpAndSettle();
      expect(tester.getRect(image), bounds);
      expect(find.text('已选'), findsOneWidget);
      final border = ((animation.foregroundDecoration ?? animation.decoration) as BoxDecoration).border! as Border;
      expect(border.top.width, 2.2);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(tester.getRect(image), bounds);
      expect(selected, isFalse);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
    });
  }
  group('真实作品候选海报', () {
    late WorkDetailController controller;
    setUp(() async {
      final harness = await DetailTestHarness.create();
      await harness.repository.upsertWork(_work);
      controller = harness.createController(const WorkId.trusted('artwork-motion'));
      expect(await controller.load(), isNotNull);
    });
    for (final reduced in [false, true]) {
      testWidgets('选择保留候选图片几何（减弱动效：$reduced）', (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          _host(
            WorkArtworkPickerDialog(
              controller: controller,
              work: _work,
              imageLoader: createStubImageLoader(),
              kind: WorkArtworkKind.poster,
            ),
            reduced,
          ),
        );
        await tester.pumpAndSettle();
        final image = find.byKey(const ValueKey('tile_/motion-poster.png_0'));
        expect(image, findsOneWidget);
        final surface = find.ancestor(of: image, matching: find.byType(AnimatedContainer)).first;
        final bounds = tester.getRect(image);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(1, 1));
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(image));
        await tester.pumpAndSettle();
        expect(tester.widget<AnimatedContainer>(surface).duration, reduced ? Duration.zero : KonataTheme.motionFast);
        await tester.tap(image);
        await tester.pumpAndSettle();
        expect(tester.getRect(image), bounds);
        final animation = tester.widget<AnimatedContainer>(surface);
        final border = ((animation.foregroundDecoration ?? animation.decoration) as BoxDecoration).border! as Border;
        expect(border.top.width, 2.2);
        expect(tester.binding.transientCallbackCount, 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  });
}
