import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:feature_detail/src/ui/wide_hero_scroll_controller.dart';
import 'package:feature_detail/src/ui/work_detail_stage_layouts.dart';
import 'package:feature_detail/src/ui/work_detail_sub_views.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _a = '/wide-owned-material-a.png';
const _b = '/wide-owned-material-b.png';
const _invalid = '/wide-owned-material-error.png';
const _capture = Key('wide_owned_material_raster');
const _play = Key('detail_primary_play_button');
const _drawerScrim = ValueKey<String>('detail_wide_drawer_scrim');
const _plane = ValueKey<String>('detail_wide_backdrop_stage');
const _ratio = 1.25;
const _imageSize = Size(1024, 768);

final class _Raster {
  const _Raster(this.bytes, this.width, this.height, this.origin);
  final ByteData bytes;
  final int width;
  final int height;
  final Offset origin;

  Color at(Offset point) {
    final local = point - origin;
    final x = (local.dx * _ratio).floor();
    final y = (local.dy * _ratio).floor();
    expect(x, inInclusiveRange(0, width - 1));
    expect(y, inInclusiveRange(0, height - 1));
    final i = 4 * (y * width + x);
    return Color.fromARGB(
      bytes.getUint8(i + 3),
      bytes.getUint8(i),
      bytes.getUint8(i + 1),
      bytes.getUint8(i + 2),
    );
  }
}

Future<Uint8List> _texture({
  required Size stage,
  required Rect pill,
  required bool second,
}) async {
  final fit = applyBoxFit(BoxFit.cover, _imageSize, stage);
  final crop = Alignment.center.inscribe(
    fit.source,
    Offset.zero & _imageSize,
  );
  final dst = Alignment.center.inscribe(fit.destination, Offset.zero & stage);
  double texelY(double y) => crop.top + (y - dst.top) * crop.height / dst.height;
  final top = texelY(pill.top + 3.7);
  final bottom = texelY(pill.bottom - 3.7);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final dark = second ? const Color(0xFF18334D) : const Color(0xFF20354D);
  final light = second ? const Color(0xFF664721) : const Color(0xFF315E3B);
  for (var y = 0; y < _imageSize.height; y += 4) {
    canvas.drawRect(
      Rect.fromLTWH(0, y.toDouble(), _imageSize.width, 4),
      Paint()..color = y % 8 == 0 ? dark : light,
    );
  }
  // 原样采样与朝胶囊内侧偏移，会落在这两条独立的亮色界线的不同侧。
  canvas.drawRect(
    Rect.fromLTWH(0, top, _imageSize.width, 7),
    Paint()
      ..color = second ? const Color(0xFF1437F7) : const Color(0xFFF7291A),
  );
  canvas.drawRect(
    Rect.fromLTWH(0, bottom - 7, _imageSize.width, 7),
    Paint()
      ..color = second ? const Color(0xFFF5CB15) : const Color(0xFF19F832),
  );
  canvas.drawRect(
    const Rect.fromLTWH(920, 120, 70, 260),
    Paint()..color = const Color(0xFF9B42D8),
  );
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(
      _imageSize.width.toInt(),
      _imageSize.height.toInt(),
    );
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() ready,
  String reason,
) async {
  for (var i = 0; i < 40; i++) {
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue, reason: reason);
}

bool _originalFill(Color c) => c.r > 0.88 && c.g > 0.88 && c.b > 0.88;

double _distance(Color a, Color b) =>
    (a.r - b.r).abs() + (a.g - b.g).abs() + (a.b - b.b).abs();

void main() {
  testWidgets('真实宽详情主按钮仅在同代原图和两层暗幕稳定时画局部材质', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    tester.view.devicePixelRatio = _ratio;
    tester.view.physicalSize = const Size(1400, 875);
    addTearDown(tester.view.reset);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final program = (await tester.runAsync(
      () => ui.FragmentProgram.fromAsset(
        'shaders/detail_owned_canvas_composition.frag',
      ),
    ))!;
    final wide = WideHeroScrollController();
    final tailHeight = ValueNotifier<double>(620);
    final tail = ValueListenableBuilder<double>(
      valueListenable: tailHeight,
      builder: (_, height, _) => SizedBox(height: height),
    );
    final epochs = <DetailWideArtworkSceneEpoch?>[];
    final requested = <String>[];
    final pendingB = Completer<Uint8List>();
    Uint8List? bytesA;
    Uint8List? bytesB;
    var clicks = 0;

    Future<Uint8List> loader(
      String url, {
      int? targetWidth,
      TmdbImageSize? imageSize,
    }) async {
      if (imageSize == TmdbImageSize.w780) return bytesA!;
      requested.add(url);
      return switch (url) {
        _a => bytesA!,
        _b => await pendingB.future,
        _ => throw StateError('临时测试原画不存在'),
      };
    }

    Widget stage({
      required String? path,
      bool ready = true,
      bool enabled = true,
      bool expanded = false,
      bool play = true,
    }) => wrapDetailTestApp(
      materialHost: true,
      child: ScrollConfiguration(
        behavior: const KonataScrollBehavior(),
        child: RepaintBoundary(
          key: _capture,
          child: Material(
            type: MaterialType.transparency,
            child: DetailWideOverlayStageLayout(
              bundle: WorkDetailBundle(
                work: Work(
                  id: 'owned_lens_widget',
                  title: '合成宽舞台局部材质',
                  backdropPath: path,
                  scrapeStatus: ScrapeStatus.matched,
                ),
                episodes: play
                    ? const [
                        Episode(
                          id: 'owned_lens_ep',
                          workId: 'owned_lens_widget',
                          seasonNumber: 1,
                          episodeNumber: 1,
                        ),
                      ]
                    : const [],
                variants: const [],
                sourcesById: const {},
                latestPlayback: null,
              ),
              displayPreferences: const DetailDisplayPreferences(),
              rescrapeState: const WorkRescrapeIdle(),
              imageLoader: loader,
              heroScrollController: wide,
              safePad: const EdgeInsets.only(left: 16, top: 12, right: 28),
              bottomClearance: 16,
              drawerExpanded: expanded,
              mergedExternalActions: const [],
              reviewBanner: tail,
              wideSceneWitness: epochs.add,
              wideOwnedMaterialEnabled: enabled,
              wideOwnedMaterialProgram: ready ? program : null,
              onBack: () {},
              onCollapseDrawer: () {},
              onDrawerExpandedChanged: (_) {},
              onPlayPrimary: () => clicks++,
              onSelectSeriesWork: (_) {},
              onDismissRescrape: () {},
              onBuiltInAction: (_) {},
              onInvokeExternalAction: (_) {},
              onTapEpisode: (_) {},
              onTapCdVariant: (_) {},
              onInspectEpisodeInfo: (_) {},
              onOpenFullList: (_) {},
            ),
          ),
        ),
      ),
    );

    final button = find.byKey(_play);
    final paintedPill = find.descendant(
      of: button,
      matching: find.byType(AnimatedContainer),
    );
    final capture = find.byKey(_capture);
    final plane = find.byKey(_plane);
    final raw = find.descendant(of: plane, matching: find.byType(RawImage));
    final drawer = find.byKey(_drawerScrim);
    Offset upper(Rect pill) => Offset(pill.left + 28, pill.top + 3);
    Offset lower(Rect pill) => Offset(pill.left + 28, pill.bottom - 3);
    BoxDecoration currentDrawer() =>
        tester.widget<DecoratedBox>(drawer).decoration as BoxDecoration;

    Future<_Raster> raster() async {
      final node = tester.renderObject<RenderRepaintBoundary>(capture);
      final origin = tester.getTopLeft(capture);
      // 已有绘制层的快照，不请求额外的 Flutter 帧。
      return (await tester.runAsync(() async {
        final image = await node.toImage(pixelRatio: _ratio);
        try {
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          return _Raster(bytes, image.width, image.height, origin);
        } finally {
          image.dispose();
        }
      }))!;
    }

    Future<void> awaitCurrent(String reason) => _waitFor(
      tester,
      () => epochs.isNotEmpty &&
          epochs.last != null &&
          raw.evaluate().length == 1 &&
          tester.widget<RawImage>(raw).image != null,
      reason,
    );

    try {
      await tester.pumpWidget(stage(path: null, enabled: false));
      expect(tester.widget<KonataPillButton>(button).activeSurfaceResolver, isNull);
      final box = tester.getRect(plane);
      final pill = tester.getRect(paintedPill);
      expect(pill.height, 44);
      final localPill = pill.shift(-box.topLeft);
      bytesA = (await tester.runAsync(
        () => _texture(stage: box.size, pill: localPill, second: false),
      ))!;
      bytesB = (await tester.runAsync(
        () => _texture(stage: box.size, pill: localPill, second: true),
      ))!;

      epochs.clear();
      await tester.pumpWidget(stage(path: _a, ready: false, play: false));
      await awaitCurrent('同一真舞台的 A 原画背景对照');
      expect(tester.getRect(plane), box);
      final backingA = await raster();

      await tester.pumpWidget(stage(path: _a, ready: false));
      expect(tester.getRect(paintedPill), pill);
      final unreadyA = await raster();
      expect(_originalFill(unreadyA.at(upper(pill))), isTrue);

      await tester.pumpWidget(stage(path: _a));
      final a = await raster();
      final epochA = epochs.last!;
      expect(a.at(upper(pill)).r, greaterThan(backingA.at(upper(pill)).r + 0.08));
      expect(a.at(lower(pill)).g, greaterThan(backingA.at(lower(pill)).g + 0.08));
      final outside = pill.topLeft + const Offset(1, 1);
      expect(a.at(outside), backingA.at(outside));
      expect(requested.where((path) => path == _a), hasLength(1));
      expect(button.hitTestable(), findsOneWidget);
      await tester.tap(button.hitTestable());
      expect(clicks, 1);

      epochs.clear();
      await tester.pumpWidget(stage(path: _b));
      // 迟到 B 的首个自然帧，与仍显示 A 时的原材质完全一致。
      final firstB = await raster();
      expect(epochs, isNotEmpty);
      expect(epochs, everyElement(isNull));
      expect(firstB.at(upper(pill)), unreadyA.at(upper(pill)));
      expect(firstB.at(lower(pill)), unreadyA.at(lower(pill)));
      pendingB.complete(bytesB);
      await awaitCurrent('真实 B 到达');
      final epochB = epochs.last!;
      expect(epochB.generation, isNot(same(epochA.generation)));
      final b = await raster();
      expect(b.at(upper(pill)).b, greaterThan(a.at(upper(pill)).b + 0.08));
      expect(b.at(lower(pill)).r, greaterThan(a.at(lower(pill)).r + 0.08));

      final collapsed = detailWideDrawerScrim(false);
      final expanded = detailWideDrawerScrim(true);
      expect(currentDrawer(), collapsed);
      await tester.pumpWidget(stage(path: _b, expanded: true));
      expect(currentDrawer(), isNot(expanded));
      expect(
        _originalFill((await raster()).at(upper(tester.getRect(paintedPill)))),
        isTrue,
      );
      await tester.pump(KonataTheme.motionNormal ~/ 2);
      expect(currentDrawer(), isNot(collapsed));
      expect(currentDrawer(), isNot(expanded));
      expect(
        _originalFill((await raster()).at(upper(tester.getRect(paintedPill)))),
        isTrue,
      );
      await tester.pumpWidget(stage(path: _b));
      expect(currentDrawer(), isNot(collapsed));
      expect(
        _originalFill((await raster()).at(upper(tester.getRect(paintedPill)))),
        isTrue,
      );
      const nextFrame = Duration(milliseconds: 16);
      // 锁版 ticker 在时长等号帧已经画到目标，尚未越过完成的严格边界。
      await tester.pump(KonataTheme.motionNormal);
      expect(currentDrawer(), collapsed);
      expect(tester.getRect(paintedPill), pill);
      expect(_originalFill((await raster()).at(upper(pill))), isTrue);
      expect(tester.binding.hasScheduledFrame, isTrue);
      await tester.pump(nextFrame);
      expect(currentDrawer(), collapsed);
      expect(tester.getRect(paintedPill), pill);
      final collapsedPixels = await raster();
      expect(collapsedPixels.at(upper(pill)), b.at(upper(pill)));
      expect(collapsedPixels.at(outside), b.at(outside));

      await tester.pumpWidget(stage(path: _b, expanded: true));
      expect(
        _originalFill((await raster()).at(upper(tester.getRect(paintedPill)))),
        isTrue,
      );
      await tester.pump(KonataTheme.motionNormal);
      expect(currentDrawer(), expanded);
      final expandedPill = tester.getRect(paintedPill);
      expect(expandedPill.height, 44);
      final expandedAtDuration = await raster();
      expect(_originalFill(expandedAtDuration.at(upper(expandedPill))), isTrue);
      expect(tester.binding.hasScheduledFrame, isTrue);
      await tester.pump(nextFrame);
      expect(currentDrawer(), expanded);
      expect(tester.getRect(paintedPill), expandedPill);
      final expandedPixels = await raster();
      expect(_originalFill(expandedPixels.at(upper(expandedPill))), isFalse);
      expect(
        expandedPixels.at(upper(expandedPill)).b,
        greaterThan(a.at(upper(pill)).b + 0.08),
      );
      expect(
        expandedPixels.at(lower(expandedPill)).r,
        greaterThan(a.at(lower(pill)).r + 0.08),
      );
      final expandedOutside = expandedPill.topLeft + const Offset(1, 1);
      expect(
        expandedPixels.at(expandedOutside),
        expandedAtDuration.at(expandedOutside),
      );

      await tester.pumpWidget(stage(path: _b, ready: false));
      await tester.pump(KonataTheme.motionNormal + nextFrame);
      expect(currentDrawer(), collapsed);

      final heroViewport = find.byWidgetPredicate(
        (widget) =>
            widget is SingleChildScrollView &&
            identical(widget.controller, wide),
      );
      RRect outline(Rect rect) => KonataTheme.borderRadiusPill
          .resolve(Directionality.of(tester.element(paintedPill)))
          .toRRect(rect);
      // 参考帧必须保留实际正片、按钮、原图和暗幕，只切换局部材质程序。
      final originalRequestCount = requested.length;
      ({
        Element pillElement,
        Rect pill,
        Element viewportElement,
        Rect viewport,
        Rect plane,
        BoxDecoration drawer,
        ScrollPosition position,
        double offset,
        double extent,
        ui.Image? source,
        DetailWideArtworkSceneEpoch? epoch,
      }) geometry() => (
        pillElement: tester.element(paintedPill),
        pill: tester.getRect(paintedPill),
        viewportElement: tester.element(heroViewport),
        viewport: tester.getRect(heroViewport),
        plane: tester.getRect(plane),
        drawer: currentDrawer(),
        position: wide.position,
        offset: wide.position.pixels,
        extent: wide.position.maxScrollExtent,
        source: tester.widget<RawImage>(raw).image,
        epoch: epochs.last,
      );
      final overflow = wide.position.maxScrollExtent;
      expect(overflow, greaterThan(32));
      final noOverflowTail = tailHeight.value - overflow;
      tailHeight.value = noOverflowTail + 20;
      await tester.pump();
      wide.jumpTo(20);
      await tester.pump();
      final referenceAtTwenty = geometry();
      expect(referenceAtTwenty.offset, closeTo(20, 0.01));
      expect(referenceAtTwenty.drawer, collapsed);
      expect(referenceAtTwenty.epoch, epochB);
      final cleanAtTwenty = await raster();

      await tester.pumpWidget(stage(path: _b));
      expect(geometry(), referenceAtTwenty);
      expect(requested, hasLength(originalRequestCount));
      final atTwenty = referenceAtTwenty.pill;
      final rasterAtTwenty = await raster();
      final oldSpots = <Offset>[
        for (final depth in [2.0, 3.0, 4.0, 5.0])
          Offset(atTwenty.left + 28, atTwenty.top + depth),
      ].where(
        (point) =>
            outline(atTwenty).contains(point) &&
            referenceAtTwenty.viewport.contains(point) &&
            _originalFill(cleanAtTwenty.at(point)) &&
            !_originalFill(rasterAtTwenty.at(point)) &&
            _distance(rasterAtTwenty.at(point), cleanAtTwenty.at(point)) > 0.18,
      );
      expect(oldSpots, isNotEmpty, reason: '偏移20处必须实见原按钮底切换成采样材质');
      final oldEdge = oldSpots.first;

      var notified = 0;
      void ordinaryScroll() => notified++;
      wide.addListener(ordinaryScroll);
      try {
        tailHeight.value = noOverflowTail + 4;
        await tester.pump();
        expect(wide.position.pixels, closeTo(4, 0.01));
        expect(notified, 0);
        final atFour = geometry();
        final corrected = atFour.pill;
        expect(corrected.top, closeTo(atTwenty.top + 16, 0.01));
        // 先取唯一自然校正帧，不再泵一帧补画；参考帧随后单独取样。
        final correctedPixels = await raster();
        final newEdge = upper(corrected);
        expect(outline(corrected).contains(newEdge), isTrue);
        expect(_originalFill(correctedPixels.at(newEdge)), isFalse);
        expect(outline(corrected).contains(oldEdge), isFalse);
        expect(atFour.viewport.contains(oldEdge), isTrue);
        expect(atFour.epoch, epochB);
        expect(atFour.drawer, collapsed);
        final outsideAfterCorrection = corrected.topLeft + const Offset(1, 1);
        expect(outline(corrected).contains(outsideAfterCorrection), isFalse);
        expect(atFour.viewport.contains(outsideAfterCorrection), isTrue);

        await tester.pumpWidget(stage(path: _b, ready: false));
        expect(geometry(), atFour);
        expect(requested, hasLength(originalRequestCount));
        final cleanAtFour = await raster();
        expect(_originalFill(cleanAtFour.at(newEdge)), isTrue);
        expect(
          _distance(correctedPixels.at(newEdge), cleanAtFour.at(newEdge)),
          greaterThan(0.18),
        );
        expect(correctedPixels.at(oldEdge), cleanAtFour.at(oldEdge));
        expect(
          correctedPixels.at(outsideAfterCorrection),
          cleanAtFour.at(outsideAfterCorrection),
        );

        await tester.pumpWidget(stage(path: _b));
        expect(geometry(), atFour);
        expect((await raster()).at(newEdge), correctedPixels.at(newEdge));
      } finally {
        wide.removeListener(ordinaryScroll);
      }

      expect(tester.getSize(paintedPill).height, 44);
      expect(button.hitTestable(), findsOneWidget);
      await tester.tap(button.hitTestable());
      expect(clicks, 2);

      epochs.clear();
      await tester.pumpWidget(stage(path: null));
      expect(raw, findsNothing);
      expect(epochs, isNotEmpty);
      expect(epochs, everyElement(isNull));
      expect(
        _originalFill((await raster()).at(upper(tester.getRect(paintedPill)))),
        isTrue,
      );

      epochs.clear();
      await tester.pumpWidget(stage(path: _invalid));
      await _waitFor(
        tester,
        () => requested.contains(_invalid) && raw.evaluate().isEmpty,
        '真实加载失败后已经使用无 RawImage 的错误回退',
      );
      expect(epochs, isNotEmpty);
      expect(epochs, everyElement(isNull));
      expect(
        _originalFill((await raster()).at(upper(tester.getRect(paintedPill)))),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    } finally {
      final fallback = bytesB;
      if (!pendingB.isCompleted && fallback != null) pendingB.complete(fallback);
      await tester.pumpWidget(const SizedBox.shrink());
      tailHeight.dispose();
      wide.dispose();
    }
  });
}
