import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:feature_detail/src/ui/detail_hero_info.dart'
    show DetailWideInnerPaintObservation;
import 'package:feature_detail/src/ui/wide_hero_scroll_controller.dart';
import 'package:feature_detail/src/ui/work_detail_stage_layouts.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart'
    show RenderCustomPaint, RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _a = '/wide-inner-witness-a.png';
const _b = '/wide-inner-witness-b.png';
const _bad = '/wide-inner-witness-bad.png';
const _play = Key('detail_primary_play_button');
const _plane = ValueKey<String>('detail_wide_backdrop_stage');
const _capture = Key('wide_inner_surface_widget_raster');
const _synthetic = Color(0xFFF004A7);

Future<Uint8List> _art(int width, int height, Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  canvas.drawRect(
    const Rect.fromLTWH(15, 5, 25, 50),
    Paint()..color = const Color(0xFFFEBC65),
  );
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(width, height);
    try {
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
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

void main() {
  testWidgets('宽详情主播放真实内层随原图与静默滚动几何同帧失效', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    tester.view.devicePixelRatio = 1.25;
    tester.view.physicalSize = const Size(1400, 875);
    addTearDown(tester.view.reset);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final a = (await tester.runAsync(
      () => _art(320, 180, const Color(0xFF36597A)),
    ))!;
    final b = (await tester.runAsync(
      () => _art(240, 135, const Color(0xFFE47652)),
    ))!;
    final lateB = Completer<Uint8List>();
    final requests = <String>[];
    Future<Uint8List> loader(
      String url, {
      int? targetWidth,
      TmdbImageSize? imageSize,
    }) async {
      if (imageSize == TmdbImageSize.w780) return a;
      requests.add(url);
      return switch (url) {
        _a => a,
        _b => await lateB.future,
        _bad => throw StateError('合成原图不能解码'),
        _ => throw StateError('未预期的图片请求'),
      };
    }

    final wide = WideHeroScrollController();
    final ordinary = ScrollController();
    final tailHeight = ValueNotifier<double>(620);
    final tail = ValueListenableBuilder<double>(
      valueListenable: tailHeight,
      builder: (_, height, _) => SizedBox(height: height),
    );
    final observations = <DetailWideInnerPaintObservation>[];
    var presses = 0;

    Widget scrollHost(bool materialDefault, Widget child) => materialDefault
        ? child
        : ScrollConfiguration(
            behavior: const KonataScrollBehavior(),
            child: child,
          );
    Widget stage({
      required String? path,
      bool show = true,
      bool witness = true,
      bool episodes = true,
      bool materialDefault = false,
      ScrollController? controller,
    }) => wrapDetailTestApp(
      materialHost: true,
      child: scrollHost(
        materialDefault,
        RepaintBoundary(
          key: _capture,
          child: Material(
            type: MaterialType.transparency,
            child: DetailWideOverlayStageLayout(
              bundle: WorkDetailBundle(
                work: Work(
                  id: 'wide_inner_witness',
                  title: '合成内层见证',
                  backdropPath: path,
                  scrapeStatus: ScrapeStatus.matched,
                ),
                episodes: episodes
                    ? const [
                        Episode(
                          id: 'wide_inner_ep',
                          workId: 'wide_inner_witness',
                          seasonNumber: 1,
                          episodeNumber: 1,
                        ),
                      ]
                    : const [],
                variants: const [],
                sourcesById: const {},
                latestPlayback: null,
              ),
              displayPreferences: DetailDisplayPreferences(
                showMainHeroBackdrop: show,
              ),
              rescrapeState: const WorkRescrapeIdle(),
              imageLoader: loader,
              heroScrollController: controller ?? wide,
              safePad: const EdgeInsets.only(left: 16, top: 12, right: 28),
              bottomClearance: 16,
              drawerExpanded: false,
              mergedExternalActions: const [],
              reviewBanner: tail,
              wideInnerSurfaceWitness: witness ? observations.add : null,
              onBack: () {},
              onCollapseDrawer: () {},
              onDrawerExpandedChanged: (_) {},
              onPlayPrimary: () => presses++,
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
    final raw = find.descendant(
      of: find.byKey(_plane),
      matching: find.byType(RawImage),
    );
    final play = find.byKey(_play);
    final materialBar = find.ancestor(of: play, matching: find.byType(Scrollbar));
    final pill = find.descendant(
      of: play,
      matching: find.byType(AnimatedContainer),
    );
    final capture = find.byKey(_capture);
    Offset probePoint({bool upper = false}) {
      final fillBounds = tester.getRect(pill);
      // 在圆角内部、文字与图标外的稳定位置取一个像素。
      return Offset(
        fillBounds.left + 9,
        fillBounds.center.dy + (upper ? -9 : 8),
      );
    }

    Future<Color> raster(Offset global) async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(capture);
      final sample = global - tester.getTopLeft(capture);
      const ratio = 1.25;
      final x = (sample.dx * ratio).floor();
      final y = (sample.dy * ratio).floor();
      // 只读取当前已经绘制完的 widget layer，不安排下一次 pump。
      return (await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: ratio);
        try {
          expect(x, inInclusiveRange(0, image.width - 1));
          expect(y, inInclusiveRange(0, image.height - 1));
          final rgba = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          final i = (y * image.width + x) * 4;
          return Color.fromARGB(
            rgba.getUint8(i + 3),
            rgba.getUint8(i),
            rgba.getUint8(i + 1),
            rgba.getUint8(i + 2),
          );
        } finally {
          image.dispose();
        }
      }))!;
    }

    int? artworkWidth() => raw.evaluate().length == 1
        ? tester.widget<RawImage>(raw).image?.width
        : null;
    DetailWideInnerPaintObservation latest({required bool filled}) {
      expect(observations, isNotEmpty, reason: '实际内层必须重新绘制');
      final frame = observations.last;
      expect(frame.opacityBoundary, isTrue);
      expect(frame.viewportBoundary, isTrue);
      expect(frame.usedSyntheticFill, filled);
      return frame;
    }

    try {
      await tester.pumpWidget(stage(path: null, witness: false));
      expect(tester.widget<KonataPillButton>(play).activeSurfaceResolver, isNull);
      expect(observations, isEmpty);
      expect(tester.getSize(pill).height, 44);
      final oldFill = (tester.widget<AnimatedContainer>(pill).decoration!
              as BoxDecoration)
          .color;
      expect(oldFill, tester.element(play).palette.primaryButtonBg);
      expect(await raster(probePoint()), isNot(_synthetic));

      await tester.pumpWidget(stage(path: _a));
      await _waitFor(
        tester,
        () => artworkWidth() == 320 && observations.isNotEmpty,
        '同一个实际原画 A 已解码',
      );
      final currentA = latest(filled: true);
      expect(materialBar, findsNothing, reason: '实际应用滚动行为不造隐式条');
      expect(currentA.generation, isNotNull);
      expect(currentA.rect!.height, 44);
      final aProbe = probePoint();
      expect(await raster(aProbe), _synthetic);
      expect(tester.getSize(pill).height, 44);
      expect(play.hitTestable(), findsOneWidget);
      await tester.tap(play.hitTestable());
      expect(presses, 1);

      observations.clear();
      await tester.pumpWidget(stage(path: _b));
      expect(probePoint(), aProbe);
      expect(await raster(aProbe), isNot(_synthetic));
      await _waitFor(tester, () => requests.contains(_b), 'B 请求已在途');
      expect(artworkWidth(), 320, reason: '同一个旧图仅作为过渡可见');
      expect(latest(filled: false).generation, isNull);
      expect(observations.every((frame) => !frame.usedSyntheticFill), isTrue);

      lateB.complete(b);
      await _waitFor(
        tester,
        () => artworkWidth() == 240 && observations.any((f) => f.usedSyntheticFill),
        '实际 B 可重新获准，不能借用 A',
      );
      final currentB = latest(filled: true);
      expect(currentB.generation, isNot(same(currentA.generation)));
      expect(currentB.generation, isNotNull);
      expect(await raster(probePoint()), _synthetic);

      observations.clear();
      await tester.pumpWidget(stage(path: _b, show: false));
      expect(raw, findsNothing);
      expect(latest(filled: false).generation, isNull);
      expect(observations.every((frame) => !frame.usedSyntheticFill), isTrue);

      observations.clear();
      await tester.pumpWidget(stage(path: _bad));
      await _waitFor(
        tester,
        () => requests.contains(_bad) && raw.evaluate().isEmpty,
        '真实走到失败回退',
      );
      expect(latest(filled: false).generation, isNull);
      expect(observations.every((frame) => !frame.usedSyntheticFill), isTrue);

      observations.clear();
      await tester.pumpWidget(stage(path: _b));
      await _waitFor(
        tester,
        () => artworkWidth() == 240 && observations.any((f) => f.usedSyntheticFill),
        '重新接回真实 B',
      );
      final scrollScene = latest(filled: true);
      final originalOffset = wide.position.pixels;
      final oldMax = wide.position.maxScrollExtent;
      expect(originalOffset, 0);
      expect(oldMax, greaterThan(32));
      final noOverflowTail = tailHeight.value - oldMax;

      // 只更新尾部 widget，不重建图片场景或按钮；先布置可完整显示的偏移。
      tailHeight.value = noOverflowTail + 20;
      await tester.pump();
      expect(wide.position.maxScrollExtent, closeTo(20, 0.01));
      observations.clear();
      wide.jumpTo(20);
      await tester.pump();
      final ordinaryScroll = latest(filled: true);
      expect(ordinaryScroll.generation, same(scrollScene.generation));
      expect(ordinaryScroll.rect!.top, closeTo(scrollScene.rect!.top - 20, 0.01));
      final oldEdge = probePoint(upper: true);
      expect(await raster(oldEdge), _synthetic);

      var offsetsNotified = 0;
      void countOrdinaryOffsets() => offsetsNotified++;
      wide.addListener(countOrdinaryOffsets);
      try {
        observations.clear();
        tailHeight.value = noOverflowTail + 4;
        await tester.pump();
        expect(wide.position.pixels, closeTo(4, 0.01));
        expect(offsetsNotified, 0, reason: '自然布局修正不是普通滚动通知');
        final clamped = latest(filled: true);
        expect(clamped.generation, same(scrollScene.generation));
        expect(clamped.rect!.top, closeTo(ordinaryScroll.rect!.top + 16, 0.01));
        expect(await raster(probePoint()), _synthetic);
        expect(await raster(oldEdge), isNot(_synthetic));
      } finally {
        wide.removeListener(countOrdinaryOffsets);
      }

      tailHeight.value = 800;
      await tester.pump();
      observations.clear();
      wide.jumpTo(wide.position.maxScrollExtent);
      await tester.pump();
      final clipped = latest(filled: false);
      expect(clipped.generation, same(scrollScene.generation));
      expect(clipped.rect, isNull);

      observations.clear();
      await tester.pumpWidget(stage(path: _b, controller: ordinary));
      await _waitFor(tester, () => artworkWidth() == 240, '普通控制器仍显示原图');
      expect(latest(filled: false).generation, isNotNull);
      expect(observations.every((frame) => !frame.usedSyntheticFill), isTrue);
      expect(tester.getSize(pill).height, 44);
      ordinary.jumpTo(0);
      await tester.pump();
      await tester.tap(play.hitTestable());
      expect(presses, 2);

      observations.clear();
      await tester.pumpWidget(stage(path: _b));
      wide.jumpTo(0);
      await tester.pump();
      await _waitFor(
        tester,
        () => artworkWidth() == 240 &&
            observations.any((frame) => frame.usedSyntheticFill),
        '宽幅控制器重新绑定同一内层目标',
      );
      observations.clear();
      await tester.pumpWidget(stage(path: _b, episodes: false));
      expect(play, findsNothing);
      expect(observations, isEmpty);
      final unbind = wide.bindSilentGeometryPaint(() {});
      unbind();

      // 同一真实宽舞台与控制器在 Material 默认宿主保留其真实滚动条。
      // 这是未认证的覆盖层对照，不把这个宿主伪装成正式应用滚动行为。
      observations.clear();
      await tester.pumpWidget(stage(path: _b, materialDefault: true));
      await _waitFor(
        tester,
        () => artworkWidth() == 240 &&
            observations.any((frame) => frame.generation != null),
        '默认宿主仍需解码真实 B',
      );
      expect(latest(filled: false).generation, isNotNull);
      expect(materialBar, findsOneWidget);
      expect(tester.widget<Scrollbar>(materialBar).controller, same(wide));
      expect(tester.getSize(pill).height, 44);
      expect(await raster(probePoint()), isNot(_synthetic));

      final barPaint = find.descendant(
        of: materialBar,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is CustomPaint &&
              widget.foregroundPainter is ScrollbarPainter,
        ),
      );
      expect(barPaint, findsOneWidget);
      final host = tester.renderObject<RenderCustomPaint>(barPaint);
      final bar = host.foregroundPainter! as ScrollbarPainter;
      final padding = bar.padding.resolve(bar.textDirection);
      expect(bar.textDirection, TextDirection.ltr);
      expect(bar.scrollbarOrientation, isNull);
      final pointer = Offset(
        host.size.width - padding.right - bar.crossAxisMargin - bar.thickness / 2,
        24,
      );
      final thumbPoint = host.localToGlobal(pointer);
      final beside = thumbPoint - const Offset(18, 0);
      final beforeThumb = await raster(thumbPoint);
      final beforeBeside = await raster(beside);
      expect(bar.fadeoutOpacityAnimation.value, 0);
      observations.clear();
      wide.jumpTo(4);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(bar.fadeoutOpacityAnimation.value, greaterThan(0));
      expect(bar.color.a, greaterThan(0));
      expect(
        bar.hitTestOnlyThumbInteractive(pointer, ui.PointerDeviceKind.mouse),
        isTrue,
        reason: '公开测试点必须在框架本次已绘制的真实 thumb 内',
      );
      expect(await raster(thumbPoint), isNot(beforeThumb));
      expect(await raster(beside), beforeBeside);
      expect(latest(filled: false).generation, isNotNull);
      expect(await raster(probePoint()), isNot(_synthetic));
      expect(tester.takeException(), isNull);
    } finally {
      if (!lateB.isCompleted) lateB.complete(b);
      await tester.pumpWidget(const SizedBox.shrink());
      tailHeight.dispose();
      wide.dispose();
      ordinary.dispose();
    }
  });
}
