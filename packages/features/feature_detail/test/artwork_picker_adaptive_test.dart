import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart'
    show RenderRepaintBoundary, RenderParagraph;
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

Future<void> _capture(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_ARTWORK_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('artwork_capture')),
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

void main() {
  for (final (name, size, scale, platform, columns, kind) in const [
    (
      '780-2x',
      Size(780, 390),
      2.0,
      KonataPlatform.androidPhone,
      2,
      WorkArtworkKind.backdrop,
    ),
    (
      '390-2x',
      Size(390, 844),
      2.0,
      KonataPlatform.androidPhone,
      1,
      WorkArtworkKind.backdrop,
    ),
    (
      '320-2x',
      Size(320, 700),
      2.0,
      KonataPlatform.androidPhone,
      1,
      WorkArtworkKind.backdrop,
    ),
    (
      '580-2x',
      Size(580, 700),
      2.0,
      KonataPlatform.windows,
      2,
      WorkArtworkKind.backdrop,
    ),
    (
      '1440-1x',
      Size(1440, 900),
      1.0,
      KonataPlatform.windows,
      2,
      WorkArtworkKind.backdrop,
    ),
    (
      '813-2x',
      Size(813, 1219),
      2.0,
      KonataPlatform.androidTablet,
      2,
      WorkArtworkKind.backdrop,
    ),
    (
      '1280-1x',
      Size(1280, 800),
      1.0,
      KonataPlatform.androidTablet,
      2,
      WorkArtworkKind.backdrop,
    ),
    (
      'poster-320-2x',
      Size(320, 700),
      2.0,
      KonataPlatform.androidPhone,
      1,
      WorkArtworkKind.poster,
    ),
    (
      'poster-780-2x',
      Size(780, 390),
      2.0,
      KonataPlatform.androidPhone,
      5,
      WorkArtworkKind.poster,
    ),
    (
      'logo-320-2x',
      Size(320, 700),
      2.0,
      KonataPlatform.androidPhone,
      1,
      WorkArtworkKind.logo,
    ),
    (
      'logo-780-2x',
      Size(780, 390),
      2.0,
      KonataPlatform.androidPhone,
      4,
      WorkArtworkKind.logo,
    ),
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
      if (Platform.environment['KONATA_ARTWORK_CAPTURE'] != null) {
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
      final (
        harness,
        controller,
        firstPath,
        secondPath,
      ) = (await tester.runAsync(() async {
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
                          'width': 1500,
                          'height': 800,
                          'aspect_ratio': 15 / 8,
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
        final controller = harness.createController(
          const WorkId.trusted('artwork-adaptive'),
          platform: platform,
        );
        await controller.load();
        final options = await controller.fetchArtworkOptions(
          includeLogos: kind == WorkArtworkKind.logo,
        );
        final candidates = switch (kind) {
          WorkArtworkKind.poster => options.posters,
          WorkArtworkKind.backdrop => options.backdrops,
          WorkArtworkKind.portraitBackdrop => options.portraitBackdrops,
          WorkArtworkKind.logo => options.logos,
        };
        expect(candidates.length, greaterThan(4));
        return (
          harness,
          controller,
          candidates[0].filePath,
          candidates[1].filePath,
        );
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
      final gallery = find.descendant(
        of: dialog,
        matching: find.byType(CustomScrollView),
      );
      for (var i = 0; i < 30 && gallery.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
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
      expect(
        tester.renderObject<RenderParagraph>(save).didExceedMaxLines,
        isFalse,
      );
      final first = find.byKey(ValueKey(firstPath));
      final ratio = switch (kind) {
        WorkArtworkKind.poster || WorkArtworkKind.portraitBackdrop => 2 / 3,
        WorkArtworkKind.backdrop => 16 / 9,
        WorkArtworkKind.logo => 15 / 8,
      };
      expect(first, findsOneWidget);
      await tester.ensureVisible(first);
      await tester.pumpAndSettle();
      expect(first.hitTestable(), findsOneWidget);
      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: first, matching: find.text('已选')),
        findsOneWidget,
      );
      final second = find.byKey(ValueKey(secondPath));
      expect(tester.getSize(first).aspectRatio, closeTo(ratio, .03));
      final firstBounds = tester.getRect(first);
      final scrollable = find
          .descendant(of: gallery, matching: find.byType(Scrollable))
          .first;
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
      final sourceBadge = find.descendant(
        of: first,
        matching: find.text('TMDB'),
      );
      final selectedBadge = find.descendant(
        of: first,
        matching: find.text('已选'),
      );
      if (first.evaluate().isNotEmpty) {
        final badgeSource = tester.getRect(sourceBadge);
        final badgeSelected = tester.getRect(selectedBadge);
        final resolution = find.descendant(
          of: first,
          matching: find.text(switch (kind) {
            WorkArtworkKind.poster ||
            WorkArtworkKind.portraitBackdrop => '2000×3000',
            WorkArtworkKind.backdrop => '3840×2160',
            WorkArtworkKind.logo => '1500×800',
          }),
        );
        final badgeResolution = tester.getRect(resolution);
        debugPrint(
          '候选角标 $name 来源=$badgeSource 已选=$badgeSelected 分辨率=$badgeResolution 卡片=$firstBounds',
        );
        expect(badgeSource.overlaps(badgeSelected), isFalse);
        expect(badgeResolution.overlaps(badgeSelected), isFalse);
        expect(badgeResolution.overlaps(badgeSource), isFalse);
        expect(firstBounds.contains(badgeResolution.topLeft), isTrue);
        expect(
          firstBounds.contains(
            badgeResolution.bottomRight - const Offset(.01, .01),
          ),
          isTrue,
        );
      }
      await _capture(tester, 'picker-selected-$name');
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
        expect(
          find.descendant(of: resized, matching: find.text('已选')),
          findsOneWidget,
        );
        expect(resized.hitTestable(), findsOneWidget);
        expect(tester.getSize(resized).aspectRatio, closeTo(ratio, .03));
        expect(save.hitTestable(), findsOneWidget);
        await _capture(tester, 'backdrop-selected-resized');
      }
      expect(tester.takeException(), isNull);
    });
  }
}
