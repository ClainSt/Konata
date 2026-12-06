import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/detail_test_fixtures.dart';

final class _FakeVideoRelay implements DesktopRelayGateway {
  bool configured = false;
  bool succeeds = true;
  int calls = 0;
  int? start;
  String? target;
  VariantId? variant;
  PlaybackProgressCallback? progress;

  @override
  Future<List<RelayTargetDescriptor>> listVideoTargets() async => configured
      ? [
          const RelayTargetDescriptor(
            id: 'other',
            name: '其他',
            kindKey: 'mpv',
            isDefault: false,
            configured: true,
          ),
          const RelayTargetDescriptor(
            id: 'default',
            name: '默认',
            kindKey: 'mpv',
            isDefault: true,
            configured: true,
          ),
        ]
      : [];

  @override
  Future<LaunchPlaybackResult> launchVideo({
    required WorkRecord work,
    required EpisodeSummaryView episode,
    required MediaVariantRecord variant,
    MediaSourceView? source,
    String? targetId,
    String? preferredKindKey,
    int startSeconds = 0,
    int? mainEpisodeCount,
    PlaybackProgressCallback? onProgressUpdate,
  }) async {
    calls++;
    start = startSeconds;
    target = targetId;
    this.variant = variant.id;
    progress = onProgressUpdate;
    return LaunchPlaybackResult(
      launched: succeeds,
      message: succeeds ? '已启动外部播放器' : '播放器启动失败',
    );
  }

  @override
  Future<LaunchPlaybackResult> launchAudio({
    required WorkRecord work,
    required EpisodeSummaryView episode,
    required MediaVariantRecord variant,
    MediaSourceView? source,
    String? targetId,
    int startSeconds = 0,
    double? exactStartSeconds,
    PlaybackProgressCallback? onProgressUpdate,
  }) async => throw StateError('不应调用外部音频');

  @override
  Future<LaunchPlaybackResult> launchAudioAlbum(
    ExternalAudioAlbumRelayRequest request, {
    ExternalAudioProgressCallback? onTrackProgress,
  }) async => throw StateError('不应调用外部音频专辑');

  @override
  Future<FoobarComponentStatusSnapshot> probeAudioPlayerStatus({
    int beefwebPort = 8880,
  }) async => throw StateError('不应探测音频组件');

  @override
  Future<void> stopActiveExternalAudioSession({int beefwebPort = 8880}) async =>
      throw StateError('不应直接停止外部音频');
}

Future<void> _seedRichWork(
  DetailTestHarness harness, {
  String? portraitPath,
  String? posterPath,
  String title = '少女终末旅行',
}) async {
  await harness.repository.upsertSeriesGroup(
    SeriesGroup(
      id: 'ser_ui',
      title: '测试系列大合集',
      createdAt: DateTime.utc(2025, 1, 1),
      updatedAt: DateTime.utc(2025, 1, 1),
    ),
  );
  await harness.repository.upsertMediaSource(
    const MediaSource(
      id: 'src_ui',
      kind: MediaSourceKind.local,
      label: '本地测试盘',
      location: 'D:/Anime/Test',
    ),
  );
  await harness.repository.upsertWork(
    Work(
      id: 'w_ui_1',
      portraitBackdropPath: portraitPath,
      posterPath: posterPath,
      seriesId: 'ser_ui',
      seriesOrder: 1,
      seriesLabel: '第 1 季',
      title: title,
      originalTitle: '少女終末旅行',
      year: 2017,
      overview: '繁华的人类文明毁灭之后，两位少女驾驶履带摩托在废墟都市之间缓缓穿行，寻找着微光与希望。',
      bangumiScore: 8.8,
      matchedSeason: 1,
      scrapeStatus: ScrapeStatus.needsReview,
      reviewReason: '模拟待复核提示信息',
    ),
  );
  await harness.repository.upsertWork(
    const Work(
      id: 'w_ui_2',
      seriesId: 'ser_ui',
      seriesOrder: 2,
      seriesLabel: '剧场篇',
      title: '少女终末旅行 · 特别纪念篇',
      year: 2018,
      scrapeStatus: ScrapeStatus.matched,
    ),
  );

  for (var i = 1; i <= 3; i++) {
    final epId = 'ep_ui_$i';
    await harness.repository.upsertEpisode(
      Episode(
        id: epId,
        workId: 'w_ui_1',
        seasonNumber: 1,
        episodeNumber: i,
        category: EpisodeCategory.main,
        title: '第 $i 话 · 废墟旅途',
        overview: '分集 $i 剧情简介内容。',
      ),
    );
    await harness.repository.upsertMediaVariant(
      MediaVariant(
        id: 'var_ui_$i',
        workId: 'w_ui_1',
        episodeId: epId,
        sourceId: 'src_ui',
        relativePath: 'Main/0$i.mkv',
        fileName: '[Subs] 0$i.mkv',
        fileSize: 1200 * 1024 * 1024,
        releaseGroup: 'TestSub',
        resolution: '1080p',
        videoCodec: 'HEVC',
        bitDepth: '10bit',
      ),
    );
  }

  await harness.repository.upsertEpisode(
    const Episode(
      id: 'ep_ui_sp1',
      workId: 'w_ui_1',
      seasonNumber: 0,
      episodeNumber: 1,
      category: EpisodeCategory.extra,
      extraType: ExtraKind.ncop,
      title: 'NCOP01',
    ),
  );
  await harness.repository.upsertMediaVariant(
    const MediaVariant(
      id: 'var_ui_sp1',
      workId: 'w_ui_1',
      episodeId: 'ep_ui_sp1',
      sourceId: 'src_ui',
      relativePath: 'SPs/NCOP01.mkv',
      fileName: 'NCOP01.mkv',
      fileSize: 240 * 1024 * 1024,
    ),
  );
  await harness.repository.upsertMediaVariant(
    const MediaVariant(
      id: 'var_ui_cd1',
      workId: 'w_ui_1',
      sourceId: 'src_ui',
      relativePath: 'CD/OST_Disc1.flac',
      fileName: 'OST_Disc1.flac',
      fileSize: 420 * 1024 * 1024,
      assetKind: AssetKind.cdAlbum,
    ),
  );
}

Future<Uint8List> _portraitFixtureBytes(Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(const Rect.fromLTWH(0, 0, 600, 900), Paint()..color = color);
  canvas.drawCircle(
    const Offset(300, 220),
    110,
    Paint()..color = const Color(0xFFF0D8B0),
  );
  canvas.drawRect(
    const Rect.fromLTWH(0, 580, 600, 320),
    Paint()..color = const Color(0xFF243F58),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(600, 900);
  try {
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Future<void> _capturePortraitDetail(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_DETAIL_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('portrait_detail_capture')),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      Directory(root).createSync(recursive: true);
      File('$root/$name.png').writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  });
}

const _surfaceLandscape = '/k431-horizontal.png';
const _surfacePortrait = '/k431-alpha-portrait.png';
const _surfacePoster = '/k431-full-poster.png';

final _surfacePngs = <String, ({Size size, Uint8List png})>{
  _surfaceLandscape: (
    size: const Size(160, 90),
    png: base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAKAAAABaCAYAAAA/xl1SAAAAzklEQVR42u3SQREAIAgAQaIYxyDUspsB6IApHD772AI3F3mqYUqIgAExIBgQA4IBMSAYEAOCATEgfBlw7dswxYAYEAOCATEgGBADggExIBgQA4IBMSAYEAOCATEgGBADggExIBgQA4IBMSAYEAOCATEgGBADggExIAYUAQNiQDAgBgQDYkAwIAYEA2JAMCAGBANiQDAgBgQDYkAwIAYEA2JAMCAGBANiQDAgBgQDYkAwINMD5qmGKQbEgBgQDIgBwYAYEAyIAcGAGBC+DPgAgjDMyGErE9wAAAAASUVORK5CYII=',
    ),
  ),
  _surfacePortrait: (
    size: const Size(126, 180),
    png: base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAH4AAAC0CAYAAABSUJhaAAABT0lEQVR42u3RAQkAQAgEQaMY7dNaS1s8CnOwBW4izMzMzMzMzMzM7PCyXmt/4MGDBw8ePHjw4MGDBw8ePHjwAi/wAi/wAi/wAi/wAi/wAi/wAi/wAg8ePHjw4MGDBw8ePHjw4MGDdyp4gRd4gRd4gRd4gRd4gRd4gRd4gRd48ODBgwcPHjx48ODBgwcPHjx48AIv8AIv8AIv8AIv8AIv8AIv8AIv8AIPHjx48ODBgwcPHjx48ODBg3cseIEXeIEXeIEXeIEXeIEXeIEXeIEXePDgwYMHDx48ePDgwYMHDx48ePACL/ACL/ACL/ACL/ACL/ACL/ACL/ACDx48ePDgwYMHDx48ePDgwYMXeIEXeIEXeIEXeIEXeIEXeIEXeIEXePDgwYMHDx48ePDgwYMHDx48ePACL/ACL/ACL/ACL/ACrz3wZmZmZmZmZmZm9nED6TxkC76z9s8AAAAASUVORK5CYII=',
    ),
  ),
  _surfacePoster: (
    size: const Size(120, 180),
    png: base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAHgAAAC0CAYAAABfTugdAAABTElEQVR42u3aMQ0AIRREQYxAiQd6Slyc+hNADSp+QmCKZ2Cn3dTGt3RvyQiABViABViABViAAQvw482aQwMMGDBgwIAFGDBgwIABAwYMGDBgwAIswIABAwYMGDBgwIAFWD5ZAizAAizAAgxYgAVYgAVYgAUYsAALsAALsAALMGAjABZgARZgARZgAQYswAIswAIswAIMWIAFWIAFWIAFWIABC7AAC7AAC7AAAxZgARZgARZgAQYswAIswAIswAIswIAFWIAFWIAFWIABC7AAC7AAC7AAAzYEYAEWYAEWYAEWYMACLMACLMACLMCABViABViABViABRiwAAuwAAuwAAswYAEWYAEWYAEWYMACLMACLMACLMCxlb+HBhgwYMCAAQswYMCAAQMGDBgwYMCABViAAQMGDBgwYMCAActlR4AFWIAFWIAFGLAA6/A2rszBoPoWxtQAAAAASUVORK5CYII=',
    ),
  ),
};

Future<Uint8List> _surfaceLoader(
  String url, {
  int? targetWidth,
  TmdbImageSize? imageSize,
}) async {
  final key = _surfacePngs.keys.where(url.endsWith).firstOrNull;
  if (key == null) throw StateError('合成艺术图中没有所请求的路径');
  return _surfacePngs[key]!.png;
}

Future<({RawImage image, Rect rect, int sample})> _surfaceHero(
  WidgetTester tester,
) async {
  final area = find.byWidgetPredicate(
    (widget) =>
        widget.key == const ValueKey('detail_wide_backdrop_stage') ||
        widget.key == const ValueKey('detail_portrait_hero_header'),
  );
  final artwork = find.descendant(
    of: area,
    matching: find.byType(DetailManagedImage),
  );
  final raster = find.descendant(of: artwork, matching: find.byType(RawImage));
  for (var i = 0; i < 45; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 16)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    if (artwork.evaluate().length != 1 || raster.evaluate().length != 1) {
      continue;
    }
    final source = tester.widget<DetailManagedImage>(artwork).url;
    final natural = _surfacePngs[source]?.size;
    final image = tester.widget<RawImage>(raster);
    final pixels = image.image;
    if (natural == null ||
        pixels == null ||
        (pixels.width / pixels.height - natural.aspectRatio).abs() > .025) {
      continue;
    }
    final rgba = (await tester.runAsync(() async {
      final data = (await pixels.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      return data.getUint32(
        (pixels.width * (pixels.height ~/ 2) + pixels.width ~/ 2) * 4,
      );
    }))!;
    return (image: image, rect: tester.getRect(raster), sample: rgba);
  }
  fail('详情真实头图区未解出当前艺术图，不能以请求路径替代绘制');
}

Future<List<int>> _surfaceEdgePixels(WidgetTester tester, Rect rect) async {
  final painter = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('portrait_detail_capture')),
  );
  return (await tester.runAsync(() async {
    final image = await painter.toImage();
    try {
      final pixels = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      final y = (rect.top + rect.height * 0.35).floor();
      return [
        for (final x in [rect.left.floor() + 2, rect.right.floor() - 3])
          pixels.getUint32((y * image.width + x) * 4),
      ];
    } finally {
      image.dispose();
    }
  }))!;
}

Future<WorkDetailController> _mountSurfaceWork(
  WidgetTester tester, {
  required KonataPlatform platform,
  required bool posterOnly,
  String landscapePath = _surfaceLandscape,
}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  addTearDown(tester.view.reset);
  final (harness, controller) = (await tester.runAsync(() async {
    final harness = await DetailTestHarness.create();
    await _seedRichWork(
      harness,
      title: '完整海报标题',
      posterPath: _surfacePoster,
      portraitPath: posterOnly ? null : _surfacePortrait,
    );
    final work = (await harness.repository.findWorkById('w_ui_1'))!;
    await harness.repository.upsertWork(
      work.copyWith(
        backdropPath: posterOnly ? null : landscapePath,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    final controller = harness.createController(
      const WorkId.trusted('w_ui_1'),
      platform: platform,
    );
    await controller.load();
    return (harness, controller);
  }))!;
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const ValueKey('portrait_detail_capture'),
      child: wrapDetailTestApp(
        materialHost: true,
        dependencies: harness.buildDependencies(platform: platform),
        child: Material(
          type: MaterialType.transparency,
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: controller,
            imageLoaderOverride: _surfaceLoader,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

void _registerK431SurfaceTests() {
  testWidgets('K431-F08 同作旋转按实际净宽选择横图并保留选集状态', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1219, 812);
    tester.view.padding = const FakeViewPadding(
      left: 12,
      top: 24,
      right: 12,
      bottom: 32,
    );
    final controller = await _mountSurfaceWork(
      tester,
      platform: KonataPlatform.androidTablet,
      posterOnly: false,
    );
    final drawer = find.byType(DetailBottomDrawer);
    final cdTab = find.byKey(const ValueKey('detail_tab_cd'));
    final cdCard = find.byKey(const ValueKey('cd_card_var_ui_cd1'));
    await tester.tap(cdTab);
    await tester.pumpAndSettle();
    final drawerState = tester.state(drawer);
    expect(cdCard, findsOneWidget);

    final actual = <int>[];
    const viewports = [
      Size(1219, 812),
      Size(812, 1219),
      Size(420, 812),
      Size(812, 1219),
      Size(1219, 812),
    ];
    for (final (step, size) in viewports.indexed) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      final hero = await _surfaceHero(tester);
      actual.add(hero.sample);
      if (size.width >= 812) {
        final usableWidth = size.width - 24;
        expect(
          hero.rect.width,
          greaterThan(usableWidth * .8),
          reason: '宽度充足的真实头图不能只是中间手机窄栏：$size',
        );
      }
      expect(tester.state(drawer), same(drawerState));
      expect(cdCard, findsOneWidget);
      expect(controller.bundle?.work.id, 'w_ui_1');
      expect(find.byKey(const Key('series_switcher_capsule')), findsOneWidget);
      expect(tester.takeException(), isNull);
      debugPrint(
        '详情真绘制 第$step步 视口=$size 头图=${hero.rect} 色签=${hero.sample.toRadixString(16)}',
      );
      await _capturePortraitDetail(tester, 'k431-f08-step-$step');
    }
    expect(actual, [
      0x2048E0FF,
      0x2048E0FF,
      0x20C660FF,
      0x2048E0FF,
      0x2048E0FF,
    ], reason: '平板净宽足够的竖横屏均用真实横图，只有窄分屏回到独立竖图');
  });

  testWidgets('K433-F08 横图解码失败时恢复本作品的独立竖图', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(812, 1219);
    tester.view.padding = const FakeViewPadding(
      left: 12,
      top: 24,
      right: 12,
      bottom: 32,
    );
    await _mountSurfaceWork(
      tester,
      platform: KonataPlatform.androidTablet,
      posterOnly: false,
      landscapePath: '/k433-broken-horizontal.png',
    );
    final hero = await _surfaceHero(tester);
    expect(hero.sample, 0x20C660FF, reason: '横图失效不可跳过作品独立竖图');
    expect(find.byKey(const Key('detail_primary_play_button')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final posterOnly in [true, false]) {
    testWidgets('手机竖屏首图实际铺到左右边缘并保留画面比例 $posterOnly', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
      await _mountSurfaceWork(
        tester,
        platform: KonataPlatform.androidPhone,
        posterOnly: posterOnly,
      );
      final hero = await _surfaceHero(tester);
      final raster = hero.image.image!;
      final src = Size(raster.width.toDouble(), raster.height.toDouble());
      final fit = applyBoxFit(hero.image.fit!, src, hero.rect.size);
      expect(hero.image.fit, BoxFit.cover);
      expect(
        fit.source.aspectRatio,
        closeTo(fit.destination.aspectRatio, .005),
      );
      expect(hero.rect.left, closeTo(0, 1));
      expect(hero.rect.right, closeTo(390, 1));
      final [left, right] = await _surfaceEdgePixels(tester, hero.rect);
      expect(left, right);
      final red = (left >> 24) & 255;
      final green = (left >> 16) & 255;
      final blue = (left >> 8) & 255;
      // 比较遮罩合成后的颜色，边缘像素仍应属于实际绘制的海报或竖图。
      expect(posterOnly ? blue - red : green - red, greaterThan(32));
      expect(find.text('完整海报标题'), findsOneWidget);
      await _capturePortraitDetail(
        tester,
        posterOnly ? 'phone-poster-bleed' : 'phone-portrait-bleed',
      );
      expect(tester.takeException(), isNull);
    });
  }
}

void main() {
  _registerK431SurfaceTests();
  for (final (name, viewport, platform, scale, dark) in const [
    ('390-2x', Size(390, 844), KonataPlatform.androidPhone, 2.0, true),
    ('320-1x', Size(320, 700), KonataPlatform.androidPhone, 1.0, false),
    ('780-1x', Size(780, 390), KonataPlatform.androidPhone, 1.0, true),
    ('580-2x', Size(580, 700), KonataPlatform.windows, 2.0, false),
    ('1440-1x', Size(1440, 900), KonataPlatform.windows, 1.0, true),
    ('813-2x', Size(813, 1219), KonataPlatform.androidTablet, 2.0, true),
    ('1280-1x', Size(1280, 800), KonataPlatform.androidTablet, 1.0, false),
  ]) {
    testWidgets('详情管理系列长名完整且操作可达 $name', (tester) async {
      debugDefaultTargetPlatformOverride = platform == KonataPlatform.windows
          ? TargetPlatform.windows
          : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = viewport;
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      if (Platform.environment['KONATA_DETAIL_CAPTURE'] != null) {
        await tester.runAsync(() async {
          final font = FontLoader('KonataNotoCJK')
            ..addFont(
              File(
                '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
              ).readAsBytes().then(ByteData.sublistView),
            );
          await font.load();
          final iconPath = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
          if (iconPath != null) {
            final icons = FontLoader(
              'MaterialIcons',
            )..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
            await icons.load();
          }
        });
      }
      const longTitle = '少女终末旅行：在漫长冬夜寻找废墟都市中的微光与希望特别纪念篇';
      const secondTitle = '少女终末旅行 · 特别纪念篇';
      final (harness, ctrl) = (await tester.runAsync(() async {
        final harness = await DetailTestHarness.create();
        await _seedRichWork(harness, title: longTitle);
        final ctrl = harness.createController(
          const WorkId.trusted('w_ui_1'),
          platform: platform,
        );
        await ctrl.load();
        return (harness, ctrl);
      }))!;
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('portrait_detail_capture'),
          child: wrapDetailTestApp(
            materialHost: true,
            dark: dark,
            dependencies: harness.buildDependencies(platform: platform),
            child: Material(
              type: MaterialType.transparency,
              child: WorkDetailPage(
                workId: const WorkId.trusted('w_ui_1'),
                controllerOverride: ctrl,
                imageLoaderOverride: createStubImageLoader(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final play = find.byKey(const Key('detail_primary_play_button'));
      final series = find.byKey(const Key('series_switcher_capsule'));
      final playVisual = find.descendant(
        of: play,
        matching: find.byType(AnimatedContainer),
      );
      final seriesVisual = find.descendant(
        of: series,
        matching: find.byType(KonataGlassPanel),
      );
      final playDecoration =
          tester.widget<AnimatedContainer>(playVisual).decoration!
              as BoxDecoration;
      expect(
        playDecoration.borderRadius,
        tester.widget<KonataGlassPanel>(seriesVisual).corners,
      );
      expect(
        tester.getSize(playVisual).height,
        closeTo(tester.getSize(seriesVisual).height, .1),
      );
      expect(
        tester.getCenter(playVisual).dy,
        closeTo(tester.getCenter(seriesVisual).dy, .1),
      );
      await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
      await tester.pumpAndSettle();
      const labels = [
        '重新抓取数据',
        '手动编辑信息',
        '手动精确匹配',
        '管理系列编组',
        '并入其他作品',
        '编辑封面海报',
        '编辑横版背景',
        '编辑标题徽标',
        '移除这部作品',
      ];
      Finder menuLabel(String label) => find.descendant(
        of: find.byType(KonataPopoverOptionTile),
        matching: find.text(label),
      );
      await _capturePortraitDetail(tester, 'detail-menu-$name');
      for (final label in labels) {
        final item = menuLabel(label);
        await tester.ensureVisible(item);
        await tester.pumpAndSettle();
        expect(
          tester.renderObject<RenderParagraph>(item).didExceedMaxLines,
          isFalse,
          reason: '管理操作完整显示：$label',
        );
        final row = find.ancestor(
          of: item,
          matching: find.byType(KonataPopoverOptionTile),
        );
        final rowBounds = tester.getRect(row);
        final labelBounds = tester.getRect(item);
        expect(
          rowBounds.contains(labelBounds.topLeft) &&
              rowBounds.contains(
                labelBounds.bottomRight - const Offset(.01, .01),
              ),
          isTrue,
        );
        final paragraph = tester.renderObject<RenderParagraph>(item);
        for (var i = 0; i < label.length; i++) {
          expect(
            paragraph.getBoxesForSelection(
              TextSelection(baseOffset: i, extentOffset: i + 1),
            ),
            isNotEmpty,
          );
        }
        expect(item.hitTestable(), findsOneWidget);
      }
      final manage = menuLabel('管理系列编组');
      await tester.ensureVisible(manage);
      await tester.pumpAndSettle();
      await tester.tap(manage);
      await tester.pumpAndSettle();
      final dialog = find.byType(SeriesManageDialog);
      expect(dialog, findsOneWidget);
      Finder member(String name) =>
          find.descendant(of: dialog, matching: find.text(name));
      final title = member(longTitle);
      final other = member(secondTitle);
      await _capturePortraitDetail(tester, 'series-manage-$name');
      final paragraph = tester.renderObject<RenderParagraph>(title);
      debugPrint(
        '系列管理 $name 标题=${tester.getRect(title)} 省略=${paragraph.didExceedMaxLines}',
      );
      expect(paragraph.didExceedMaxLines, isFalse, reason: '系列作品长名不得省略');
      for (var i = 0; i < longTitle.length; i++) {
        expect(
          paragraph.getBoxesForSelection(
            TextSelection(baseOffset: i, extentOffset: i + 1),
          ),
          isNotEmpty,
        );
      }
      expect(tester.takeException(), isNull);
      Finder rowOf(Finder name) => find
          .ancestor(of: name, matching: find.byType(KonataSurfaceCard))
          .first;
      Finder action(Finder row, String tooltip) => find.descendant(
        of: row,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is KonataCapsuleIconButton && widget.tooltip == tooltip,
        ),
      );
      final list = find.descendant(of: dialog, matching: find.byType(ListView));
      final listController = tester.widget<ListView>(list).controller!;
      final scrollable = find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first;
      final row = rowOf(title);
      final field = find.descendant(
        of: row,
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(field);
      await tester.pumpAndSettle();
      await tester.enterText(field, '纪念篇');
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      final titleBounds = tester.getRect(title);
      expect(titleBounds.overlaps(tester.getRect(field)), isFalse);
      final down = action(row, '下移');
      await tester.ensureVisible(down);
      await tester.pumpAndSettle();
      expect(down.hitTestable(), findsOneWidget);
      if (platform != KonataPlatform.windows) {
        expect(tester.getSize(down).shortestSide, greaterThanOrEqualTo(48));
      }
      await tester.tap(down);
      await tester.pumpAndSettle();
      listController.jumpTo(0);
      await tester.pumpAndSettle();
      final firstCard = find
          .descendant(of: dialog, matching: find.byType(KonataSurfaceCard))
          .first;
      expect(find.descendant(of: firstCard, matching: other), findsOneWidget);
      await tester.scrollUntilVisible(title, 100, scrollable: scrollable);
      await tester.pumpAndSettle();
      final moved = rowOf(title);
      expect(
        tester
            .widget<EditableText>(
              find.descendant(of: moved, matching: find.byType(EditableText)),
            )
            .controller
            .text,
        '纪念篇',
      );
      final up = action(moved, '上移');
      await tester.ensureVisible(up);
      await tester.pumpAndSettle();
      expect(up.hitTestable(), findsOneWidget);
      await tester.tap(up);
      await tester.pumpAndSettle();
      listController.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.descendant(of: firstCard, matching: title), findsOneWidget);
      final save = find.descendant(of: dialog, matching: find.text('保存系列编组'));
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      expect(save.hitTestable(), findsOneWidget);
      await tester.tap(save);
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      final saved = await tester.runAsync(
        () => harness.repository.findWorkById('w_ui_1'),
      );
      expect(saved?.seriesId, 'ser_ui');
      expect(saved?.seriesLabel, '纪念篇');
      expect(saved?.seriesOrder, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('平板竖屏无可用头图时不保留无意义原画占位', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(813, 1219);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
    addTearDown(tester.view.reset);
    if (Platform.environment['KONATA_DETAIL_CAPTURE'] != null) {
      await tester.runAsync(() async {
        final font = FontLoader('KonataNotoCJK')
          ..addFont(
            File(
              '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
            ).readAsBytes().then(ByteData.sublistView),
          );
        await font.load();
        final iconPath = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
        if (iconPath != null) {
          final icons = FontLoader('MaterialIcons')
            ..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
          await icons.load();
        }
      });
    }
    final (portraitBytes, posterBytes) = (await tester.runAsync(
      () async => (
        await _portraitFixtureBytes(const Color(0xFF6786B7)),
        await _portraitFixtureBytes(const Color(0xFFAB7286)),
      ),
    ))!;
    const portraitPath = '/ui02-2-portrait.png';
    const posterPath = '/ui02-2-poster.png';
    const missingPortrait = '/ui02-2-missing-portrait.png';
    const missingPoster = '/ui02-2-missing-poster.png';
    Future<Uint8List> loader(
      String url, {
      int? targetWidth,
      TmdbImageSize? imageSize,
    }) async {
      if (url.contains('ui02-2-missing')) throw StateError('模拟图像不可用');
      if (url.contains('ui02-2-portrait')) return portraitBytes;
      return posterBytes;
    }

    final measurements =
        <
          String,
          ({Rect info, Rect hero, Rect back, Rect play, Rect drawer, Rect card})
        >{};
    for (final (name, portrait, poster, enabled, imageKey) in const [
      (
        'portrait',
        portraitPath,
        posterPath,
        true,
        'detail_portrait_hero_artwork',
      ),
      (
        'poster',
        null,
        posterPath,
        true,
        'detail_portrait_hero_poster_fallback',
      ),
      ('disabled', portraitPath, posterPath, false, null),
      ('empty', null, null, true, null),
      (
        'fallback',
        missingPortrait,
        posterPath,
        true,
        'detail_portrait_hero_poster_fallback',
      ),
      ('failed', missingPortrait, missingPoster, true, null),
    ]) {
      final (harness, ctrl) = (await tester.runAsync(() async {
        final harness = await DetailTestHarness.create();
        await _seedRichWork(
          harness,
          portraitPath: portrait,
          posterPath: poster,
        );
        DetailDisplayPreferencesStore(
          harness.scopedPrefs,
        ).setShowMainHeroBackdrop(enabled);
        final ctrl = harness.createController(
          const WorkId.trusted('w_ui_1'),
          platform: KonataPlatform.androidTablet,
        );
        await ctrl.load();
        return (harness, ctrl);
      }))!;
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('portrait_detail_capture'),
          child: wrapDetailTestApp(
            materialHost: true,
            dependencies: harness.buildDependencies(
              platform: KonataPlatform.androidTablet,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: WorkDetailPage(
                workId: const WorkId.trusted('w_ui_1'),
                controllerOverride: ctrl,
                imageLoaderOverride: loader,
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      final header = find.byKey(const ValueKey('detail_portrait_hero_header'));
      final info = find.byType(DetailHeroInfo);
      final back = find.byKey(const ValueKey('detail_back_button'));
      final play = find.byKey(const Key('detail_primary_play_button'));
      final drawer = find.byType(DetailBottomDrawer);
      final episodes = find.byKey(const ValueKey('detail_tab_episodes'));
      expect(header, findsOneWidget);
      expect(play, findsOneWidget);
      expect(find.byKey(const Key('series_switcher_capsule')), findsOneWidget);
      expect(find.byKey(const ValueKey('detail_tab_extras')), findsOneWidget);
      expect(find.byKey(const ValueKey('detail_tab_cd')), findsOneWidget);
      await tester.tap(episodes);
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey('episode_card_ep_ui_1'));
      expect(card, findsOneWidget);
      final bounds = (
        info: tester.getRect(info),
        hero: tester.getRect(header),
        back: tester.getRect(back),
        play: tester.getRect(play),
        drawer: tester.getRect(drawer),
        card: tester.getRect(card),
      );
      measurements[name] = bounds;
      String artworkGeometry = '无已解码头图';
      if (imageKey != null) {
        final art = find.byKey(ValueKey(imageKey));
        expect(art, findsOneWidget);
        final raw = find.descendant(of: art, matching: find.byType(RawImage));
        expect(raw, findsOneWidget);
        final decoded = tester.widget<RawImage>(raw);
        expect(decoded.image, isNotNull);
        final natural = Size(
          decoded.image!.width.toDouble(),
          decoded.image!.height.toDouble(),
        );
        expect(natural.aspectRatio, closeTo(2 / 3, .001));
        final fitted = applyBoxFit(
          decoded.fit ?? BoxFit.contain,
          natural,
          tester.getSize(raw),
        );
        artworkGeometry =
            '原图=${natural.width}×${natural.height} 容器=${tester.getSize(raw)} 适配源=${fitted.source} 适配目标=${fitted.destination}';
      }
      debugPrint(
        '详情几何 样本=$name 视口=813×1219 安全区=0/24/0/32 字号=1× 头图=${bounds.hero} 信息顶=${bounds.info.top} 返回底=${bounds.back.bottom} 播放顶=${bounds.play.top} 抽屉顶=${bounds.drawer.top} 首卡顶=${bounds.card.top} $artworkGeometry',
      );
      await _capturePortraitDetail(tester, name);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
    final art = measurements['portrait']!;
    for (final name in ['disabled', 'empty', 'failed']) {
      final neutral = measurements[name]!;
      expect(
        neutral.info.top - neutral.back.bottom,
        lessThanOrEqualTo(38),
        reason: '无可用头图时仅保留顶部操作区避让：$name',
      );
      expect(
        neutral.hero.bottom,
        lessThanOrEqualTo(neutral.info.bottom),
        reason: '无图头部不能撑开信息区下方：$name',
      );
      expect(
        art.drawer.top - neutral.drawer.top,
        closeTo(
          (art.hero.bottom > art.info.bottom
                  ? art.hero.bottom
                  : art.info.bottom) -
              neutral.info.bottom,
          1,
        ),
        reason: '抽屉应随信息区同步上移：$name',
      );
      expect(
        art.card.top - neutral.card.top,
        closeTo(
          (art.hero.bottom > art.info.bottom
                  ? art.hero.bottom
                  : art.info.bottom) -
              neutral.info.bottom,
          1,
        ),
      );
    }
    expect(measurements['fallback']!.hero, measurements['poster']!.hero);
  });
  testWidgets('平板大字详情首次打开首屏主操作可达', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(813, 1219);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    if (Platform.environment['KONATA_DETAIL_CAPTURE'] != null) {
      await tester.runAsync(() async {
        final font = FontLoader('KonataNotoCJK')
          ..addFont(
            File(
              '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
            ).readAsBytes().then(ByteData.sublistView),
          );
        await font.load();
        final iconPath = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
        if (iconPath != null) {
          final icons = FontLoader('MaterialIcons')
            ..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
          await icons.load();
        }
      });
    }
    const longTitle = '少女终末旅行：在漫长冬夜寻找废墟都市中的微光与希望特别纪念篇';
    final bytes = (await tester.runAsync(
      () => _portraitFixtureBytes(const Color(0xFF6786B7)),
    ))!;
    for (final enabled in [true, false]) {
      final (harness, ctrl) = (await tester.runAsync(() async {
        final harness = await DetailTestHarness.create();
        await _seedRichWork(
          harness,
          title: longTitle,
          portraitPath: '/large-text-portrait.png',
        );
        DetailDisplayPreferencesStore(
          harness.scopedPrefs,
        ).setShowMainHeroBackdrop(enabled);
        final ctrl = harness.createController(
          const WorkId.trusted('w_ui_1'),
          platform: KonataPlatform.androidTablet,
        );
        await ctrl.load();
        return (harness, ctrl);
      }))!;
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('portrait_detail_capture'),
          child: wrapDetailTestApp(
            materialHost: true,
            dependencies: harness.buildDependencies(
              platform: KonataPlatform.androidTablet,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: WorkDetailPage(
                workId: const WorkId.trusted('w_ui_1'),
                controllerOverride: ctrl,
                imageLoaderOverride: (url, {targetWidth, imageSize}) async =>
                    bytes,
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      final stage = find.byKey(const ValueKey('detail_scrollable_stage'));
      final scroll = tester.widget<SingleChildScrollView>(stage).controller!;
      expect(scroll.offset, 0);
      final artwork = find.byKey(
        const ValueKey('detail_portrait_hero_artwork'),
      );
      if (enabled) {
        final raw = find.descendant(
          of: artwork,
          matching: find.byType(RawImage),
        );
        expect(tester.widget<RawImage>(raw).image, isNotNull);
      } else {
        expect(artwork, findsNothing);
      }
      final title = find.text(longTitle);
      final text = tester.widget<Text>(title);
      final paragraph = tester.renderObject<RenderParagraph>(title);
      final back = find.byKey(const ValueKey('detail_back_button'));
      final meta = find.byKey(const ValueKey('detail_hero_metadata'));
      final play = find.byKey(const Key('detail_primary_play_button'));
      final series = find.byKey(const Key('series_switcher_capsule'));
      final drawer = find.byType(DetailBottomDrawer);
      final tab = find.byKey(const ValueKey('detail_tab_episodes'));
      final card = find.byKey(const ValueKey('episode_card_ep_ui_1'));
      final titleBounds = tester.getRect(title);
      final metaBounds = tester.getRect(meta);
      const safe = Rect.fromLTRB(0, 24, 813, 1187);
      final bounds = <String, Finder>{
        '返回': back,
        '标题': title,
        '元信息': meta,
        '播放': play,
        '系列': series,
        '内容区': drawer,
        '正片分类': tab,
        if (card.evaluate().isNotEmpty) '首卡': card,
      };
      final visible = StringBuffer();
      for (var i = 0; i < longTitle.length; i++) {
        final boxes = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: i, extentOffset: i + 1),
        );
        if (boxes.isNotEmpty) visible.write(longTitle[i]);
      }
      debugPrint(
        '首屏 头图=$enabled 偏移=${scroll.offset} 标题最大行数=${text.maxLines} 省略=${paragraph.didExceedMaxLines} 可见字符=$visible',
      );
      for (final entry in bounds.entries) {
        debugPrint(
          '首屏 头图=$enabled ${entry.key}=${tester.getRect(entry.value)} 命中=${entry.value.hitTestable().evaluate().isNotEmpty}',
        );
      }
      await _capturePortraitDetail(
        tester,
        enabled ? 'large-text-artwork-zero' : 'large-text-disabled-zero',
      );
      expect(text.overflow, TextOverflow.ellipsis);
      expect(paragraph.didExceedMaxLines, isFalse);
      expect(visible.toString(), longTitle);
      expect(titleBounds.bottom, lessThanOrEqualTo(metaBounds.top));
      expect(metaBounds.bottom, lessThanOrEqualTo(tester.getRect(play).top));
      expect(titleBounds.overlaps(tester.getRect(back)), isFalse);
      for (final target in [back, title, meta, play, series]) {
        final rect = tester.getRect(target);
        expect(
          safe.contains(rect.topLeft) &&
              safe.contains(rect.bottomRight - const Offset(.01, .01)),
          isTrue,
          reason: '平板首屏应完整显示主信息与操作：$target',
        );
      }
      for (final target in [back, play, series, tab]) {
        expect(target.hitTestable(), findsOneWidget);
      }
      expect(scroll.offset, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });
  testWidgets('平板长标题大字与头图开关保留抽屉分类并可滚动', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(813, 1219);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final scan = DetailTabContribution(
      id: 'mock_scan_viewer',
      label: '模拟扫图',
      iconKey: 'scan_viewer',
      order: 40,
      isVisibleForWork: (_) async => true,
      viewBuilder: (_) => const SizedBox(height: 100, child: Text('模拟扫图内容')),
    );
    const longTitle = '少女终末旅行：在漫长冬夜寻找废墟都市中的微光与希望特别纪念篇';
    final (harness, ctrl) = (await tester.runAsync(() async {
      final harness = await DetailTestHarness.create();
      await _seedRichWork(
        harness,
        title: longTitle,
        portraitPath: '/large-text-portrait.png',
      );
      final ctrl = harness.createController(
        const WorkId.trusted('w_ui_1'),
        platform: KonataPlatform.androidTablet,
        detailTabs: [scan],
      );
      await ctrl.load();
      return (harness, ctrl);
    }))!;
    final loader = createStubImageLoader();
    await tester.pumpWidget(
      wrapDetailTestApp(
        materialHost: true,
        dependencies: harness.buildDependencies(
          platform: KonataPlatform.androidTablet,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: ctrl,
            imageLoaderOverride: loader,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final drawer = find.byType(DetailBottomDrawer);
    final drawerState = tester.state(drawer);
    final play = find.byKey(const Key('detail_primary_play_button'));
    final series = find.byKey(const Key('series_switcher_capsule'));
    final hero = find.byKey(const ValueKey('detail_portrait_hero_header'));
    final prefs = DetailDisplayPreferencesStore(harness.scopedPrefs);
    Future<void> toggle(bool value) async {
      await tester.runAsync(() async {
        prefs.setShowMainHeroBackdrop(value);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pumpAndSettle();
    }

    final artHeight = tester.getSize(hero).height;
    await toggle(false);
    expect(tester.getSize(hero).height, 112);
    expect(find.text(longTitle), findsOneWidget);
    await tester.ensureVisible(play);
    await tester.pumpAndSettle();
    expect(play.hitTestable(), findsOneWidget);
    expect(series.hitTestable(), findsOneWidget);
    final cd = find.byKey(const ValueKey('detail_tab_cd'));
    await tester.ensureVisible(cd);
    await tester.pumpAndSettle();
    await tester.tap(cd);
    await tester.pumpAndSettle();
    final cdCard = find.byKey(const ValueKey('cd_card_var_ui_cd1'));
    expect(cdCard, findsOneWidget);
    await toggle(true);
    expect(tester.getSize(hero).height, artHeight);
    expect(tester.state(drawer), same(drawerState));
    expect(cdCard, findsOneWidget);
    await toggle(false);
    for (final key in [
      'detail_tab_episodes',
      'detail_tab_extras',
      'detail_tab_mock_scan_viewer',
    ]) {
      final tab = find.byKey(ValueKey(key));
      await tester.ensureVisible(tab);
      await tester.pumpAndSettle();
      expect(tab.hitTestable(), findsOneWidget);
      await tester.tap(tab);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    expect(find.text('模拟扫图内容'), findsOneWidget);
    final synopsis = find.byKey(const Key('detail_portrait_synopsis_section'));
    await tester.ensureVisible(synopsis);
    await tester.pumpAndSettle();
    expect(synopsis.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('详情舞台按净视口临界点切换并避开不对称安全区', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 700);
    tester.view.padding = const FakeViewPadding(
      left: 52,
      top: 24,
      right: 64,
      bottom: 40,
    );
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final (harness, ctrl) = (await tester.runAsync(() async {
      final harness = await DetailTestHarness.create();
      await _seedRichWork(harness);
      final ctrl = harness.createController(
        const WorkId.trusted('w_ui_1'),
        platform: KonataPlatform.androidTablet,
      );
      await ctrl.load();
      return (harness, ctrl);
    }))!;
    await tester.pumpWidget(
      wrapDetailTestApp(
        materialHost: true,
        dependencies: harness.buildDependencies(
          platform: KonataPlatform.androidTablet,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: ctrl,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final wide = find.byKey(
      const ValueKey<String>('detail_wide_backdrop_stage'),
    );
    final portrait = find.byKey(
      const ValueKey<String>('detail_scrollable_stage'),
    );
    final drawer = find.byType(DetailBottomDrawer);
    final cdTab = find.byKey(const ValueKey('detail_tab_cd'));
    final cdCard = find.byKey(const ValueKey('cd_card_var_ui_cd1'));
    final play = find.byKey(const Key('detail_primary_play_button'));

    void expectSafeGeometry() {
      final bounds = tester.getRect(drawer);
      expect(bounds.left, greaterThanOrEqualTo(52.0));
      expect(
        bounds.right,
        lessThanOrEqualTo(tester.view.physicalSize.width - 64),
      );
      expect(tester.getRect(play).left, greaterThanOrEqualTo(52.0));
      if (wide.evaluate().isNotEmpty) {
        expect(
          bounds.bottom,
          lessThanOrEqualTo(tester.view.physicalSize.height - 40),
        );
      }
    }

    expect(wide, findsOneWidget);
    expectSafeGeometry();
    await tester.tap(cdTab);
    await tester.pumpAndSettle();
    final state = tester.state(drawer);
    expect(cdCard, findsOneWidget);

    for (final (size, scale, useWide) in [
      (const Size(876, 588), 1.0, true),
      (const Size(875, 588), 1.0, false),
      (const Size(876, 587), 1.0, false),
      (const Size(876, 588), 1.0, true),
      (const Size(996, 668), 2.0, true),
      (const Size(995, 668), 2.0, false),
      (const Size(996, 667), 2.0, false),
      (const Size(1024, 700), 1.0, true),
    ]) {
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await tester.pumpAndSettle();
      expect(
        useWide ? wide : portrait,
        findsOneWidget,
        reason: '$size / $scale',
      );
      expect(useWide ? portrait : wide, findsNothing);
      expect(tester.state(drawer), same(state));
      expect(cdCard, findsOneWidget);
      expectSafeGeometry();
      expect(tester.takeException(), isNull, reason: '$size / $scale');
    }
  });

  testWidgets('详情宽窄布局切换保留当前抽屉分类和组件身份', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final (harness, ctrl) = (await tester.runAsync(() async {
      final harness = await DetailTestHarness.create();
      await _seedRichWork(harness);
      final ctrl = harness.createController(
        const WorkId.trusted('w_ui_1'),
        platform: KonataPlatform.windows,
      );
      await ctrl.load();
      return (harness, ctrl);
    }))!;
    await tester.pumpWidget(
      wrapDetailTestApp(
        dependencies: harness.buildDependencies(
          platform: KonataPlatform.windows,
        ),
        child: WorkDetailPage(
          workId: const WorkId.trusted('w_ui_1'),
          controllerOverride: ctrl,
          imageLoaderOverride: createStubImageLoader(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final wide = find.byKey(
      const ValueKey<String>('detail_wide_backdrop_stage'),
    );
    final portrait = find.byKey(
      const ValueKey<String>('detail_scrollable_stage'),
    );
    final cdTab = find.byKey(const ValueKey('detail_tab_cd'));
    final cdCard = find.byKey(const ValueKey('cd_card_var_ui_cd1'));
    expect(wide, findsOneWidget);
    await tester.tap(cdTab);
    await tester.pumpAndSettle();
    expect(cdCard, findsOneWidget);
    final drawer = tester.state(find.byType(DetailBottomDrawer));
    for (final size in [const Size(560, 800), const Size(1280, 800)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(size.width < 760 ? portrait : wide, findsOneWidget);
      expect(tester.state(find.byType(DetailBottomDrawer)), same(drawer));
      expect(cdCard, findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester.tap(cdTab);
    await tester.pumpAndSettle();
    expect(cdCard, findsNothing);
  });

  for (final light in [false, true]) {
    testWidgets('详情管理菜单文字与图标的左右视觉留白对称：$light', (tester) async {
      DetailBuiltInGearAction? selected;
      await tester.pumpWidget(
        MaterialApp(
          theme: light ? KonataTheme.lightTheme() : KonataTheme.darkTheme(),
          home: Align(
            alignment: Alignment.topRight,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: DetailGearMenu(
                onBuiltInAction: (action) => selected = action,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
      await tester.pumpAndSettle();
      final label = find.text('重新抓取数据');
      final row = find.ancestor(of: label, matching: find.byType(Row)).first;
      final icon = find.descendant(of: row, matching: find.byType(Icon));
      final panel = find
          .ancestor(of: label, matching: find.byType(ClipRRect))
          .first;
      final context = tester.element(label);
      final text = tester.widget<Text>(label);
      final painter = TextPainter(
        text: TextSpan(
          text: text.data,
          style: DefaultTextStyle.of(context).style.merge(text.style),
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      final bounds = tester.getRect(panel);
      final leading = tester.getRect(icon).left - bounds.left;
      final trailing = bounds.right - tester.getRect(label).left - width;
      expect(leading, greaterThan(0));
      expect(trailing, closeTo(leading, 1.5), reason: '六字菜单项两侧留白相等');
      await tester.tap(label);
      await tester.pumpAndSettle();
      expect(selected, DetailBuiltInGearAction.rescrape);
      expect(label, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  group('WorkDetailPage 动态扩展挂载与交互路由', () {
    late DetailTestHarness harness;
    late WorkDetailController ctrl;
    final invokedActionWorkIds = <WorkId>[];
    final builtTabWorkIds = <WorkId>[];
    late DetailTabContribution visibleTab;
    late DetailTabContribution hiddenTab;
    late DetailActionContribution primaryAction;

    setUp(() async {
      invokedActionWorkIds.clear();
      builtTabWorkIds.clear();
      harness = await DetailTestHarness.create();
      await _seedRichWork(harness);

      visibleTab = DetailTabContribution(
        id: 'mock_scan_viewer',
        label: '模拟扫图',
        iconKey: 'scan_viewer',
        order: 40,
        isVisibleForWork: (workId) async => workId.value == 'w_ui_1',
        viewBuilder: (slotCtx) {
          final resolvedId = slotCtx.workId!;
          builtTabWorkIds.add(resolvedId);
          return Center(
            key: const ValueKey<String>('mock_scan_tab_body'),
            child: Text('外部挂载扫图视图 · ${resolvedId.value}'),
          );
        },
      );
      hiddenTab = DetailTabContribution(
        id: 'mock_hidden_tab',
        label: '隐藏扩展页',
        iconKey: 'folder',
        order: 50,
        isVisibleForWork: (_) async => false,
        viewBuilder: (_) => const SizedBox.shrink(),
      );
      primaryAction = DetailActionContribution(
        id: 'mock_primary_action',
        label: '扩展动作',
        iconKey: 'external',
        placement: DetailActionPlacement.primaryBar,
        order: 10,
        isEnabledForWork: (workId) async => workId.value == 'w_ui_1',
        onInvoke: (slotCtx) async {
          invokedActionWorkIds.add(slotCtx.workId!);
        },
      );

      ctrl = harness.createController(
        const WorkId.trusted('w_ui_1'),
        detailTabs: <DetailTabContribution>[visibleTab, hiddenTab],
        detailActions: <DetailActionContribution>[primaryAction],
      );
      await ctrl.load();
    });

    testWidgets('选集右键接力默认外部播放器并持久化真实进度', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final relay = _FakeVideoRelay();
      var prepares = 0;
      await harness.repository.recordPlayback(
        PlaybackRecord(
          id: 'w_ui_1::ep_ui_1',
          workId: 'w_ui_1',
          episodeId: 'ep_ui_1',
          variantId: 'var_ui_1',
          playedAt: DateTime.utc(2025),
          positionSeconds: 320,
          durationSeconds: 1450,
          sourceType: MediaSourceKind.local,
          seasonNumber: 1,
          episodeNumber: 1,
          episodeTitle: '第一集',
        ),
      );
      await tester.pumpWidget(
        wrapDetailTestApp(
          dependencies: harness.buildDependencies(
            desktopRelayGateway: relay,
            prepareExternalVideo: () async {
              prepares++;
            },
          ),
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: ctrl,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('detail_tab_episodes')));
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey('episode_card_ep_ui_1'));
      Future<void> clickExternal() async {
        await tester.tapAt(
          tester.getCenter(card),
          buttons: kSecondaryMouseButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('episode_menu_external_play')),
        );
        await tester.pumpAndSettle();
      }

      await clickExternal();
      expect(relay.calls, 0);
      expect(prepares, 0);
      relay.configured = true;
      await clickExternal();
      expect(relay.calls, 1);
      expect(prepares, 1);
      expect(relay.target, 'default');
      expect(relay.start, 320);
      expect(relay.variant?.value, 'var_ui_1');
      expect(harness.navigator.videoPlayerCalls, isEmpty);
      await relay.progress!(500, 1450, isFinal: false);
      await tester.pumpAndSettle();
      final saved = await harness.repository.getPlaybacksByWork('w_ui_1');
      expect(saved.single.positionSeconds, 500);
      expect(saved.single.isCompleted, isFalse);
      await relay.progress!(1400, 1450, isFinal: true);
      await tester.pumpAndSettle();
      expect(
        (await harness.repository.getPlaybacksByWork(
          'w_ui_1',
        )).single.isCompleted,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    });

    test('标记单集保留既有播放记录与实际版本且不修改其他集', () async {
      final ep = (await harness.repository.getEpisodesByWork(
        'w_ui_1',
      )).firstWhere((e) => e.id == 'ep_ui_2');
      await harness.repository.recordPlayback(
        PlaybackRecord(
          id: 'existing-record',
          workId: 'w_ui_1',
          episodeId: ep.id,
          variantId: 'var_ui_2',
          seasonNumber: 1,
          episodeNumber: 2,
          episodeTitle: '第二集',
          sourceType: MediaSourceKind.local,
          playedAt: DateTime.utc(2025),
          positionSeconds: 320,
          durationSeconds: 1450,
        ),
      );
      final completion = harness.domainEventBus
          .on<EpisodeCompletionChangedEvent>()
          .first;
      final marked = await ctrl.markEpisodeWatched(ep);
      final event = await completion;
      expect(event.workId.value, 'w_ui_1');
      expect(event.episodeId.value, ep.id);
      expect(event.completed, isTrue);
      expect(marked.id, 'existing-record');
      expect(marked.positionSeconds, 320);
      expect(marked.durationSeconds, 1450);
      expect(marked.isCompleted, isTrue);
      final again = await ctrl.markEpisodeWatched(ep);
      expect(again.id, marked.id);
      expect(again.playedAt, marked.playedAt);
      final saved = await harness.repository.getPlaybacksByWork('w_ui_1');
      expect(saved.length, 1);
      expect(saved.single.episodeId, ep.id);
      expect(saved.single.isCompleted, isTrue);
      expect(saved.single.durationSeconds, 1450);
    });

    test('批量已看保留实际版本与断点，跳过未映射分集和特典', () async {
      await harness.repository.upsertEpisode(
        const Episode(
          id: 'ep_unmapped',
          workId: 'w_ui_1',
          seasonNumber: 1,
          episodeNumber: 4,
          category: EpisodeCategory.main,
        ),
      );
      await harness.repository.upsertMediaVariant(
        const MediaVariant(
          id: 'var_ui_2_alt',
          workId: 'w_ui_1',
          episodeId: 'ep_ui_2',
          sourceId: 'src_ui',
          relativePath: 'Main/Alt/02.mkv',
          fileName: '02.mkv',
          fileSize: 1024,
        ),
      );
      final previouslyCompleted = await ctrl.markEpisodeWatched(
        (await harness.repository.getEpisodesByWork(
          'w_ui_1',
        )).firstWhere((episode) => episode.id == 'ep_ui_3'),
      );
      await harness.repository.recordPlayback(
        PlaybackRecord(
          id: 'real-alt-history',
          workId: 'w_ui_1',
          episodeId: 'ep_ui_2',
          variantId: 'var_ui_2_alt',
          seasonNumber: 1,
          episodeNumber: 2,
          episodeTitle: '第二集',
          sourceType: MediaSourceKind.local,
          playedAt: DateTime.utc(2025),
          positionSeconds: 320,
          durationSeconds: 1450,
        ),
      );
      final completions = <EpisodeCompletionChangedEvent>[];
      final subscription = harness.domainEventBus
          .on<EpisodeCompletionChangedEvent>()
          .listen(completions.add);
      addTearDown(subscription.cancel);

      await ctrl.markAllMainEpisodesWatched();
      await Future<void>.delayed(Duration.zero);
      final records = {
        for (final record in await harness.repository.getPlaybacksByWork(
          'w_ui_1',
        ))
          record.episodeId: record,
      };
      expect(records.keys, unorderedEquals(['ep_ui_1', 'ep_ui_2', 'ep_ui_3']));
      expect(records.values.every((record) => record.isCompleted), isTrue);
      final first = records['ep_ui_1']!;
      expect(first.id, 'w_ui_1::ep_ui_1');
      expect(first.variantId, 'var_ui_1');
      expect((first.positionSeconds, first.durationSeconds), (0, 0));
      final second = records['ep_ui_2']!;
      expect(second.id, 'real-alt-history');
      expect(second.variantId, 'var_ui_2_alt');
      expect((second.positionSeconds, second.durationSeconds), (320, 1450));
      expect(records['ep_ui_3']!.playedAt, previouslyCompleted.playedAt);
      expect(
        completions.map(
          (event) =>
              (event.workId.value, event.episodeId.value, event.completed),
        ),
        unorderedEquals([
          ('w_ui_1', 'ep_ui_1', true),
          ('w_ui_1', 'ep_ui_2', true),
        ]),
      );

      await ctrl.markAllMainEpisodesWatched();
      await Future<void>.delayed(Duration.zero);
      expect(completions, hasLength(2));
      final afterRetry = await harness.repository.getPlaybacksByWork('w_ui_1');
      expect(afterRetry, hasLength(3));
      for (final record in afterRetry) {
        expect(record.playedAt, records[record.episodeId]!.playedAt);
      }
    });

    testWidgets('分集菜单调整季集号后保存真实映射且仅修改目标文件', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        wrapDetailTestApp(
          materialHost: true,
          dependencies: harness.buildDependencies(),
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: ctrl,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('detail_tab_episodes')));
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey('episode_card_ep_ui_1'));
      await tester.tapAt(
        tester.getCenter(card),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('episode_menu_adjust_mapping')),
      );
      await tester.pumpAndSettle();
      final panel = tester.widget<FileMappingPanel>(
        find.byType(FileMappingPanel),
      );
      expect(panel.selectedVariantIds, {'var_ui_1'});
      final slot = find.byType(EpisodeSlotPickerButton).first;
      await tester.ensureVisible(slot);
      await tester.tap(slot);
      await tester.pumpAndSettle();
      final group = find.text('TMDB 正片分集');
      expect(group, findsOneWidget);
      final groupStyle = tester
          .widget<RichText>(
            find.descendant(of: group, matching: find.byType(RichText)),
          )
          .text
          .style!;
      debugPrint('真实分集映射浮层有效文字样式：$groupStyle');
      expect(
        groupStyle.decoration?.contains(TextDecoration.underline) ?? false,
        isFalse,
        reason: '真实分集菜单进入映射弹窗后，浮层必须继承触发处的正常文本样式',
      );
      expect(groupStyle.fontFamily, KonataTheme.uiFontFamily);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(group, findsNothing);
      expect(find.byType(FileMappingPanel), findsOneWidget);
      Finder field(String hint) => find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is KonataSoftTextField && w.hintText == hint,
        ),
        matching: find.byType(EditableText),
      );
      await tester.enterText(field('季'), '2');
      await tester.enterText(field('起始集'), '8');
      await tester.tap(find.text('顺延编号'));
      await tester.pumpAndSettle();
      final row = panel.rows.firstWhere((r) => r.variant.id == 'var_ui_1');
      expect(row.seasonNumber, 2);
      expect(row.episodeNumber, 8);
      expect(row.isModified, isTrue);
      await tester.tap(find.text('保存并锁定变更'));
      await tester.pumpAndSettle();
      expect(find.byType(FileMappingPanel), findsNothing);
      final variants = await harness.repository.getVariantsByWork('w_ui_1');
      final changed = variants.firstWhere((v) => v.id == 'var_ui_1');
      expect(changed.mappingLocked, isTrue);
      final episodes = await harness.repository.getEpisodesByWork('w_ui_1');
      final target = episodes.firstWhere((e) => e.id == changed.episodeId);
      expect(target.seasonNumber, 2);
      expect(target.episodeNumber, 8);
      expect(
        variants.firstWhere((v) => v.id == 'var_ui_2').episodeId,
        'ep_ui_2',
      );
      expect(harness.navigator.videoPlayerCalls, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      '动态挂载模拟 DetailTabContribution 与 DetailActionContribution 并完整响应点击路由',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          wrapDetailTestApp(
            dependencies: harness.buildDependencies(
              detailTabs: <DetailTabContribution>[visibleTab, hiddenTab],
              detailActions: <DetailActionContribution>[primaryAction],
            ),
            child: WorkDetailPage(
              workId: const WorkId.trusted('w_ui_1'),
              controllerOverride: ctrl,
              imageLoaderOverride: createStubImageLoader(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(tester.takeException(), isNull);
        expect(find.text('少女终末旅行'), findsOneWidget);
        expect(find.text('模拟扫图'), findsOneWidget);
        expect(find.text('隐藏扩展页'), findsNothing);
        // 冗余「刷新元数据」与外露扩展动作按钮均已从主操作行彻底移除，统一收口进唯一 `⚙`
        expect(find.byKey(const Key('detail_rescrape_button')), findsNothing);
        expect(
          find.byKey(
            const ValueKey<String>('detail_ext_primary_mock_primary_action'),
          ),
          findsNothing,
        );

        // 1. 打开唯一齿轮菜单触发已收口的外部扩展动作，并确认仅保留封面与横版背景入口
        await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
        await tester.pumpAndSettle();
        expect(find.text('编辑竖版原画'), findsNothing);
        expect(find.text('编辑封面海报'), findsOneWidget);
        expect(find.text('编辑横版背景'), findsOneWidget);
        const expectedLabels = [
          '重新抓取数据',
          '手动编辑信息',
          '手动精确匹配',
          '管理系列编组',
          '并入其他作品',
          '编辑封面海报',
          '编辑横版背景',
          '编辑标题徽标',
          '移除这部作品',
        ];
        Finder menuLabel(String label) => find.descendant(
          of: find.byType(KonataPopoverOptionTile),
          matching: find.text(label),
        );
        for (final label in expectedLabels) {
          expect(menuLabel(label), findsOneWidget);
        }
        for (var i = 1; i < expectedLabels.length; i++) {
          expect(
            tester.getTopLeft(menuLabel(expectedLabels[i])).dy,
            greaterThan(tester.getTopLeft(menuLabel(expectedLabels[i - 1])).dy),
          );
        }
        for (final label in ['刷新源目录变更', '全剧标为已看完', '清空观看进度', '从主媒体库隐藏']) {
          expect(menuLabel(label), findsNothing);
        }
        expect(
          find.byKey(
            const ValueKey<String>('detail_ext_gear_mock_primary_action'),
          ),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(
            const ValueKey<String>('detail_ext_gear_mock_primary_action'),
          ),
        );
        await tester.pumpAndSettle();
        expect(invokedActionWorkIds, <WorkId>[const WorkId.trusted('w_ui_1')]);

        final primaryPlay = find.byKey(const Key('detail_primary_play_button'));
        expect(
          find.descendant(of: primaryPlay, matching: find.text('开始播放')),
          findsOneWidget,
        );

        // 取消移除必须保留作品及其资源关系。
        await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('移除这部作品'));
        await tester.pumpAndSettle();
        expect(find.text('确认移出'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(WorkDetailPage), findsOneWidget);
        expect(await harness.repository.findWorkById('w_ui_1'), isNotNull);
        expect(
          await harness.repository.getVariantsByWork('w_ui_1'),
          hasLength(5),
        );

        // 2. 点击动态扩展标签并校验 viewBuilder 被调用
        await tester.tap(
          find.byKey(const ValueKey<String>('detail_tab_mock_scan_viewer')),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.byKey(const ValueKey<String>('mock_scan_tab_body')),
          findsOneWidget,
        );
        expect(builtTabWorkIds, <WorkId>[const WorkId.trusted('w_ui_1')]);

        // 3. 切回正片标签并点击第一集卡片，验证路由至视频播放器
        await tester.tap(
          find.byKey(const ValueKey<String>('detail_tab_episodes')),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(
          find.byKey(const ValueKey<String>('episode_card_ep_ui_1')),
        );
        await tester.pump();
        expect(harness.navigator.videoPlayerCalls.length, 1);
        expect(
          harness.navigator.videoPlayerCalls.single.episodeId?.value,
          'ep_ui_1',
        );

        // 4. 切换至 CD 标签并点击专辑，验证路由至音频播放器
        await tester.tap(find.byKey(const ValueKey<String>('detail_tab_cd')));
        await tester.pump(const Duration(milliseconds: 50));
        final cdCard = find.byKey(const ValueKey<String>('cd_card_var_ui_cd1'));
        expect(
          find.descendant(of: cdCard, matching: find.text('OST_Disc1')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: cdCard, matching: find.text('420 MB')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: cdCard, matching: find.text('OST_Disc1.flac')),
          findsNothing,
        );
        await tester.tap(cdCard);
        await tester.pump();
        expect(harness.navigator.audioPlayerCalls.length, 1);
        expect(
          harness.navigator.audioPlayerCalls.single.variantId?.value,
          'var_ui_cd1',
        );

        // 5. 切回正片后点击主播放按钮，先按 Esc 收起抽屉（不直接退出），再次按 Esc 返回
        await tester.tap(
          find.byKey(const ValueKey<String>('detail_tab_episodes')),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(find.byKey(const Key('detail_primary_play_button')));
        await tester.pump();
        expect(harness.navigator.videoPlayerCalls.length, 2);

        await tester.tap(
          find.byKey(const ValueKey<String>('detail_back_button')),
        );
        await tester.pump();
        expect(harness.navigator.popCount, 1);
      },
    );
  });

  group('WorkDetailPage 分类胶囊 ⊞ 弹性伸展、无 ⌄、Esc 与偏好显隐', () {
    late DetailTestHarness harness;
    late WorkDetailController ctrl;
    late DetailTabContribution scanTab;

    setUp(() async {
      harness = await DetailTestHarness.create();
      await _seedRichWork(harness);
      scanTab = DetailTabContribution(
        id: 'scan_viewer',
        label: 'Scan',
        kind: DetailTabKind.scan,
        iconKey: 'scan',
        order: 40,
        isVisibleForWork: (_) async => true,
        viewBuilder: (_) => const SizedBox.shrink(),
      );
      ctrl = harness.createController(
        const WorkId.trusted('w_ui_1'),
        platform: KonataPlatform.windows,
        detailTabs: <DetailTabContribution>[
          scanTab,
          DetailTabContribution(
            id: 'supplement_index',
            label: 'Scan 制作资料',
            iconKey: 'scan',
            order: 50,
            viewBuilder: (_) => const Text('制作资料索引'),
          ),
        ],
      );
      await ctrl.load();
    });

    testWidgets('KLG1 MENU01 与 MENU02 分别保留三个可选原始光盘菜单', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        for (final n in [1, 2]) {
          final episodeId = 'ep_ui_menu$n';
          final name = 'MENU0$n.mkv';
          await harness.repository.upsertEpisode(
            Episode(
              id: episodeId,
              workId: 'w_ui_1',
              seasonNumber: 0,
              episodeNumber: 10 + n,
              category: EpisodeCategory.extra,
              extraType: n == 1 ? ExtraKind.menu : null,
              title: 'MENU0$n',
            ),
          );
          for (final box in [1, 2, 3]) {
            await harness.repository.upsertMediaVariant(
              MediaVariant(
                id: 'var_menu${n}_box$box',
                workId: 'w_ui_1',
                episodeId: episodeId,
                sourceId: 'src_ui',
                relativePath: 'BD/BOX$box/SPs/$name',
                fileName: name,
                fileSize: (40 + box) * 1024 * 1024,
              ),
            );
          }
        }
        await ctrl.load();
      });
      await tester.pumpWidget(
        wrapDetailTestApp(
          dependencies: harness.buildDependencies(),
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: ctrl,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('detail_tab_extras')));
      await tester.pumpAndSettle();
      final dialog = find.byType(VariantPickerDialog);
      for (final n in [1, 2]) {
        final card = find.byKey(ValueKey('episode_card_ep_ui_menu$n'));
        expect(card.hitTestable(), findsOneWidget);
        expect(
          find.descendant(of: card, matching: find.text('3 版本')),
          findsNothing,
        );
        expect(
          find.descendant(of: card, matching: find.text('光盘菜单 · 3 个文件')),
          findsOneWidget,
        );
        for (final box in [1, 2, 3]) {
          await tester.tap(card);
          await tester.pumpAndSettle();
          expect(
            find.descendant(
              of: dialog,
              matching: find.textContaining('选择光盘菜单'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(of: dialog, matching: find.text('MENU0$n.mkv')),
            findsNWidgets(3),
          );
          for (final row in [1, 2, 3]) {
            expect(
              find.descendant(of: dialog, matching: find.text('BOX$row')),
              findsOneWidget,
            );
            expect(
              find.descendant(
                of: dialog,
                matching: find.text('${40 + row}.0 MB'),
              ),
              findsOneWidget,
            );
          }
          final pick = find.descendant(
            of: dialog,
            matching: find.text('BOX$box'),
          );
          await tester.tap(pick);
          await tester.pumpAndSettle();
          expect(dialog, findsNothing);
          final call = harness.navigator.videoPlayerCalls.last;
          expect(call.episodeId?.value, 'ep_ui_menu$n');
          expect(call.variantId?.value, 'var_menu${n}_box$box');
        }
      }
      expect(harness.navigator.videoPlayerCalls.length, 6);
      expect(tester.takeException(), isNull);
    });
    testWidgets('扩展扫图轨道继承详情实际舞台明暗属性', (tester) async {
      final values = <Object?>[];
      final probe = DetailTabContribution(
        id: 'scan_viewer',
        label: 'Scan',
        kind: DetailTabKind.scan,
        iconKey: 'scan',
        order: 40,
        viewBuilder: (slot) {
          values.add(slot.arguments['onDarkBackdrop']);
          return const SizedBox.shrink();
        },
      );
      final controller = harness.createController(
        const WorkId.trusted('w_ui_1'),
        detailTabs: [probe],
      );
      await tester.runAsync(controller.load);
      for (final dark in [false, true]) {
        await tester.pumpWidget(
          wrapDetailTestApp(
            child: DetailBottomDrawer(
              bundle: controller.bundle!,
              imageLoader: createStubImageLoader(),
              displayPreferences: const DetailDisplayPreferences(),
              initialTabId: 'scan_viewer',
              expanded: true,
              onDarkBackdrop: dark,
              onTapEpisode: (_) {},
              onTapCdVariant: (_) {},
              onInspectEpisodeInfo: (_) {},
              onOpenFullList: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(values, isNotEmpty);
        expect(values.last, dark);
        expect(tester.takeException(), isNull);
      }
    });
    testWidgets('续播按钮只显示继续播放，目标剧集及原断点保持不变', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      harness.databases.userState.playbackRecords.upsert(
        const PlaybackRecordEntity(
          id: 'resume-ui',
          workId: WorkId.trusted('w_ui_1'),
          episodeId: EpisodeId.trusted('ep_ui_2'),
          variantId: VariantId.trusted('var_ui_2'),
          playedAtMs: 1000,
          updatedAtMs: 1000,
          episodeNumber: 2,
          positionSeconds: 245,
          durationSeconds: 1440,
        ),
      );
      await tester.runAsync(ctrl.load);
      expect(ctrl.bundle!.resumePlan!.startSeconds, 245);
      await tester.pumpWidget(
        wrapDetailTestApp(
          dependencies: harness.buildDependencies(),
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: ctrl,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(const Key('detail_primary_play_button'));
      expect(
        find.descendant(of: button, matching: find.text('继续播放')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: button, matching: find.byType(Text)),
        findsOneWidget,
      );
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(
        harness.navigator.videoPlayerCalls.single.episodeId?.value,
        'ep_ui_2',
      );
      expect(
        harness.navigator.videoPlayerCalls.single.variantId?.value,
        'var_ui_2',
      );
      expect(ctrl.bundle!.resumePlan!.startSeconds, 245);
    });
    testWidgets('正片卡片保持标准与紧凑剧照尺寸和字体层级', (tester) async {
      final bundle = ctrl.bundle!;
      for (final (compact, width, titleSize, fileSize, lines) in [
        (false, 244.0, 14.0, 12.0, 3),
        (true, 208.0, 13.0, 11.5, 2),
      ]) {
        for (final dpr in [1.0, 2.0]) {
          tester.view.devicePixelRatio = dpr;
          tester.view.physicalSize = Size(390 * dpr, 780 * dpr);
          await tester.pumpWidget(
            wrapDetailTestApp(
              child: Align(
                alignment: Alignment.topCenter,
                child: DetailBottomDrawer(
                  bundle: bundle,
                  imageLoader: createStubImageLoader(),
                  displayPreferences: const DetailDisplayPreferences(),
                  expanded: true,
                  compact: compact,
                  onTapEpisode: (_) {},
                  onTapCdVariant: (_) {},
                  onInspectEpisodeInfo: (_) {},
                  onOpenFullList: (_) {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final card = find.byKey(const ValueKey('episode_card_ep_ui_1'));
          expect(card, findsOneWidget);
          expect(tester.widget<EpisodeDrawerCard>(card).compactMeta, compact);
          final still = find
              .descendant(of: card, matching: find.byType(AspectRatio))
              .first;
          final rect = tester.getSize(still);
          expect(rect.width, closeTo(width, 3));
          expect(rect.width / rect.height, closeTo(16 / 9, 0.02));
          final metadata = tester
              .widgetList<EllipsisTextWithTooltip>(
                find.descendant(
                  of: card,
                  matching: find.byType(EllipsisTextWithTooltip),
                ),
              )
              .toList();
          expect(metadata[0].style.fontSize, titleSize);
          expect(metadata[0].maxLines, 1);
          expect(metadata[1].style.fontSize, fileSize);
          expect(metadata[1].maxLines, lines);
          expect(tester.takeException(), isNull);
        }
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    testWidgets('点击高亮分类弹出/收回 ⊞，支持点击背景/Esc 收起且实时响应 shared prefs', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        wrapDetailTestApp(
          dependencies: harness.buildDependencies(
            detailTabs: <DetailTabContribution>[scanTab],
          ),
          child: WorkDetailPage(
            workId: const WorkId.trusted('w_ui_1'),
            controllerOverride: ctrl,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      // 正常进入详情时默认收起，只有点击分类后才显示资源。
      expect(
        find.byKey(const Key('detail_drawer_collapsed_body')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('detail_drawer_expanded_body')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('detail_drawer_view_all_button')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('detail_tab_episodes')));
      await tester.pumpAndSettle();

      // 展开态右端可见 `⊞`，且彻底不存在独立 `⌄` 收起按钮
      expect(find.byKey(const Key('detail_category_capsule')), findsOneWidget);
      expect(
        find.byKey(const Key('detail_drawer_view_all_button')),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.keyboard_arrow_up_rounded), findsNothing);
      expect(
        find.byKey(const Key('detail_drawer_expanded_body')),
        findsOneWidget,
      );

      expect(find.byType(Scrollbar), findsNothing);
      final infoItem = find.byKey(const ValueKey('episode_menu_media_info'));
      Future<void> checkMediaInfo(Finder card) async {
        await tester.tapAt(
          tester.getCenter(card),
          buttons: kSecondaryMouseButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        expect(infoItem, findsOneWidget);
        expect(harness.navigator.videoPlayerCalls, isEmpty);
        await tester.tap(infoItem);
        await tester.pumpAndSettle();
        final mediaInfo = find.byType(EpisodeMediaInfoDialog);
        expect(mediaInfo, findsOneWidget);
        expect(
          find.descendant(of: mediaInfo, matching: find.text('[Subs] 01.mkv')),
          findsOneWidget,
        );
        await tester.tap(
          find.descendant(of: mediaInfo, matching: find.text('关闭')),
        );
        await tester.pumpAndSettle();
        expect(mediaInfo, findsNothing);
        expect(card, findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      final drawerCard = find.byKey(const ValueKey('episode_card_ep_ui_1'));
      await checkMediaInfo(drawerCard);
      await tester.tapAt(
        tester.getCenter(drawerCard),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('episode_menu_adjust_mapping')),
      );
      await tester.pumpAndSettle();
      final mapping = find.byType(FileMappingPanel);
      expect(mapping, findsOneWidget);
      final panel = tester.widget<FileMappingPanel>(mapping);
      expect(panel.selectedVariantIds, {'var_ui_1'});
      expect(panel.rows.first.variant.id, 'var_ui_1');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(mapping, findsNothing);
      expect(harness.navigator.videoPlayerCalls, isEmpty);
      await tester.tap(find.byKey(const Key('detail_drawer_view_all_button')));
      await tester.pumpAndSettle();
      expect(find.text('少女终末旅行 · 完整列表'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('full_list_episode_ep_ui_1')),
        findsOneWidget,
      );
      await checkMediaInfo(
        find.byKey(const ValueKey('full_list_episode_ep_ui_1')),
      );
      final card = find.byKey(const ValueKey('full_list_episode_ep_ui_1'));
      final mark = find.byKey(const ValueKey('episode_menu_mark_watched'));
      await tester.tapAt(
        tester.getCenter(card),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(mark, findsOneWidget);
      await tester.tap(mark);
      await tester.pumpAndSettle();
      final records = await harness.repository.getPlaybacksByWork('w_ui_1');
      expect(records.length, 1);
      expect(records.single.episodeId, 'ep_ui_1');
      expect(records.single.id, 'w_ui_1::ep_ui_1');
      expect(records.single.variantId, 'var_ui_1');
      expect(records.single.isCompleted, isTrue);
      expect(records.single.durationSeconds, 0);
      expect(
        tester.widget<EpisodeDrawerCard>(card).playback?.isCompleted,
        isTrue,
      );
      expect(harness.navigator.videoPlayerCalls, isEmpty);
      await tester.tapAt(
        tester.getCenter(card),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(mark, findsNothing);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      final dialog = find.byType(KonataGlassDialog);

      final list = find.byKey(const ValueKey('detail_full_list_episodes'));
      final bar = find.descendant(
        of: dialog,
        matching: find.byType(KonataDraggableScrollbar),
      );
      expect((tester.widget<ListView>(list).padding! as EdgeInsets).right, 0);
      expect(
        tester.getRect(bar).right - tester.getRect(list).right,
        greaterThanOrEqualTo(
          KonataTheme.scrollbarMaxThickness + KonataTheme.scrollbarContentGap,
        ),
      );
      final initialDialog = tester.widget<KonataGlassDialog>(dialog);
      expect(initialDialog.width, closeTo(1280 * 0.84, 0.01));
      expect(initialDialog.height, closeTo(800 * 0.82, 0.01));
      final resizeHandle = find.byKey(
        const ValueKey('detail_full_list_resize_handle'),
      );
      expect(resizeHandle, findsOneWidget);
      await tester.drag(resizeHandle, const Offset(-60, -40));
      await tester.pumpAndSettle();
      final resizedDialog = tester.widget<KonataGlassDialog>(dialog);
      expect(resizedDialog.width, lessThan(initialDialog.width));
      expect(resizedDialog.height, lessThan(initialDialog.height!));
      await tester.tap(
        find.descendant(
          of: dialog,
          matching: find.byKey(const ValueKey('detail_tab_extras')),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('full_list_episode_ep_ui_sp1')),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(
          of: dialog,
          matching: find.byKey(const ValueKey('detail_tab_cd')),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('full_list_cd_var_ui_cd1')),
        findsOneWidget,
      );
      final fullCdCard = find.byKey(const ValueKey('full_list_cd_var_ui_cd1'));
      expect(
        find.descendant(of: fullCdCard, matching: find.text('420 MB')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: fullCdCard, matching: find.text('OST_Disc1.flac')),
        findsNothing,
      );
      await tester.enterText(
        find.descendant(of: dialog, matching: find.byType(EditableText)),
        '不存在的文件',
      );
      await tester.pumpAndSettle();
      expect(find.text('没有符合当前筛选条件的文件'), findsOneWidget);
      Navigator.of(tester.element(dialog)).pop();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('detail_drawer_view_all_button')),
        findsOneWidget,
      );

      final capsule = find.byKey(const Key('detail_category_capsule'));
      final initialTop = tester.getTopLeft(capsule).dy;
      final initialHeight = tester.getSize(capsule).height;
      for (final tab in ['extras', 'cd', 'scan_viewer', 'episodes']) {
        await tester.tap(find.byKey(ValueKey('detail_tab_$tab')));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(capsule).dy, closeTo(initialTop, 0.01));
        expect(tester.getSize(capsule).height, closeTo(initialHeight, 0.01));
      }

      // 再次点击当前高亮「正片」分类 -> 收起抽屉并收回 `⊞`
      await tester.tap(
        find.byKey(const ValueKey<String>('detail_tab_episodes')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const Key('detail_drawer_collapsed_body')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('detail_drawer_view_all_button')),
        findsNothing,
      );

      // 重新点击「正片」展开 -> `⊞` 再次弹出
      await tester.tap(
        find.byKey(const ValueKey<String>('detail_tab_episodes')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const Key('detail_drawer_view_all_button')),
        findsOneWidget,
      );

      // 桌面点击背景空白区 -> 收起抽屉
      await tester.tapAt(const Offset(900, 180));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const Key('detail_drawer_collapsed_body')),
        findsOneWidget,
      );

      // 再次展开后按 Esc：首按先收起抽屉不退页，再按才退回媒体库
      await tester.tap(
        find.byKey(const ValueKey<String>('detail_tab_episodes')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const Key('detail_drawer_collapsed_body')),
        findsOneWidget,
      );
      expect(harness.navigator.popCount, 0);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(harness.navigator.popCount, 1);

      // 验证 `feature_detail.display` 共享开关实时生效（隐藏 CD/Scan 与简介）
      expect(
        find.byKey(const ValueKey<String>('detail_tab_cd')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('detail_tab_scan_viewer')),
        findsOneWidget,
      );
      await tester.runAsync(() async {
        await ctrl.setShowCdTab(false);
        await ctrl.setShowScanTab(false);
        await ctrl.setShowOverview(false);
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byKey(const ValueKey<String>('detail_tab_cd')), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('detail_tab_scan_viewer')),
        findsNothing,
      );
      expect(find.textContaining('繁华的人类文明毁灭之后'), findsNothing);
      const supplementTab = ValueKey<String>('detail_tab_supplement_index');
      expect(find.byKey(supplementTab), findsOneWidget);
      await tester.tap(find.byKey(supplementTab));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.tap(find.byKey(const Key('detail_drawer_view_all_button')));
      await tester.pumpAndSettle();
      expect(find.text('少女终末旅行 · 完整列表'), findsOneWidget);
      expect(find.byKey(supplementTab), findsWidgets);
      expect(
        find.byKey(const ValueKey<String>('detail_tab_scan_viewer')),
        findsNothing,
      );
      expect(find.text('制作资料索引'), findsWidgets);
    });
  });

  group('WorkDetailPage 系列选择器与竖屏 portraitBackdropRef 溶底验证', () {
    Future<DetailTestHarness> seedBigSeries({
      bool withPortraitArt = true,
    }) async {
      final harness = await DetailTestHarness.create();
      await harness.repository.upsertSeriesGroup(
        SeriesGroup(
          id: 'ser_gundam',
          title: '高达系列',
          createdAt: DateTime.utc(2025, 1, 1),
          updatedAt: DateTime.utc(2025, 1, 1),
        ),
      );
      await harness.repository.upsertMediaSource(
        const MediaSource(
          id: 'src_g',
          kind: MediaSourceKind.local,
          label: '本地盘',
          location: 'D:/Gundam',
        ),
      );
      await harness.repository.upsertWork(
        Work(
          id: 'g_01',
          tmdbId: 8001,
          tmdbMediaType: TmdbMediaType.tv,
          seriesId: 'ser_gundam',
          seriesOrder: 1,
          title: '机动战士高达 0079',
          overview: '一年战争史诗巨著简介正文。',
          year: 1979,
          posterPath: '/poster_g01.jpg',
          backdropPath: '/wide_backdrop_g01.jpg',
          portraitBackdropPath: withPortraitArt
              ? '/portrait_textless_g01.jpg'
              : null,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      await harness.repository.upsertWork(
        const Work(
          id: 'g_02',
          tmdbId: 8002,
          tmdbMediaType: TmdbMediaType.movie,
          seriesId: 'ser_gundam',
          seriesOrder: 2,
          title: '机动战士高达 逆袭的夏亚',
          year: 1988,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      for (var i = 3; i <= 26; i++) {
        await harness.repository.upsertWork(
          Work(
            id: 'g_$i',
            tmdbId: 8000 + i,
            tmdbMediaType: TmdbMediaType.tv,
            seriesId: 'ser_gundam',
            seriesOrder: i,
            title: i == 5 ? '机动战士高达 0080 口袋里的战争 OVA' : '机动战士高达 衍生篇 $i',
            year: 1980 + i,
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
      }
      await harness.repository.upsertEpisode(
        const Episode(
          id: 'ep_g1',
          workId: 'g_01',
          seasonNumber: 1,
          episodeNumber: 1,
          category: EpisodeCategory.main,
          title: '高达站立在大地上',
        ),
      );
      await harness.repository.upsertMediaVariant(
        const MediaVariant(
          id: 'var_g1',
          workId: 'g_01',
          episodeId: 'ep_g1',
          sourceId: 'src_g',
          relativePath: '01.mkv',
          fileName: '01.mkv',
          fileSize: 1000,
        ),
      );
      return harness;
    }

    late DetailTestHarness desktopHarness;
    late WorkDetailController desktopCtrl;
    late DetailTestHarness phoneArtHarness;
    late WorkDetailController phoneArtCtrl;
    late DetailTestHarness tabletNoArtHarness;
    late WorkDetailController tabletNoArtCtrl;

    setUp(() async {
      desktopHarness = await seedBigSeries(withPortraitArt: true);
      desktopCtrl = desktopHarness.createController(
        const WorkId.trusted('g_01'),
        platform: KonataPlatform.windows,
      );
      await desktopCtrl.load();

      phoneArtHarness = await seedBigSeries(withPortraitArt: true);
      phoneArtCtrl = phoneArtHarness.createController(
        const WorkId.trusted('g_01'),
        platform: KonataPlatform.androidPhone,
      );
      await phoneArtCtrl.load();

      tabletNoArtHarness = await seedBigSeries(withPortraitArt: false);
      tabletNoArtCtrl = tabletNoArtHarness.createController(
        const WorkId.trusted('g_01'),
        platform: KonataPlatform.androidTablet,
      );
      await tabletNoArtCtrl.load();
    });

    testWidgets('桌面宽窗弹出居中毛玻璃系列弹窗并支持 TV/剧场版/OVA 筛选与实时搜索切换', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        wrapDetailTestApp(
          dependencies: desktopHarness.buildDependencies(
            platform: KonataPlatform.windows,
          ),
          child: WorkDetailPage(
            workId: const WorkId.trusted('g_01'),
            controllerOverride: desktopCtrl,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      expect(find.text('高达系列 · 26 部'), findsOneWidget);
      await tester.tap(find.byKey(const Key('series_switcher_capsule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      expect(
        find.byKey(const Key('series_selector_glass_dialog')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey<String>('series_filter_ova')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.textContaining('口袋里的战争'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('series_filter_all')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const Key('series_selector_search_field')),
        '逆袭的夏亚',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        find.byKey(const ValueKey<String>('series_member_item_g_02')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('series_member_item_g_02')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        desktopHarness.navigator.workDetailCalls.map((c) => c.workId),
        contains(const WorkId.trusted('g_02')),
      );
    });

    testWidgets(
      'Android 手机竖屏展示 portraitBackdropRef 溶底、横向选集卡与底部系列抽屉，空时回退海报绝不强裁 16:9 横图',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        tester.view.padding = const FakeViewPadding(top: 24, bottom: 20);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPadding);

        await tester.pumpWidget(
          wrapDetailTestApp(
            dark: false,
            dependencies: phoneArtHarness.buildDependencies(
              platform: KonataPlatform.androidPhone,
            ),
            child: WorkDetailPage(
              workId: const WorkId.trusted('g_01'),
              controllerOverride: phoneArtCtrl,
              imageLoaderOverride: createStubImageLoader(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        final bars = tester.widget<KonataSystemBars>(
          find.byType(KonataSystemBars),
        );
        expect(bars.statusSurface, KonataTheme.cinemaObsidian);
        expect(bars.paintSafeArea, isTrue);
        expect(bars.statusTreatment, KonataStatusBarTreatment.artworkScrim);
        expect(
          find.byKey(const ValueKey('konata_status_bar_scrim')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('konata_status_bar_surface')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('detail_portrait_hero_artwork')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('detail_portrait_synopsis_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('detail_drawer_collapsed_body')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('episode_card_ep_g1')),
          findsNothing,
        );
        await tester.tap(find.byKey(const ValueKey('detail_tab_episodes')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('episode_card_ep_g1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('detail_gear_menu_button')),
          findsOneWidget,
        );

        // 手机端点击系列胶囊弹出底部全宽毛玻璃抽屉
        await tester.tap(find.byKey(const Key('series_switcher_capsule')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));
        expect(
          find.byKey(const Key('series_selector_bottom_sheet')),
          findsOneWidget,
        );
        Navigator.of(
          tester.element(find.byKey(const Key('series_selector_bottom_sheet'))),
        ).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        // 验证 portraitBackdropPath 为空时回退常规竖版海报，绝不强裁 16:9 横版原画
        tester.view.physicalSize = const Size(768, 1024);
        await tester.pumpWidget(
          wrapDetailTestApp(
            dark: true,
            dependencies: tabletNoArtHarness.buildDependencies(
              platform: KonataPlatform.androidTablet,
            ),
            child: WorkDetailPage(
              workId: const WorkId.trusted('g_01'),
              controllerOverride: tabletNoArtCtrl,
              imageLoaderOverride: createStubImageLoader(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));
        expect(
          find.byKey(
            const ValueKey<String>('detail_portrait_hero_poster_fallback'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('detail_wide_backdrop_stage')),
          findsNothing,
        );
      },
    );
  });

  group('WorkDetailPage 桌面 / 平板 / 手机横竖屏四视口零溢出', () {
    const viewports = <({String name, Size size, KonataPlatform platform})>[
      (
        name: '桌面宽屏 1440x900',
        size: Size(1440, 900),
        platform: KonataPlatform.windows,
      ),
      (
        name: '平板横屏 1280x800',
        size: Size(1280, 800),
        platform: KonataPlatform.androidTablet,
      ),
      (
        name: '平板竖屏 768x1024',
        size: Size(768, 1024),
        platform: KonataPlatform.androidTablet,
      ),
      (
        name: '平板小横屏 1024x700',
        size: Size(1024, 700),
        platform: KonataPlatform.androidTablet,
      ),
      (
        name: '手机竖屏 390x844',
        size: Size(390, 844),
        platform: KonataPlatform.androidPhone,
      ),
      (
        name: '手机紧凑竖屏 390x780',
        size: Size(390, 780),
        platform: KonataPlatform.androidPhone,
      ),
      (
        name: '手机窄宽安全兜底 844x390',
        size: Size(844, 390),
        platform: KonataPlatform.androidPhone,
      ),
    ];

    for (final vp in viewports) {
      group(vp.name, () {
        late DetailTestHarness harness;
        late WorkDetailController ctrl;

        setUp(() async {
          harness = await DetailTestHarness.create();
          await _seedRichWork(harness);
          ctrl = harness.createController(
            const WorkId.trusted('w_ui_1'),
            platform: vp.platform,
          );
          await ctrl.load();
        });

        testWidgets('明暗双主题渲染零异常零溢出', (tester) async {
          tester.view.physicalSize = vp.size;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          Rect? previousCapsule;
          Rect? previousPlay;
          for (final dark in const <bool>[true, false]) {
            await tester.pumpWidget(
              wrapDetailTestApp(
                dark: dark,
                dependencies: harness.buildDependencies(platform: vp.platform),
                child: WorkDetailPage(
                  workId: const WorkId.trusted('w_ui_1'),
                  controllerOverride: ctrl,
                  imageLoaderOverride: createStubImageLoader(),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 80));

            expect(
              tester.takeException(),
              isNull,
              reason: '${vp.name} (dark=$dark) 出现布局或溢出异常',
            );
            expect(find.text('少女终末旅行'), findsOneWidget);
            expect(find.text('2017 · 3 话 · Bangumi 8.8'), findsOneWidget);
            expect(find.text('3 集正片'), findsNothing);
            expect(find.text('1 项特典'), findsNothing);
            expect(find.text('1 张 CD'), findsNothing);
            expect(
              find.byKey(const ValueKey('detail_tab_episodes')),
              findsOneWidget,
            );
            expect(find.byKey(const ValueKey('detail_tab_cd')), findsOneWidget);
            expect(
              find.byKey(const Key('detail_drawer_expanded_body')),
              findsNothing,
            );
            final capsule = find.byKey(const Key('detail_category_capsule'));
            final play = find.byKey(const Key('detail_primary_play_button'));
            final series = find.byKey(const Key('series_switcher_capsule'));
            expect(series, findsOneWidget);
            final playBounds = tester.getRect(play);
            final seriesBounds = tester.getRect(series);
            expect(playBounds.height, closeTo(seriesBounds.height, .1));
            expect(playBounds.center.dy, closeTo(seriesBounds.center.dy, .1));
            if (vp.platform == KonataPlatform.windows &&
                vp.size.width >= 760 &&
                vp.size.height >= 540) {
              expect(tester.element(capsule).palette.isDark, isTrue);
              expect(
                tester.element(play).palette.primaryButtonFg,
                const Color(0xFF20242C),
              );
              final capsuleRect = tester.getRect(capsule);
              final playRect = tester.getRect(play);
              if (previousCapsule != null) {
                expect(capsuleRect, previousCapsule);
                expect(playRect, previousPlay);
              }
              previousCapsule = capsuleRect;
              previousPlay = playRect;
            }
          }
        });
      });
    }
  });
}
