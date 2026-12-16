import 'dart:io';
import 'dart:ui' show ImageByteFormat, PictureRecorder;

import 'package:feature_detail/feature_detail.dart';
import 'package:feature_library/feature_library.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/runtime_screen_probe.dart';

const _captureKey = ValueKey('native_library_capture');
const _titles = ['动画作品完整名称第二季', '动画作品完整名称第二季收藏版', '银色月光下的旅途', '青空与星光', '春日纪念篇特别篇', '夏日故事剧场版'];
const _androidPackage = 'com.anime.konata.android_library_audit.validation';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实宿主媒体库排版与交互', (tester) async {
    const run = String.fromEnvironment('KONATA_LIBRARY_RUN');
    const outputPath = String.fromEnvironment('KONATA_LIBRARY_CAPTURE');
    final probe = RuntimeScreenProbe(
      tester,
      id: 'library',
      ackId: 'library',
      marker: 'LIBRARY',
      run: run,
      outputPath: outputPath,
      captureKey: _captureKey,
      androidPackage: _androidPackage,
    );
    final windows = probe.windows;
    final root = await probe.createRoot();
    KonataBootstrapContext? boot;
    final records = <Map<String, Object?>>[];

    final view = tester.view;
    try {
      final bootstrap = await probe.start(root);
      boot = bootstrap;
      final platform = bootstrap.platform;
      final db = bootstrap.databases.library;
      const sources = [SourceId.trusted('library-local-a'), SourceId.trusted('library-local-b')];
      const labels = ['本地原盘', '收藏原盘'];
      for (var i = 0; i < sources.length; i++) {
        db.mediaSources.upsert(
          MediaSourceRecord(id: sources[i], kind: MediaSourceKind.local, label: labels[i], location: root.path),
        );
      }
      for (var i = 0; i < _titles.length; i++) {
        final cover = File('${root.path}/cover-$i.png');
        final recorder = PictureRecorder();
        final canvas = Canvas(recorder);
        final color = [const Color(0xff375e8e), const Color(0xffa86068), const Color(0xff497d75)][i % 3];
        canvas.drawRect(const Rect.fromLTWH(0, 0, 600, 900), Paint()..color = color);
        canvas.drawCircle(const Offset(300, 260), 155, Paint()..color = const Color(0xffe9d6b5));
        canvas.drawRect(const Rect.fromLTWH(70, 520, 460, 32), Paint()..color = const Color(0xfff4ead8));
        final picture = recorder.endRecording();
        final image = await picture.toImage(600, 900);
        try {
          final bytes = (await image.toByteData(format: ImageByteFormat.png))!;
          await cover.writeAsBytes(bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes));
        } finally {
          image.dispose();
          picture.dispose();
        }
        final work = WorkId.trusted('library-work-$i');
        final episode = EpisodeId.trusted('library-ep-$i');
        final source = sources[i == 1 ? 1 : 0];
        db.works.upsert(
          WorkRecord(
            id: work,
            title: _titles[i],
            year: 2024,
            tmdbId: i < 2 ? 940001 : 940001 + i,
            tmdbMediaType: TmdbMediaType.tv,
            matchedSeason: 1,
            posterRef: ArtworkRef.localCustom(localPath: cover.path),
            portraitBackdropRef: ArtworkRef.localCustom(localPath: cover.path),
            metadataLocked: true,
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
        db.episodes.upsert(
          EpisodeRecord(
            id: episode,
            workId: work,
            seasonNumber: 1,
            episodeNumber: 1,
            category: EpisodeCategory.main,
            title: '第一话',
          ),
        );
        // 前三部依次覆盖压制组不同、字幕组不同、同组重复文件。
        for (var v = 0; v < (i < 3 ? 2 : 1); v++) {
          db.mediaVariants.upsert(
            MediaVariantRecord(
              id: VariantId.trusted('library-variant-$i-$v'),
              workId: work,
              sourceId: source,
              episodeId: episode,
              relativePath: 'work-$i/$v.mkv',
              fileName: '$v.mkv',
              fileSize: 1,
              assetKind: AssetKind.video,
              releaseGroup: i == 0 && v == 1 ? '另一压制组' : '测试压制组',
              subtitleGroup: i == 1 ? (v == 0 ? '字幕甲组' : '字幕乙组') : null,
            ),
          );
        }
      }
      saveAppearancePrefs(bootstrap.scopedPrefs, const HostAppearanceState(themeMode: ThemeMode.dark));
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: KonataBootstrapApp(
            bootstrap: bootstrap,
            platformLabel: platform.name,
            windowHost: windows ? WindowsWindowHost() : null,
          ),
        ),
      );
      final page = find.byType(LibraryPage);
      final cards = find.byType(PosterCard);
      Finder card(int i) => find.byKey(ValueKey('library-work-$i'));
      Finder title(int i) => find.descendant(of: card(i), matching: find.text(_titles[i])).last;
      final heading = find.descendant(of: find.byType(KonataPageHeader), matching: find.text('全部作品'));
      await probe.until(() => page.evaluate().length == 1 && card(0).evaluate().length == 1, '真实媒体库未出现');
      final providers = ProviderScope.containerOf(tester.element(page));
      final controller = providers.read(libraryControllerProvider);
      expect(controller.displayedItems.length, 6);
      final editions = {for (final item in controller.displayedItems) item.work.id: item.maxEpisodeVariantCount};
      expect(editions['library-work-0'], 2);
      expect(editions['library-work-1'], 2);
      expect(editions['library-work-2'], 1);
      if (!windows) debugPrint('LIBRARY_READY=$run');
      final nativeFontScale = tester.platformDispatcher.textScaleFactor;
      final nativeScaler = MediaQueryData.fromView(view).textScaler;
      const normal = KonataPlaybackTokens.desktopNormalWindowMinSize;
      const wide = Size(1280, 800);

      Future<void> inspect(String stage, ThemeMode theme, Size? requested) async {
        providers.read(settingsControllerProvider).setThemeMode(theme);
        if (requested != null) {
          await probe.resize(requested, stage);
        }
        await probe.frames();
        await tester.ensureVisible(card(0));
        await probe.frames();
        expect(controller.displayedItems.length, 6);
        expect(tester.element(page).palette.isDark, theme == ThemeMode.dark);
        final scaler = MediaQuery.textScalerOf(tester.element(page));
        for (final size in [10.0, 14.0, 26.0]) {
          expect(scaler.scale(size), closeTo(nativeScaler.scale(size), .01));
        }
        expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
        final first = card(0);
        final firstRect = tester.getRect(first);
        final firstCard = tester.widget<PosterCard>(first);
        final type = KonataTypography.of(tester.element(first));
        expect(firstCard.compactText, firstRect.width < 132);
        expect(firstCard.titleFontSize, closeTo(firstCard.compactText ? type.bodySmall : type.body, .01));
        final image = find.descendant(of: first, matching: find.byType(ManagedImage));
        await probe.until(
          () => find
              .descendant(of: first, matching: find.byWidgetPredicate((w) => w is RawImage && w.image != null))
              .evaluate()
              .isNotEmpty,
          '封面未实际解码',
        );
        final cover = tester.getRect(image);
        final name = title(0);
        probe.assertFullText(name, _titles[0]);
        expect(tester.getRect(name).top, greaterThanOrEqualTo(cover.bottom));
        final sourceBadge = find.descendant(of: first, matching: find.text(labels[0]));
        final versions = find.descendant(of: first, matching: find.text('2版本'));
        probe.assertFullText(sourceBadge, labels[0]);
        probe.assertFullText(versions, '2版本');
        for (final badge in [sourceBadge, versions]) {
          final rect = tester.getRect(badge);
          expect(cover.contains(rect.topLeft), isTrue);
          expect(rect.right, lessThanOrEqualTo(cover.right));
          expect(rect.bottom, lessThanOrEqualTo(cover.bottom));
        }
        expect(tester.getRect(sourceBadge).overlaps(tester.getRect(versions)), isFalse);
        final visible = cards.evaluate().map((e) => tester.getRect(find.byWidget(e.widget))).toList();
        for (var i = 0; i < visible.length; i++) {
          for (var j = i + 1; j < visible.length; j++) {
            expect(visible[i].overlaps(visible[j]), isFalse);
          }
        }
        expect(tester.takeException(), isNull, reason: stage);
        final grid = tester.widget<GridView>(find.descendant(of: page, matching: find.byType(GridView)));
        final delegate = grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
        await probe.capture(stage);
        records.add({
          'stage': stage,
          'font_scale': nativeFontScale,
          ...probe.dimensions,
          'page_title_font_size': tester.widget<Text>(heading.first).style?.fontSize,
          'work_title_font_size': firstCard.titleFontSize,
          'card': probe.geometry(first),
          'columns': delegate.crossAxisCount,
          'cover': probe.geometry(image),
          if (requested != null) 'requested_outer_width': requested.width,
          if (requested != null) 'requested_outer_height': requested.height,
        });
      }

      await inspect('dark', ThemeMode.dark, windows ? normal : null);
      if (windows) {
        await inspect('wide-dark', ThemeMode.dark, wide);
        await inspect('wide-light', ThemeMode.light, wide);
      }
      await inspect('light', ThemeMode.light, windows ? normal : null);
      await probe.tap(find.descendant(of: find.byType(KonataPageHeader), matching: find.byIcon(Icons.tune_rounded)));
      await probe.tap(find.text('仅多版本'));
      await probe.until(() => controller.displayedItems.length == 2, '多版本筛选结果错误');
      expect(card(0), findsOneWidget);
      expect(card(1), findsOneWidget);
      expect(card(2), findsNothing);
      expect(tester.takeException(), isNull);
      await probe.capture('filter');
      await probe.tap(find.text('仅多版本'));
      await probe.until(() => controller.displayedItems.length == 6, '筛选恢复失败');
      await probe.tap(card(0));
      final detail = find.byType(WorkDetailPage);
      await probe.until(() => detail.evaluate().length == 1, '未进入真实详情');
      expect(find.descendant(of: detail, matching: find.text(_titles[0])), findsWidgets);
      await probe.tap(find.byKey(const ValueKey('detail_back_button')));
      await probe.until(() => page.evaluate().length == 1 && card(0).evaluate().length == 1, '返回媒体库失败');
      expect(controller.displayedItems.length, 6);
      expect(tester.takeException(), isNull);
      await probe.capture('returned');
      final result = {
        'run': run,
        'platform': platform.name,
        'fixture': '隔离合成图片及媒体元数据，不启动真实解码',
        'capture_kind': windows ? 'native-window-flutter-client' : 'physical-display',
        'font_scale_is_local_override': false,
        'system_font_scale': nativeFontScale,
        'full_titles': true,
        'badges_contained': true,
        'filter_roundtrip': true,
        'detail_roundtrip': true,
        'fixture_count': 6,
        'cases': records,
      };
      await probe.report(binding, result);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await probe.frames();
      await boot?.dispose();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
