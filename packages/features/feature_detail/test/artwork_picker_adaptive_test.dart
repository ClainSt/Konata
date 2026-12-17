import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary, RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _work = Work(
  id: 'artwork-adaptive',
  title: '候选图片响应式验收',
  tmdbId: 999,
  tmdbMediaType: TmdbMediaType.tv,
  scrapeStatus: ScrapeStatus.matched,
);

class _FrameExtractor extends Fake implements MainEpisodeFrameExtractor {
  @override
  Future<List<VideoFrameSample>> extractCandidateFrames({
    required MediaVariant variant,
    MediaSource? source,
    int sampleCount = 8,
    double phaseOffset = 0,
    bool encodeBestOnly = false,
    int? targetWidth,
    int? targetHeight,
    bool Function()? isCancelled,
  }) async => [
    for (var i = 0; i < sampleCount; i++)
      VideoFrameSample(
        timestampSeconds: 3912 + phaseOffset * 100 + i,
        imageBytes: kMinimalValidPngBytes,
        score: 1,
        width: 960,
        height: 720,
      ),
  ];
}

Future<void> _loadCaptureFonts(WidgetTester tester) async {
  if (Platform.environment['KONATA_ARTWORK_CAPTURE'] != null) {
    await tester.runAsync(() async {
      final font = FontLoader('KonataNotoCJK')
        ..addFont(
          File('../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf').readAsBytes().then(ByteData.sublistView),
        );
      await font.load();
      final iconPath = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
      if (iconPath != null) {
        final icons = FontLoader('MaterialIcons')..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
        await icons.load();
      }
    });
  }
}

Future<void> _capture(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_ARTWORK_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('artwork_capture')));
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      Directory(root).createSync(recursive: true);
      File('$root/$name.png').writeAsBytesSync(bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes));
    } finally {
      image.dispose();
    }
  });
}

Future<Uint8List> _paintPickerFixture(Size size) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final bounds = Offset.zero & size;
  void mark(Rect rect, int rgb) {
    canvas.drawRect(rect, Paint()..color = Color(rgb));
  }

  mark(bounds, 0xFF151A20);
  mark(Rect.fromLTWH(0, 0, size.width * .12, size.height), 0xFFFC3939);
  mark(Rect.fromLTWH(size.width * .88, 0, size.width * .12, size.height), 0xFF38F649);
  mark(Rect.fromLTWH(0, 0, size.width, size.height * .12), 0xFF38AFF6);
  mark(Rect.fromLTWH(0, size.height * .88, size.width, size.height * .12), 0xFFFFE638);
  mark(Rect.fromLTWH(size.width * .42, size.height * .15, size.width * .16, size.height * .09), 0xFFF32ADE);
  mark(Rect.fromLTWH(size.width * .31, size.height * .74, size.width * .06, size.height * .11), 0xFFF5F6FC);
  mark(Rect.fromLTWH(size.width * .37, size.height * .8, size.width * .22, size.height * .05), 0xFFF5F6FC);
  final picture = recorder.endRecording();
  final image = await picture.toImage(size.width.toInt(), size.height.toInt());
  try {
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Future<void> _waitPickerFrame(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; !ready() && i < 50; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue);
}

void main() {
  testWidgets('K427-15 本地裁切转场不绘制父选择器', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
    addTearDown(tester.view.reset);
    const platform = KonataPlatform.androidPhone;
    final (harness, controller) = (await tester.runAsync(() async {
      final harness = await DetailTestHarness.create();
      await harness.repository.upsertWork(const Work(id: 'crop-transition', title: '裁切转场夹具'));
      final path = '${harness.tempRoot.path}/crop-shapes.png';
      await File(path).writeAsBytes(await _paintPickerFixture(const Size(120, 120)));
      harness.filePicker.nextImagePath = path;
      final controller = harness.createController(const WorkId.trusted('crop-transition'), platform: platform);
      await controller.load();
      return (harness, controller);
    }))!;
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('artwork_capture'),
        child: wrapDetailTestApp(
          materialHost: true,
          dependencies: harness.buildDependencies(platform: platform),
          child: Material(
            type: MaterialType.transparency,
            child: WorkDetailPage(
              workId: const WorkId.trusted('crop-transition'),
              controllerOverride: controller,
              imageLoaderOverride: createStubImageLoader(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑封面海报'));
    await tester.pumpAndSettle();
    final picker = find.byType(WorkArtworkPickerDialog);
    final title = find.text('编辑作品封面海报');
    final paintedContents = find.ancestor(of: title, matching: find.byType(RepaintBoundary)).first;
    final paint = tester.renderObject<RenderRepaintBoundary>(paintedContents);
    final pickerState = tester.state(picker);
    final local = find.byKey(const ValueKey('artwork_picker_local_image_btn'));
    final localRender = tester.renderObject(local);
    final tapLocation = tester.getCenter(local);
    final semantics = tester.ensureSemantics();
    try {
      await tester.pump();
      expect(paint.debugLayer?.attached, isTrue);
      final crop = find.byType(ArtworkCropDialog);
      final cropCanvas = find.byKey(const Key('artworkCropCanvas'));
      final confirm = find.text('确认裁切并应用');

      Future<void> openCrop({bool doubleActivate = false}) async {
        final invoke = tester.widget<KonataPillButton>(local).onPressed!;
        await tester.runAsync(() async {
          invoke();
          if (doubleActivate) invoke();
        });
        await _waitPickerFrame(tester, () => cropCanvas.evaluate().isNotEmpty);
      }

      await openCrop();
      final parentPaintAtEntry = paint.debugLayer?.attached ?? false;
      await tester.pumpAndSettle();
      await _capture(tester, 'picker-crop-active');
      final parentPaintSettled = paint.debugLayer?.attached ?? false;
      expect(crop, findsOneWidget);
      expect(cropCanvas.hitTestable(), findsOneWidget);
      expect(confirm.hitTestable(), findsOneWidget);
      final leakedHit = tester.hitTestOnBinding(tapLocation).path.any((entry) => identical(entry.target, localRender));
      expect(leakedHit, isFalse);
      final parentTitleInSemantics = find.bySemanticsLabel('编辑作品封面海报').evaluate().isNotEmpty;
      final image = find.descendant(of: cropCanvas, matching: find.byType(RawImage));
      final imageBounds = tester.getRect(image);
      final corner = imageBounds.topLeft + Offset(imageBounds.width / 6, 0);
      final priorOutput = tester.widget<Text>(find.textContaining('输出像素：')).data;
      await tester.dragFrom(corner, const Offset(32, 48));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.textContaining('输出像素：')).data, isNot(priorOutput));
      final cancel = find.descendant(of: crop, matching: find.text('取消'));
      await tester.tap(cancel);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 10));
      final parentPaintDuringReverse = paint.debugLayer?.attached ?? false;
      await _capture(tester, 'picker-crop-reverse');
      await _waitPickerFrame(tester, () => title.hitTestable().evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(tester.state(picker), same(pickerState));
      expect(tester.renderObject<RenderRepaintBoundary>(paintedContents).debugLayer?.attached, isTrue);
      expect(local.hitTestable(), findsOneWidget);
      expect((await tester.runAsync(() => harness.repository.findWorkById('crop-transition')))?.posterPath, isNull);

      expect(
        (parentPaintAtEntry, parentPaintSettled, parentPaintDuringReverse, parentTitleInSemantics),
        (false, false, false, false),
        reason: '裁切进场、停留、退场期间不得把父选择器画入合成树或泄漏语义',
      );
      await openCrop(doubleActivate: true);
      await tester.pumpAndSettle();
      expect(find.byType(ArtworkCropDialog, skipOffstage: false), findsOneWidget, reason: '同帧重复激活只能产生一个裁切路由');
      await tester.runAsync(() async => tester.tap(confirm));
      await _waitPickerFrame(tester, () => picker.evaluate().isEmpty);
      await tester.pumpAndSettle();
      final saved = await tester.runAsync(() => harness.repository.findWorkById('crop-transition'));
      expect(saved?.posterPath, isNotNull);
      expect(saved?.posterLocked, isTrue);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  for (final (platform, size, scale) in const [
    (KonataPlatform.androidPhone, Size(390, 844), 1.0),
    (KonataPlatform.androidPhone, Size(320, 640), 2.0),
    (KonataPlatform.windows, Size(1000, 700), 1.0),
  ]) {
    testWidgets('K427-16 候选可查看原海报四边与角色 $platform $size $scale', (tester) async {
      final desktop = platform == KonataPlatform.windows;
      debugDefaultTargetPlatformOverride = desktop ? TargetPlatform.windows : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = desktop ? 2 : 1;
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      if (!desktop) tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _loadCaptureFonts(tester);
      const sizes = [Size(120, 240), Size(200, 120), Size(120, 180)];
      Size posterSize(int index) => index == 0 ? sizes.first : (!desktop || index == 1 ? sizes[1] : sizes.last);
      final (harness, controller, imgs) = (await tester.runAsync(() async {
        final harness = await DetailTestHarness.create(
          httpHandler: (method, uri) {
            if (desktop && uri.host.endsWith('fanart.tv')) {
              return KonataHttpResponse.text(
                jsonEncode({
                  'seasonposter': [
                    {
                      'id': 'sp1',
                      'url': 'https://assets.fanart.tv/fanart/tv/999/seasonposter/s1.jpg',
                      'lang': 'ja',
                      'season': '1',
                    },
                  ],
                  'tvposter': [
                    for (var i = 0; i < 33; i++)
                      {'url': 'https://assets.fanart.tv/fanart/tv/999/tvposter/$i.jpg', 'lang': 'ja'},
                  ],
                }),
              );
            }
            if (uri.host != 'api.themoviedb.org' || uri.path != '/3/tv/999') {
              return KonataHttpResponse.text('{}', statusCode: 404);
            }
            return KonataHttpResponse.text(
              jsonEncode({
                'id': 999,
                'name': _work.title,
                'seasons': [
                  {'season_number': 1, 'poster_path': '/whole-poster-1.png'},
                ],
                'images': {
                  'posters': [
                    for (var i = 0; i < (desktop ? 24 : 8); i++)
                      {
                        'file_path': '/whole-poster-$i.png',
                        'width': posterSize(i).width.toInt(),
                        'height': posterSize(i).height.toInt(),
                        'aspect_ratio': posterSize(i).aspectRatio,
                        'iso_639_1': 'ja',
                        'vote_count': 30 - i,
                        'vote_average': 8.0,
                      },
                  ],
                },
              }),
            );
          },
        );
        if (desktop) {
          harness.httpClient.updateConfig(harness.httpClient.config.copyWith(fanartApiKeyOverride: 'fixture'));
        }
        await harness.repository.upsertWork(
          desktop
              ? _work.copyWith(
                  matchedSeason: 1,
                  tvdbId: 999,
                  bangumiPosterPath: '/whole-poster-0.png',
                  posterPath: '/whole-poster-4.png',
                )
              : _work,
        );
        final controller = harness.createController(const WorkId.trusted('artwork-adaptive'), platform: platform);
        await controller.load();
        return (harness, controller, await Future.wait(sizes.map(_paintPickerFixture)));
      }))!;
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('artwork_capture'),
          child: wrapDetailTestApp(
            materialHost: true,
            dependencies: harness.buildDependencies(platform: platform),
            child: Material(
              type: MaterialType.transparency,
              child: WorkDetailPage(
                workId: const WorkId.trusted('artwork-adaptive'),
                controllerOverride: controller,
                imageLoaderOverride: (path, {targetWidth, imageSize}) async => path.contains('whole-poster-0.')
                    ? imgs.first
                    : (path.contains('whole-poster-1.') ? imgs[1] : imgs.last),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
      await tester.pumpAndSettle();
      final menu = find.text('编辑封面海报');
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();
      await tester.tap(menu);
      final picker = find.byType(WorkArtworkPickerDialog);
      final stream = find.descendant(of: picker, matching: find.byType(CustomScrollView));
      final first = find.byKey(const ValueKey('/whole-poster-0.png'));
      const savedPath = '/whole-poster-1.png';
      await _waitPickerFrame(tester, () => first.evaluate().isNotEmpty);
      await tester.ensureVisible(first);
      await tester.pumpAndSettle();
      final listSize = tester.getSize(stream);
      final firstSize = tester.getSize(first);
      expect(listSize.height, greaterThanOrEqualTo(48));
      expect(firstSize.aspectRatio, closeTo(2 / 3, .03));
      final thumbnail = find.descendant(of: first, matching: find.byType(Image));
      expect(thumbnail, findsOneWidget);
      final firstBounds = tester.getRect(first);
      if (desktop) {
        final raw = find.descendant(of: thumbnail, matching: find.byType(RawImage));
        await _waitPickerFrame(tester, () => raw.evaluate().isNotEmpty && tester.widget<RawImage>(raw).image != null);
        await tester.pumpAndSettle();
        await _capture(tester, 'poster-grid-windows');
        expect(find.textContaining('候选图片 (58)'), findsOneWidget);
        expect(find.text('Fanart.tv·S1'), findsOneWidget);
        expect(firstBounds.bottom, lessThanOrEqualTo(tester.getRect(stream).bottom));
        final fourth = find.byKey(const ValueKey('/whole-poster-2.png'));
        expect(tester.getTopLeft(fourth).dy, closeTo(firstBounds.top, 1));
      }
      expect(tester.widget<Image>(thumbnail).fit, BoxFit.contain);
      await tester.tap(first);
      await tester.pumpAndSettle();
      if (desktop) {
        expect(tester.getRect(first), firstBounds);
        await _capture(tester, 'poster-grid-selected-windows');
        tester.view.physicalSize = const Size(2000, 1000);
        await tester.pumpAndSettle();
        await _capture(tester, 'poster-grid-short-windows');
        expect(tester.getRect(first).bottom, lessThanOrEqualTo(tester.getRect(stream).bottom));
        expect(find.descendant(of: first, matching: find.text('已选')), findsOneWidget);
        tester.view.physicalSize = size * tester.view.devicePixelRatio;
        await tester.pumpAndSettle();
      }
      for (final (path, ratio) in const [('/whole-poster-0.png', .5), ('/whole-poster-1.png', 5 / 3)]) {
        final candidate = find.byKey(ValueKey(path));
        if (candidate.evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            candidate,
            100,
            scrollable: find.descendant(of: stream, matching: find.byType(Scrollable)).first,
          );
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(candidate);
        await tester.pumpAndSettle();
        await tester.tap(candidate);
        await tester.pumpAndSettle();
        expect(find.descendant(of: candidate, matching: find.text('已选')), findsOneWidget);
        final action = find.text('查看完整海报');
        expect(action, findsOneWidget, reason: '固定比例卡片不能替代完整海报预览');
        await tester.ensureVisible(action);
        await tester.pumpAndSettle();
        expect(action.hitTestable(), findsOneWidget);
        await tester.tap(action);
        final dialog = find.byKey(const ValueKey('detail_complete_poster_preview'));
        final full = find.descendant(of: dialog, matching: find.byType(Image));
        final decoded = find.descendant(of: full, matching: find.byType(RawImage));
        await _waitPickerFrame(
          tester,
          () => decoded.evaluate().isNotEmpty && tester.widget<RawImage>(decoded).image != null,
        );
        await tester.pumpAndSettle();
        expect(tester.widget<Image>(full).fit, BoxFit.contain);
        final box = tester.getRect(full);
        final contained = applyBoxFit(BoxFit.contain, Size(ratio * 100, 100), box.size).destination;
        final drawn = Alignment.center.inscribe(contained, box);
        final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('artwork_capture')));
        final samples = (await tester.runAsync(() async {
          final snap = await boundary.toImage();
          try {
            final data = (await snap.toByteData(format: ui.ImageByteFormat.rawRgba))!;
            int colorAt(double x, double y) => data.getUint32(
              4 * ((drawn.top + drawn.height * y).floor() * snap.width + (drawn.left + drawn.width * x).floor()),
            );
            return [
              colorAt(.06, .5),
              colorAt(.94, .5),
              colorAt(.5, .06),
              colorAt(.5, .94),
              colorAt(.5, .19),
              colorAt(.4, .82),
            ];
          } finally {
            snap.dispose();
          }
        }))!;
        expect(samples, const [
          0xFC3939FF,
          0x38F649FF,
          0x38AFF6FF,
          0xFFE638FF,
          0xF32ADEFF,
          0xF5F6FCFF,
        ], reason: '整图四边、顶部标记与底部像素必须真实可见');
        await _capture(tester, 'picker-unclipped-$platform-$scale-$ratio');
        await tester.tap(find.descendant(of: dialog, matching: find.text('关闭预览')));
        await tester.pumpAndSettle();
        expect(picker, findsOneWidget);
      }
      final cancel = find.descendant(of: picker, matching: find.text('取消'));
      final apply = find.descendant(of: picker, matching: find.text('应用选中图片'));
      expect(cancel.hitTestable(), findsOneWidget);
      expect(apply.hitTestable(), findsOneWidget);
      await tester.runAsync(() async => tester.tap(apply));
      await _waitPickerFrame(tester, () => picker.evaluate().isEmpty);
      await tester.pumpAndSettle();
      final saved = await tester.runAsync(() => harness.repository.findWorkById(_work.id));
      expect(saved?.posterPath, savedPath);
      expect(saved?.posterLocked, isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (name, size, scale, platform, columns, kind) in const [
    ('780-2x', Size(780, 390), 2.0, KonataPlatform.androidPhone, 2, WorkArtworkKind.backdrop),
    ('390-2x', Size(390, 844), 2.0, KonataPlatform.androidPhone, 1, WorkArtworkKind.backdrop),
    ('320-2x', Size(320, 700), 2.0, KonataPlatform.androidPhone, 1, WorkArtworkKind.backdrop),
    ('580-2x', Size(580, 700), 2.0, KonataPlatform.windows, 2, WorkArtworkKind.backdrop),
    ('1440-1x', Size(1440, 900), 1.0, KonataPlatform.windows, 2, WorkArtworkKind.backdrop),
    ('813-2x', Size(813, 1219), 2.0, KonataPlatform.androidTablet, 2, WorkArtworkKind.backdrop),
    ('1280-1x', Size(1280, 800), 1.0, KonataPlatform.androidTablet, 2, WorkArtworkKind.backdrop),
    ('poster-320-2x', Size(320, 700), 2.0, KonataPlatform.androidPhone, 1, WorkArtworkKind.poster),
    ('poster-780-2x', Size(780, 390), 2.0, KonataPlatform.androidPhone, 5, WorkArtworkKind.poster),
    ('logo-320-2x', Size(320, 700), 2.0, KonataPlatform.androidPhone, 1, WorkArtworkKind.logo),
    ('logo-780-2x', Size(780, 390), 2.0, KonataPlatform.androidPhone, 4, WorkArtworkKind.logo),
    ('logo-portrait', Size(1000, 700), 2.0, KonataPlatform.windows, 3, WorkArtworkKind.logo),
  ]) {
    testWidgets('图片选择保留可滚动候选区与应用入口 $name', (tester) async {
      debugDefaultTargetPlatformOverride = platform == KonataPlatform.windows
          ? TargetPlatform.windows
          : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.padding = size.height < 500
          ? const FakeViewPadding(left: 24, right: 24)
          : const FakeViewPadding(top: 24, bottom: 32);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _loadCaptureFonts(tester);
      final portraitLogo = name == 'logo-portrait';
      final checkFrameScroll = name == '1440-1x';
      final (harness, controller, firstPath, secondPath) = (await tester.runAsync(() async {
        final harness = await DetailTestHarness.create(
          httpHandler: (method, uri) {
            if (uri.host == 'api.themoviedb.org' && uri.path == '/3/tv/999') {
              return KonataHttpResponse.text(
                jsonEncode({
                  'id': 999,
                  'name': _work.title,
                  'first_air_date': '2017-10-06',
                  'backdrop_path': '/fixture-0.jpg',
                  'images': {
                    'backdrops': [
                      for (var i = 0; i < 12; i++)
                        {
                          'file_path': '/fixture-$i.jpg',
                          'width': 3840,
                          'height': 2160,
                          'aspect_ratio': 16 / 9,
                          'iso_639_1': null,
                          'vote_average': 8.0,
                          'vote_count': 20,
                        },
                    ],
                    'posters': [
                      for (var i = 0; i < 12; i++)
                        {
                          'file_path': '/poster-$i.jpg',
                          'width': 2000,
                          'height': 3000,
                          'aspect_ratio': 2 / 3,
                          'iso_639_1': 'ja',
                          'vote_average': 8.0,
                          'vote_count': 20,
                        },
                    ],
                    'logos': [
                      for (var i = 0; i < 12; i++)
                        {
                          'file_path': '/logo-$i.png',
                          'width': portraitLogo ? 800 : 1500,
                          'height': portraitLogo ? 1500 : 800,
                          'aspect_ratio': portraitLogo ? 8 / 15 : 15 / 8,
                          'iso_639_1': 'ja',
                          'vote_average': 8.0,
                          'vote_count': 20,
                        },
                    ],
                  },
                }),
              );
            }
            return KonataHttpResponse.text('{}', statusCode: 404);
          },
        );
        await harness.repository.upsertWork(_work);
        if (checkFrameScroll) {
          await harness.repository.upsertMediaSource(
            MediaSource(id: 'src', kind: MediaSourceKind.local, label: '测试', location: harness.tempRoot.path),
          );
          await harness.repository.upsertEpisode(
            Episode(id: 'ep', workId: _work.id, category: EpisodeCategory.main, seasonNumber: 1, episodeNumber: 1),
          );
          await harness.repository.upsertMediaVariant(
            MediaVariant(
              id: 'v',
              workId: _work.id,
              episodeId: 'ep',
              sourceId: 'src',
              relativePath: 'a.mkv',
              fileName: 'a.mkv',
              fileSize: 256,
            ),
          );
        }
        final controller = harness.createController(
          const WorkId.trusted('artwork-adaptive'),
          platform: platform,
          extractor: checkFrameScroll ? _FrameExtractor() : null,
        );
        await controller.load();
        final options = await controller.fetchArtworkOptions(includeLogos: kind == WorkArtworkKind.logo);
        final candidates = switch (kind) {
          WorkArtworkKind.poster => options.posters,
          WorkArtworkKind.backdrop => options.backdrops,
          WorkArtworkKind.portraitBackdrop => options.portraitBackdrops,
          WorkArtworkKind.logo => options.logos,
        };
        expect(candidates.length, greaterThan(4));
        return (harness, controller, candidates[0].filePath, candidates[1].filePath);
      }))!;
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('artwork_capture'),
          child: wrapDetailTestApp(
            materialHost: true,
            dependencies: harness.buildDependencies(platform: platform),
            child: Material(
              type: MaterialType.transparency,
              child: WorkDetailPage(
                workId: const WorkId.trusted('artwork-adaptive'),
                controllerOverride: controller,
                imageLoaderOverride: createStubImageLoader(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
      await tester.pumpAndSettle();
      final menu = find.text(switch (kind) {
        WorkArtworkKind.poster => '编辑封面海报',
        WorkArtworkKind.backdrop => '编辑横版背景',
        WorkArtworkKind.portraitBackdrop => '编辑竖版无字原画',
        WorkArtworkKind.logo => '编辑标题徽标',
      });
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();
      await tester.tap(menu);
      await tester.pumpAndSettle();
      final dialog = find.byType(WorkArtworkPickerDialog);
      expect(dialog, findsOneWidget);
      final gallery = find.descendant(of: dialog, matching: find.byType(CustomScrollView));
      for (var i = 0; i < 30 && gallery.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      await _capture(tester, 'picker-$name');
      final layoutError = tester.takeException();
      expect(layoutError, isNull);
      expect(gallery, findsOneWidget);
      final area = tester.getRect(gallery);
      debugPrint('横版背景 $name 候选区=$area');
      expect(area.height, greaterThanOrEqualTo(48));
      final save = find.descendant(of: dialog, matching: find.text('应用选中图片'));
      expect(save.hitTestable(), findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(save).didExceedMaxLines, isFalse);
      final first = find.byKey(ValueKey(firstPath));
      final ratio = switch (kind) {
        WorkArtworkKind.poster || WorkArtworkKind.portraitBackdrop => 2 / 3,
        WorkArtworkKind.backdrop => 16 / 9,
        WorkArtworkKind.logo => portraitLogo ? 4 / 5 : 15 / 8,
      };
      expect(first, findsOneWidget);
      await tester.ensureVisible(first);
      await tester.pumpAndSettle();
      expect(first.hitTestable(), findsOneWidget);
      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(find.descendant(of: first, matching: find.text('已选')), findsOneWidget);
      final second = find.byKey(ValueKey(secondPath));
      expect(tester.getSize(first).aspectRatio, closeTo(ratio, .03));
      final firstBounds = tester.getRect(first);
      expect(firstBounds.height, lessThanOrEqualTo(tester.getSize(gallery).height + .01));
      if (portraitLogo) expect(firstBounds.width, lessThan(210));
      if (kind == WorkArtworkKind.poster) {
        expect(firstBounds.bottom, lessThanOrEqualTo(tester.getRect(gallery).bottom + .01));
      }
      final image = find.descendant(of: first, matching: find.byType(Image));
      expect(tester.widget<Image>(image).fit, BoxFit.contain);
      final scrollable = find.descendant(of: gallery, matching: find.byType(Scrollable)).first;
      if (columns == 1) {
        if (second.evaluate().isEmpty) {
          await tester.scrollUntilVisible(second, 100, scrollable: scrollable);
          await tester.pumpAndSettle();
        }
        expect(tester.getRect(second).left, closeTo(firstBounds.left, 1));
        expect(tester.getSize(second).aspectRatio, closeTo(ratio, .03));
      } else {
        expect(second, findsOneWidget);
        expect(tester.getTopLeft(second).dy, closeTo(firstBounds.top, 1));
        expect(tester.getTopLeft(second).dx, greaterThan(firstBounds.right));
      }
      final sourceBadge = find.descendant(of: first, matching: find.text('TMDB'));
      final selectedBadge = find.descendant(of: first, matching: find.text('已选'));
      if (first.evaluate().isNotEmpty) {
        final badgeSource = tester.getRect(sourceBadge);
        final badgeSelected = tester.getRect(selectedBadge);
        final resolution = find.descendant(
          of: first,
          matching: find.text(switch (kind) {
            WorkArtworkKind.poster || WorkArtworkKind.portraitBackdrop => '2000×3000',
            WorkArtworkKind.backdrop => '3840×2160',
            WorkArtworkKind.logo => portraitLogo ? '800×1500' : '1500×800',
          }),
        );
        final badgeResolution = tester.getRect(resolution);
        debugPrint('候选角标 $name 来源=$badgeSource 已选=$badgeSelected 分辨率=$badgeResolution 卡片=$firstBounds');
        expect(badgeSource.overlaps(badgeSelected), isFalse);
        expect(badgeResolution.overlaps(badgeSelected), isFalse);
        expect(badgeResolution.overlaps(badgeSource), isFalse);
        expect(firstBounds.contains(badgeResolution.topLeft), isTrue);
        expect(firstBounds.contains(badgeResolution.bottomRight - const Offset(.01, .01)), isTrue);
      }
      await _capture(tester, 'picker-selected-$name');
      if (checkFrameScroll) {
        for (final label in ['视频抽帧', '换一批']) {
          final controller = tester.widget<CustomScrollView>(gallery).controller!;
          controller.jumpTo(controller.position.maxScrollExtent);
          await tester.pumpAndSettle();
          final extract = find.byKey(const ValueKey('artwork_picker_extract_video_frames_btn'));
          expect(find.descendant(of: extract, matching: find.text(label)), findsOneWidget);
          await tester.runAsync(() async => tester.tap(extract));
          final firstFrame = find.byKey(const ValueKey('video_frame_candidate_0'));
          await _waitPickerFrame(tester, () => firstFrame.hitTestable().evaluate().isNotEmpty);
          await tester.pumpAndSettle();
          expect(find.descendant(of: firstFrame, matching: find.text('已选')), findsOneWidget);
          expect(tester.getRect(firstFrame).top, greaterThanOrEqualTo(tester.getRect(gallery).top));
        }
      }
      if (name == '780-2x') {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
        await tester.pumpAndSettle();
        expect(dialog, findsOneWidget);
        final controller = tester.widget<CustomScrollView>(gallery).controller!;
        controller.jumpTo(0);
        await tester.pumpAndSettle();
        final resized = find.byKey(const ValueKey('/fixture-0.jpg'));
        await tester.scrollUntilVisible(resized, 100, scrollable: scrollable);
        await tester.pumpAndSettle();
        expect(find.descendant(of: resized, matching: find.text('已选')), findsOneWidget);
        expect(resized.hitTestable(), findsOneWidget);
        expect(tester.getSize(resized).aspectRatio, closeTo(ratio, .03));
        expect(save.hitTestable(), findsOneWidget);
        await _capture(tester, 'backdrop-selected-resized');
      }
      expect(tester.takeException(), isNull);
    });
  }
}
