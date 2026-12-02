import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat, PictureRecorder;

import 'package:feature_detail/feature_detail.dart';
import 'package:feature_library/feature_library.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

const _captureKey = ValueKey('native_library_capture');
const _titles = [
  '动画作品完整名称第二季',
  '动画作品完整名称第二季收藏版',
  '银色月光下的旅途',
  '青空与星光',
  '春日纪念篇特别篇',
  '夏日故事剧场版',
];
const _androidPackage = 'com.anime.konata.android_library_audit.validation';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实宿主媒体库排版与交互', (tester) async {
    final windows = Platform.isWindows;
    expect(windows || Platform.isAndroid, isTrue);
    const run = String.fromEnvironment('KONATA_LIBRARY_RUN');
    const outputPath = String.fromEnvironment('KONATA_LIBRARY_CAPTURE');
    final parent = windows
        ? File(Platform.resolvedExecutable).parent
        : Directory(
            await (await createAndroidStorageRoot()).resolveAppRootPath(),
          );
    if (windows) {
      expect(outputPath, isNotEmpty);
      expect(Directory(outputPath).listSync(), isEmpty);
    } else {
      expect(run, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(parent.path, contains(_androidPackage));
    }
    await parent.create(recursive: true);
    final root = await parent.createTemp('konata-library-');
    KonataBootstrapContext? boot;
    final records = <Map<String, Object?>>[];

    final view = tester.view;
    Size logicalSize() => view.physicalSize / view.devicePixelRatio;

    Future<void> frames() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> until(bool Function() ready, String reason) async {
      final watch = Stopwatch()..start();
      while (!ready() && watch.elapsed < const Duration(seconds: 40)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: reason);
    }

    Future<void> tap(Finder finder) async {
      await until(() => finder.evaluate().length == 1, '控件未出现：$finder');
      await tester.ensureVisible(finder);
      await frames();
      expect(finder.hitTestable(), findsOneWidget);
      await tester.tap(finder.hitTestable());
      await frames();
    }

    Map<String, double> geometry(Finder finder) {
      final rect = tester.getRect(finder);
      return {'x': rect.left, 'y': rect.top, 'w': rect.width, 'h': rect.height};
    }

    void assertFullText(Finder finder, String label) {
      expect(finder, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      expect(paragraph.didExceedMaxLines, isFalse, reason: label);
      for (var i = 0; i < label.length; i++) {
        expect(
          paragraph.getBoxesForSelection(
            TextSelection(baseOffset: i, extentOffset: i + 1),
          ),
          isNotEmpty,
          reason: label,
        );
      }
    }

    Future<void> capture(String stage) async {
      await frames();
      if (windows) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(_captureKey),
        );
        final image = await boundary.toImage(pixelRatio: view.devicePixelRatio);
        try {
          final data = (await image.toByteData(format: ImageByteFormat.png))!;
          final target = File('$outputPath/$stage.png');
          expect(target.existsSync(), isFalse);
          await target.writeAsBytes(
            data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          );
          expect(image.width, closeTo(view.physicalSize.width, 2));
          expect(image.height, closeTo(view.physicalSize.height, 2));
        } finally {
          image.dispose();
        }
      } else {
        final ack = File(
          '/data/user/0/$_androidPackage/files/konata-library-$run-$stage.ack',
        );
        expect(ack.existsSync(), isFalse);
        debugPrint(
          'LIBRARY_CAPTURE=$run/$stage/${view.physicalSize.width.toInt()}x${view.physicalSize.height.toInt()}',
        );
        await until(ack.existsSync, '未收到真实物理截图确认');
        await ack.delete();
      }
    }

    try {
      if (windows) {
        await acrylic.Window.initialize();
        final window = wm.WindowManager.instance.getCurrent()!;
        window.isFullScreen = false;
        if (window.isMaximized) window.unmaximize();
        window.titleBarStyle = wm.TitleBarStyle.hidden;
        const minimum = KonataPlaybackTokens.desktopNormalWindowMinSize;
        window.minimumSize = wm.SizeToNative(minimum).toNative();
        window.setSize(wm.SizeToNative(minimum).toNative(), false);
        window.center();
        window.show();
      }
      await until(
        () =>
            view.physicalSize.shortestSide > 0 &&
            view.devicePixelRatio > 0 &&
            (windows ||
                (view.physicalSize.shortestSide -
                            view.display.size.shortestSide)
                        .abs() <=
                    1),
        '未建立真实窗口',
      );
      final platform = windows
          ? KonataPlatform.windows
          : logicalSize().shortestSide >= KonataAdaptiveTokens.tabletBreakpoint
          ? KonataPlatform.androidTablet
          : KonataPlatform.androidPhone;
      final bootstrap = await KonataBootstrapContext.initialize(
        platform: platform,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: windows
            ? WindowsPlaybackWindowAdapter()
            : AndroidPlaybackWindowAdapter(),
        desktopSurfaceBridge: windows ? WindowsD3d11VideoBridge() : null,
        desktopProfileDelegate: windows
            ? createWindowsMpvProfileDelegate()
            : null,
        legacyCodePageDecoder: windows ? windowsLegacyCodePageDecoder : null,
        androidSurfacePort: windows ? null : AndroidVideoSurfaceAdapter(),
        androidAudioRoutePort: windows ? null : AndroidAudioRouteAdapter(),
        androidAudioFocusPort: windows ? null : AndroidAudioFocusAdapter(),
        androidMediaSessionPort: windows ? null : AndroidMediaSessionAdapter(),
        androidPipPort: windows ? null : AndroidPipAdapter(),
        useInMemoryDatabases: false,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      boot = bootstrap;
      final db = bootstrap.databases.library;
      const sources = [
        SourceId.trusted('library-local-a'),
        SourceId.trusted('library-local-b'),
      ];
      const labels = ['本地原盘', '收藏原盘'];
      for (var i = 0; i < sources.length; i++) {
        db.mediaSources.upsert(
          MediaSourceRecord(
            id: sources[i],
            kind: MediaSourceKind.local,
            label: labels[i],
            location: root.path,
          ),
        );
      }
      for (var i = 0; i < _titles.length; i++) {
        final cover = File('${root.path}/cover-$i.png');
        final recorder = PictureRecorder();
        final canvas = Canvas(recorder);
        final color = [
          const Color(0xff375e8e),
          const Color(0xffa86068),
          const Color(0xff497d75),
        ][i % 3];
        canvas.drawRect(
          const Rect.fromLTWH(0, 0, 600, 900),
          Paint()..color = color,
        );
        canvas.drawCircle(
          const Offset(300, 260),
          155,
          Paint()..color = const Color(0xffe9d6b5),
        );
        canvas.drawRect(
          const Rect.fromLTWH(70, 520, 460, 32),
          Paint()..color = const Color(0xfff4ead8),
        );
        final picture = recorder.endRecording();
        final image = await picture.toImage(600, 900);
        try {
          final bytes = (await image.toByteData(format: ImageByteFormat.png))!;
          await cover.writeAsBytes(
            bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
          );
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
        for (var v = 0; v < (i == 0 ? 2 : 1); v++) {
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
              releaseGroup: '测试压制组',
            ),
          );
        }
      }
      saveAppearancePrefs(
        bootstrap.scopedPrefs,
        const HostAppearanceState(themeMode: ThemeMode.dark),
      );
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
      Finder title(int i) =>
          find.descendant(of: card(i), matching: find.text(_titles[i])).last;
      final heading = find.descendant(
        of: find.byType(KonataPageHeader),
        matching: find.text('全部作品'),
      );
      await until(
        () => page.evaluate().length == 1 && card(0).evaluate().length == 1,
        '真实媒体库未出现',
      );
      final providers = ProviderScope.containerOf(tester.element(page));
      final controller = providers.read(libraryControllerProvider);
      expect(controller.displayedItems.length, 6);
      if (!windows) debugPrint('LIBRARY_READY=$run');
      final nativeFontScale = tester.platformDispatcher.textScaleFactor;
      final nativeScaler = MediaQueryData.fromView(view).textScaler;
      const normal = KonataPlaybackTokens.desktopNormalWindowMinSize;
      const wide = Size(1280, 800);

      Future<void> inspect(
        String stage,
        ThemeMode theme,
        Size? requested,
      ) async {
        providers.read(settingsControllerProvider).setThemeMode(theme);
        if (requested != null) {
          final window = wm.WindowManager.instance.getCurrent()!;
          window.setSize(wm.SizeToNative(requested).toNative(), false);
          await until(() {
            final actual = logicalSize();
            return (actual.width - requested.width).abs() < 40 &&
                (actual.height - requested.height).abs() < 40;
          }, '真实窗口尺寸不符：$stage');
          final outer = wm.NativeSizeToSize(window.size).toSize();
          expect(outer.width, closeTo(requested.width, 2));
          expect(outer.height, closeTo(requested.height, 2));
        }
        await frames();
        await tester.ensureVisible(card(0));
        await frames();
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
        expect(
          firstCard.titleFontSize,
          closeTo(firstCard.compactText ? type.bodySmall : type.body, .01),
        );
        final image = find.descendant(
          of: first,
          matching: find.byType(ManagedImage),
        );
        await until(
          () => find
              .descendant(
                of: first,
                matching: find.byWidgetPredicate(
                  (w) => w is RawImage && w.image != null,
                ),
              )
              .evaluate()
              .isNotEmpty,
          '封面未实际解码',
        );
        final cover = tester.getRect(image);
        final name = title(0);
        assertFullText(name, _titles[0]);
        expect(tester.getRect(name).top, greaterThanOrEqualTo(cover.bottom));
        final sourceBadge = find.descendant(
          of: first,
          matching: find.text(labels[0]),
        );
        final versions = find.descendant(of: first, matching: find.text('2版本'));
        assertFullText(sourceBadge, labels[0]);
        assertFullText(versions, '2版本');
        for (final badge in [sourceBadge, versions]) {
          final rect = tester.getRect(badge);
          expect(cover.contains(rect.topLeft), isTrue);
          expect(rect.right, lessThanOrEqualTo(cover.right));
          expect(rect.bottom, lessThanOrEqualTo(cover.bottom));
        }
        expect(
          tester.getRect(sourceBadge).overlaps(tester.getRect(versions)),
          isFalse,
        );
        final visible = cards
            .evaluate()
            .map((e) => tester.getRect(find.byWidget(e.widget)))
            .toList();
        for (var i = 0; i < visible.length; i++) {
          for (var j = i + 1; j < visible.length; j++) {
            expect(visible[i].overlaps(visible[j]), isFalse);
          }
        }
        expect(tester.takeException(), isNull, reason: stage);
        final grid = tester.widget<GridView>(
          find.descendant(of: page, matching: find.byType(GridView)),
        );
        final delegate =
            grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
        await capture(stage);
        records.add({
          'stage': stage,
          'font_scale': nativeFontScale,
          'logical_width': logicalSize().width,
          'logical_height': logicalSize().height,
          'physical_width': view.physicalSize.width,
          'physical_height': view.physicalSize.height,
          'device_pixel_ratio': view.devicePixelRatio,
          'page_title_font_size': tester
              .widget<Text>(heading.first)
              .style
              ?.fontSize,
          'work_title_font_size': firstCard.titleFontSize,
          'card': geometry(first),
          'columns': delegate.crossAxisCount,
          'cover': geometry(image),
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
      await tap(
        find.descendant(
          of: find.byType(KonataPageHeader),
          matching: find.byIcon(Icons.tune_rounded),
        ),
      );
      await tap(find.text('仅多版本'));
      await until(() => controller.displayedItems.length == 2, '多版本筛选结果错误');
      expect(card(0), findsOneWidget);
      expect(card(1), findsOneWidget);
      expect(tester.takeException(), isNull);
      await capture('filter');
      await tap(find.text('仅多版本'));
      await until(() => controller.displayedItems.length == 6, '筛选恢复失败');
      await tap(card(0));
      final detail = find.byType(WorkDetailPage);
      await until(() => detail.evaluate().length == 1, '未进入真实详情');
      expect(
        find.descendant(of: detail, matching: find.text(_titles[0])),
        findsWidgets,
      );
      await tap(find.byKey(const ValueKey('detail_back_button')));
      await until(
        () => page.evaluate().length == 1 && card(0).evaluate().length == 1,
        '返回媒体库失败',
      );
      expect(controller.displayedItems.length, 6);
      expect(tester.takeException(), isNull);
      await capture('returned');
      final result = {
        'run': run,
        'platform': platform.name,
        'fixture': '隔离合成图片及媒体元数据，不启动真实解码',
        'capture_kind': windows
            ? 'native-window-flutter-client'
            : 'physical-display',
        'font_scale_is_local_override': false,
        'system_font_scale': nativeFontScale,
        'full_titles': true,
        'badges_contained': true,
        'filter_roundtrip': true,
        'detail_roundtrip': true,
        'fixture_count': 6,
        'cases': records,
      };
      binding.reportData = result;
      if (windows) {
        await File(
          '$outputPath/library-evidence.json',
        ).writeAsString(jsonEncode(result));
      } else {
        // 完整报告不经可能截断的系统日志；宿主确认读取后才退出运行器。
        final report = File(
          '/data/user/0/$_androidPackage/files/konata-library-$run-report.b64',
        );
        final ack = File(
          '/data/user/0/$_androidPackage/files/konata-library-$run-report.ack',
        );
        expect(report.existsSync(), isFalse);
        expect(ack.existsSync(), isFalse);
        await report.writeAsString(
          base64Encode(utf8.encode(jsonEncode(result))),
          flush: true,
        );
        debugPrint('LIBRARY_REPORT_READY=$run');
        await until(ack.existsSync, '宿主未确认完整验收报告');
        await ack.delete();
        await report.delete();
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await frames();
      await boot?.dispose();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
