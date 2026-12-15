import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

Future<Uint8List> _makePng(int width, int height, Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  testWidgets('扫图扩展轨道按舞台背景而非固定白字显示标题、大小及分卷', (tester) async {
    final root = Directory.systemTemp.createTempSync('konata_scan_contrast_');
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(() async {
      await db.close();
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final workId = WorkId('contrast_work');
    final sourceId = SourceId('contrast_source');
    db.library.works.upsert(WorkRecord(id: workId, title: '扫图对比度'));
    db.library.mediaSources.upsert(
      MediaSourceRecord(
        id: sourceId,
        kind: MediaSourceKind.webdav,
        label: '隔离源',
        location: 'https://fixture.invalid',
      ),
    );
    for (var i = 0; i < 2; i++) {
      db.library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId('contrast_$i'),
          workId: workId,
          sourceId: sourceId,
          relativePath: 'Scans/Vol.${i + 1}/page_$i.png',
          fileName: 'page_$i.png',
          fileSize: 1024,
          assetKind: AssetKind.scanGallery,
        ),
      );
    }
    final deps = FeatureScanViewerDependencies(
      databases: db,
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
      diagnosticLog: DiagnosticLogStore(),
      scopedPrefs: ScopedPrefsStore(db.userState),
      gatewayFactory: MediaSourceGatewayFactory(),
      photosStorage: PhotosStorage(overrideRoot: root),
      platform: KonataPlatform.windows,
      customStreamOpener: (_, _, _) async =>
          (stream: const Stream<List<int>>.empty(), close: () async {}),
    );
    for (final dark in [false, true, false]) {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            featureScanViewerDependenciesProvider.overrideWithValue(deps),
          ],
          child: MaterialApp(
            theme: KonataTheme.lightTheme(),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  height: 256,
                  child: Builder(
                    builder: (ctx) =>
                        featureScanViewerManifest.detailTabs.single.viewBuilder(
                              ViewSlotContext(
                                platformContext: ctx,
                                workId: workId,
                                arguments: {
                                  'inlineRail': true,
                                  'onDarkBackdrop': dark,
                                },
                              ),
                            )
                            as Widget,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)),
      );
      await tester.pumpAndSettle();
      final tile = find.byKey(const ValueKey('scan_inline_tile_contrast_0'));
      expect(tile, findsOneWidget);
      final palette = tester.element(tile).palette;
      final texts = tester
          .widgetList<EllipsisTextWithTooltip>(
            find.descendant(
              of: tile,
              matching: find.byType(EllipsisTextWithTooltip),
            ),
          )
          .toList();
      expect(texts, hasLength(2));
      expect(
        texts[0].style.color,
        dark ? KonataTheme.overlayWhiteTextStrong : palette.textPrimary,
      );
      expect(
        texts[1].style.color,
        dark ? KonataTheme.overlayWhiteTextSub : palette.textSecondary,
      );
      expect(
        tester
            .widget<KonataSecondaryFilterBar<String?>>(
              find.byType(KonataSecondaryFilterBar<String?>),
            )
            .onDarkBackdrop,
        dark,
      );
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
  group('ScanGalleryView 与 ScanLightboxDialog 组件及多视口测试', () {
    testWidgets('经 DetailTabContribution 挂载渲染双模式切换、滚动划走自动取消 ticket 与灯箱交互', (
      tester,
    ) async {
      final tempPhotos = Directory.systemTemp.createTempSync(
        'konata_widget_scans_',
      );
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(() async {
        await db.close();
        if (tempPhotos.existsSync()) {
          tempPhotos.deleteSync(recursive: true);
        }
      });

      late final Uint8List samplePng;
      await tester.runAsync(() async {
        samplePng = await _makePng(400, 300, const Color(0xFF4A90E2));
      });

      final workId = WorkId('w_widget_1');
      final sourceId = SourceId('src_dav');
      db.library.mediaSources.upsert(
        MediaSourceRecord(
          id: sourceId,
          kind: MediaSourceKind.webdav,
          label: '测试云盘源',
          location: 'https://dav.example.com/anime',
        ),
      );
      db.library.works.upsert(WorkRecord(id: workId, title: '画册测试作品'));

      for (var i = 0; i < 24; i++) {
        final vol = i < 12 ? 'Vol.1' : 'Vol.2';
        db.library.mediaVariants.upsert(
          MediaVariantRecord(
            id: VariantId('scan_$i'),
            workId: workId,
            sourceId: sourceId,
            relativePath: 'Scans/$vol/page_${i.toString().padLeft(2, '0')}.png',
            fileName: 'page_${i.toString().padLeft(2, '0')}.png',
            fileSize: samplePng.length,
            assetKind: AssetKind.scanGallery,
          ),
        );
      }

      final cancelledStreamIds = <String>[];
      final activeControllers = <String, StreamController<List<int>>>{};
      var blockThumbnailStreams = true;

      Future<({Stream<List<int>> stream, Future<void> Function() close})>
      streamOpener(
        MediaSourceView source,
        MediaVariant variant,
        int maxBytes,
      ) async {
        if (!blockThumbnailStreams) {
          return (
            stream: Stream<List<int>>.value(samplePng),
            close: () async {},
          );
        }
        late final StreamController<List<int>> ctrl;
        ctrl = StreamController<List<int>>(
          onCancel: () => cancelledStreamIds.add(variant.id),
        );
        activeControllers[variant.id] = ctrl;
        return (
          stream: ctrl.stream,
          close: () async {
            if (!ctrl.isClosed) await ctrl.close();
          },
        );
      }

      final prefsStore = ScopedPrefsStore(db.userState);
      final photosStorage = PhotosStorage(overrideRoot: tempPhotos);
      final deps = FeatureScanViewerDependencies(
        databases: db,
        storageRoot: PortableStorageRootService(
          overrideRootPath: tempPhotos.path,
        ),
        diagnosticLog: DiagnosticLogStore(),
        scopedPrefs: prefsStore,
        gatewayFactory: MediaSourceGatewayFactory(),
        photosStorage: photosStorage,
        platform: KonataPlatform.windows,
        customStreamOpener: streamOpener,
      );

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            featureScanViewerDependenciesProvider.overrideWithValue(deps),
          ],
          child: MaterialApp(
            theme: KonataTheme.darkTheme(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => SizedBox.expand(
                  child:
                      featureScanViewerManifest.detailTabs.single.viewBuilder(
                            ViewSlotContext(
                              platformContext: ctx,
                              workId: workId,
                              arguments: <String, Object?>{
                                'scrollController': scrollController,
                              },
                            ),
                          )
                          as Widget,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();

      // 1. 验证默认整齐网格（保序画框）渲染且分卷胶囊可见，此时首批在途流已建立。
      expect(
        find.byKey(const ValueKey('scan_gallery_uniform_list')),
        findsOneWidget,
      );
      expect(find.text('全部 (24)'), findsOneWidget);
      expect(find.text('Vol.1 (12)'), findsOneWidget);
      final scanTile = find.byKey(const ValueKey('scan_gallery_tile_scan_0'));
      expect(
        find.descendant(of: scanTile, matching: find.textContaining('Vol.1')),
        findsNothing,
      );
      expect(activeControllers.keys, isNotEmpty);
      final firstActiveId = activeControllers.keys.first;

      final point = tester.getCenter(scanTile);
      final initialDensity = prefsStore.read(scanGalleryPrefsSlice).density;
      Future<void> wheel(double dy) async {
        await tester.sendEventToBinding(
          PointerScrollEvent(position: point, scrollDelta: Offset(0, dy)),
        );
        await tester.pump();
      }

      expect(scrollController.position.maxScrollExtent, greaterThan(0));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      try {
        await wheel(80);
        expect(
          prefsStore.read(scanGalleryPrefsSlice).density,
          isNot(initialDensity),
        );
        expect(scrollController.offset, 0, reason: '调整画廊密度时不应同时纵向滚动');
        await wheel(-80);
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      await wheel(80);
      expect(scrollController.offset, greaterThan(0));
      scrollController.jumpTo(0);
      await tester.pump();

      // 2. 切换为自适应等高瀑布流并验证偏好已持久化。
      await tester.tap(find.text('等高流'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        find.byKey(const ValueKey('scan_gallery_justified_list')),
        findsOneWidget,
      );
      expect(
        prefsStore.read(scanGalleryPrefsSlice).mode,
        ScanGalleryMode.justified,
      );

      // 3. 切回整齐网格并快速滚动列表到底部，验证划出视口的卡片触发 ticket.cancel() 切断在途流。
      await tester.tap(find.text('保序画框'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      scrollController.jumpTo(scrollController.position.maxScrollExtent);
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      expect(cancelledStreamIds, contains(firstActiveId));

      // 4. 滚回顶部并开放即时流读取，点击第一张扫图打开高清灯箱验证完整交互。
      blockThumbnailStreams = false;
      scrollController.jumpTo(0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final beforeLightboxFiles = tempPhotos
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path)
          .toSet();

      await tester.tap(find.byKey(const ValueKey('scan_gallery_tile_scan_0')));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 150));

      expect(find.byType(ScanLightboxDialog), findsOneWidget);
      expect(find.text('page_00.png'), findsOneWidget);
      expect(find.textContaining('1 / 24'), findsOneWidget);
      expect(find.textContaining('400×300'), findsOneWidget);

      final viewer = find.byType(InteractiveViewer);
      final transform = tester
          .widget<InteractiveViewer>(viewer)
          .transformationController!;
      final startScale = transform.value.storage[0];
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(viewer),
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pump();
      expect(
        transform.value.storage[0],
        closeTo(startScale * 1.18, 0.001),
        reason: '同一次滚轮只缩放一次',
      );
      expect(scrollController.offset, 0);

      // 确认灯箱打开与读取原图期间绝不往磁盘写入任何文件。
      final afterLightboxFiles = tempPhotos
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path)
          .toSet();
      expect(afterLightboxFiles.difference(beforeLightboxFiles), isEmpty);

      // 键盘右箭头切至第二页，随后按 Esc 关闭灯箱。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('page_01.png'), findsOneWidget);
      expect(find.textContaining('2 / 24'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(ScanLightboxDialog), findsNothing);
      blockThumbnailStreams = true;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            featureScanViewerDependenciesProvider.overrideWithValue(deps),
          ],
          child: MaterialApp(
            theme: KonataTheme.darkTheme(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  height: 256,
                  child: ScanGalleryTabHost(workId: workId, inlineRail: true),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      final rail = find.byKey(const ValueKey('scan_gallery_inline_rail'));
      expect(rail, findsOneWidget);
      expect(tester.widget<ListView>(rail).scrollDirection, Axis.horizontal);
      expect(find.text('保序画框'), findsNothing);
      expect(find.byType(KonataDraggableScrollbar), findsNothing);
      await tester.drag(rail, const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(tester.widget<ListView>(rail).controller!.offset, greaterThan(0));
      expect(tester.takeException(), isNull);

      // 单一有效目录不应占用二级筛选行，历史分卷键也不能让原图不可达。
      blockThumbnailStreams = false;
      final singleId = WorkId('w_single_scan');
      db.library.works.upsert(WorkRecord(id: singleId, title: '单册'));
      for (var i = 0; i < 2; i++) {
        db.library.mediaVariants.upsert(
          MediaVariantRecord(
            id: VariantId('single_$i'),
            workId: singleId,
            sourceId: sourceId,
            relativePath: 'Scans/Booklet/page_$i.png',
            fileName: 'page_$i.png',
            fileSize: samplePng.length,
            assetKind: AssetKind.scanGallery,
          ),
        );
      }
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            featureScanViewerDependenciesProvider.overrideWithValue(deps),
          ],
          child: MaterialApp(
            theme: KonataTheme.darkTheme(),
            home: Scaffold(
              body: ScanGalleryTabHost(
                workId: singleId,
                initialVolumeKey: 'obsolete',
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump();
      expect(find.byType(KonataSecondaryFilterBar<String?>), findsNothing);
      expect(find.text('全部 (2)'), findsNothing);
      expect(
        find.byKey(const ValueKey('scan_gallery_tile_single_0')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('scan_gallery_tile_single_1')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('scan_gallery_tile_single_0')),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(ScanLightboxDialog), findsOneWidget);
      expect(find.textContaining('全部分卷'), findsNothing);
      expect(find.textContaining('1 / 2'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.textContaining('2 / 2'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(ScanLightboxDialog), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
    });

    testWidgets('手机竖屏/手机横屏/平板/桌面四视口布局零溢出且内存滑窗关闭即释放', (tester) async {
      final tempPhotos = Directory.systemTemp.createTempSync(
        'konata_viewport_test_',
      );
      addTearDown(() async {
        for (var attempt = 0; attempt < 40; attempt++) {
          if (!tempPhotos.existsSync()) return;
          try {
            await tempPhotos.delete(recursive: true);
            return;
          } on FileSystemException {
            if (attempt == 39) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
      });

      late final Uint8List samplePng;
      await tester.runAsync(() async {
        samplePng = await _makePng(640, 480, const Color(0xFF81B29A));
      });

      final photos = PhotosStorage(overrideRoot: tempPhotos);
      final scheduler = ScanThumbnailScheduler(
        photosStorage: photos,
        streamOpener: (source, variant, maxBytes) async =>
            (stream: Stream<List<int>>.value(samplePng), close: () async {}),
      );

      final loader = ScanLightboxLoader(
        gatewayFactory: MediaSourceGatewayFactory(),
        streamOpener: (source, variant, maxBytes) async =>
            (stream: Stream<List<int>>.value(samplePng), close: () async {}),
      );

      final source = MediaSourceView(
        id: SourceId('src_v'),
        kind: MediaSourceKind.webdav,
        label: '测试源',
        location: 'https://dav.example.com/scans',
      );
      final items = List<MediaVariant>.generate(
        8,
        (i) => MediaVariant(
          id: 'vp_$i',
          workId: 'w_vp',
          sourceId: 'src_v',
          relativePath: 'Scans/${i < 4 ? 'Vol.1' : 'Vol.2'}/0$i.png',
          fileName: '0$i.png',
          assetKind: AssetKind.scanGallery,
          fileSize: samplePng.length,
        ),
      );
      final summary = SupplementarySubclassifier.groupScanVariants(items);
      // 仅本布局用例预置真实微缩图缓存；流调度与取消仍由前一用例覆盖。
      await tester.runAsync(() async {
        final rgba = Uint8List.fromList(
          List<int>.generate(
            4 * 4 * 4,
            (i) => const [0x81, 0xB2, 0x9A, 0xFF][i % 4],
          ),
        );
        final webp = CompactWebpEncoder.encodeRgba(
          rgba: rgba,
          width: 4,
          height: 4,
        );
        for (final variant in items) {
          await photos.writeScanThumbnail(
            source: source,
            workId: 'w_vp',
            variantId: variant.id,
            relativePath: variant.relativePath,
            fileSize: variant.fileSize,
            webpBytes: webp,
          );
        }
      });

      final viewports =
          <
            ({
              String name,
              Size size,
              TargetPlatform targetPlatform,
              KonataPlatform konataPlatform,
            })
          >[
            (
              name: '手机竖屏 390x780',
              size: const Size(390, 780),
              targetPlatform: TargetPlatform.android,
              konataPlatform: KonataPlatform.androidPhone,
            ),
            (
              name: '手机横屏 780x390',
              size: const Size(780, 390),
              targetPlatform: TargetPlatform.android,
              konataPlatform: KonataPlatform.androidPhone,
            ),
            (
              name: '平板 1024x700',
              size: const Size(1024, 700),
              targetPlatform: TargetPlatform.android,
              konataPlatform: KonataPlatform.androidTablet,
            ),
            (
              name: '桌面 1440x900',
              size: const Size(1440, 900),
              targetPlatform: TargetPlatform.windows,
              konataPlatform: KonataPlatform.windows,
            ),
          ];

      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        for (final reduced in [false, true]) {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              FakeAccessibilityFeatures(disableAnimations: reduced);
          for (final vp in viewports) {
            debugDefaultTargetPlatformOverride = vp.targetPlatform;
            tester.view.physicalSize = vp.size;
            tester.view.devicePixelRatio = 1.0;

            final galleryCtrl = ScrollController();
            await tester.pumpWidget(
              MaterialApp(
                theme: KonataTheme.darkTheme(),
                home: Scaffold(
                  body: ScanGalleryView(
                    workId: WorkId('w_vp'),
                    workTitle: vp.name,
                    items: items,
                    sourcesById: {'src_v': source},
                    scanSummary: summary,
                    scheduler: scheduler,
                    scrollController: galleryCtrl,
                    prewarmOnMount: false,
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await tester.pump();
            expect(
              tester.takeException(),
              isNull,
              reason: '${vp.name} 画廊存在布局异常',
            );

            // 按真实正文约束排版，轨道单独占位，两个画廊模式都不再叠加旧右留白。
            final scrollbar = find.byType(KonataDraggableScrollbar);
            final uniform = find.byKey(
              const ValueKey('scan_gallery_uniform_list'),
            );
            final barRect = tester.getRect(scrollbar);
            final contentRect = tester.getRect(uniform);
            expect(
              barRect.right - contentRect.right,
              greaterThanOrEqualTo(
                KonataTheme.scrollbarMaxThickness +
                    KonataTheme.scrollbarContentGap,
              ),
            );
            expect(
              (tester.widget<ListView>(uniform).padding! as EdgeInsets).right,
              0,
            );
            await tester.tap(find.text('等高流'));
            await tester.pump();
            final justified = find.byKey(
              const ValueKey('scan_gallery_justified_list'),
            );
            expect(
              tester.getRect(justified).width,
              closeTo(contentRect.width, 0.01),
            );
            expect(
              (tester.widget<ListView>(justified).padding! as EdgeInsets).right,
              0,
            );
            for (final tile in find.byType(ScanThumbnailCard).evaluate()) {
              final rect = tester.getRect(find.byWidget(tile.widget));
              expect(
                rect.right,
                lessThanOrEqualTo(contentRect.right + 0.1),
                reason: vp.name,
              );
            }
            expect(tester.takeException(), isNull, reason: '${vp.name} 等高流越界');
            // 通过实际入口验证移动端独立页面及桌面弹窗，关闭后释放内存滑窗。
            final memoryWindow = ScanLightboxMemoryWindow();
            await tester.pumpWidget(
              MaterialApp(
                theme: KonataTheme.darkTheme(),
                home: Scaffold(
                  body: Builder(
                    builder: (context) => GestureDetector(
                      onTap: () => unawaited(
                        showScanLightboxDialog(
                          context,
                          workId: WorkId('w_vp'),
                          workTitle: vp.name,
                          scans: items,
                          sourcesById: {'src_v': source},
                          initialVariant: items.first,
                          scanSummary: summary,
                          scheduler: scheduler,
                          loader: loader,
                          memoryWindow: memoryWindow,
                          platform: vp.konataPlatform,
                        ),
                      ),
                      child: const Text('打开画册'),
                    ),
                  ),
                ),
              ),
            );
            galleryCtrl.dispose();
            await tester.pump();
            await tester.tap(find.text('打开画册'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            final viewer = find.byType(ScanLightboxDialog);
            expect(viewer, findsOneWidget);
            final route = ModalRoute.of(tester.element(viewer))!;
            final isMobile = vp.konataPlatform != KonataPlatform.windows;
            final bars = find.descendant(
              of: viewer,
              matching: find.byType(KonataSystemBars),
            );
            expect(bars, isMobile ? findsOneWidget : findsNothing);
            if (isMobile) {
              expect(
                tester.widget<KonataSystemBars>(bars).statusSurface,
                KonataTheme.cinemaObsidian,
              );
            }
            expect(route.opaque, isMobile);
            expect(
              route.transitionDuration,
              reduced ? Duration.zero : KonataOverlayStyle.enterDuration,
              reason: vp.name,
            );
            expect(
              route.reverseTransitionDuration,
              reduced ? Duration.zero : KonataOverlayStyle.exitDuration,
              reason: vp.name,
            );
            final filmstrip = find.byKey(
              const ValueKey('scan_lightbox_filmstrip'),
            );
            final tiles = find.descendant(
              of: filmstrip,
              matching: find.byType(AnimatedContainer),
            );
            expect(tiles, findsWidgets);
            for (final tile in tester.widgetList<AnimatedContainer>(tiles)) {
              expect(
                tile.duration,
                reduced ? Duration.zero : KonataTheme.motionFast,
              );
            }

            if (isMobile) {
              expect(tester.getSize(viewer), vp.size);
              expect(find.byType(Dialog), findsNothing);
              expect(find.byIcon(Icons.fullscreen_exit_rounded), findsNothing);
              expect(find.byIcon(Icons.fullscreen_rounded), findsNothing);
              expect(find.text('打开画册'), findsNothing);
            } else {
              expect(find.byType(Dialog), findsOneWidget);
            }
            for (
              var round = 0;
              round < 20 && memoryWindow.totalBytes == 0;
              round++
            ) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 25)),
              );
              await tester.pump(const Duration(milliseconds: 25));
            }
            expect(
              tester.takeException(),
              isNull,
              reason: '${vp.name} 灯箱存在布局异常',
            );
            expect(memoryWindow.totalBytes, greaterThan(0));
            if (vp.size.width == 390) {
              final tile = tiles.at(3);
              final clip = find
                  .descendant(of: tile, matching: find.byType(ClipRRect))
                  .first;
              final imageSize = tester.getSize(clip);
              final controller = tester
                  .widget<ListView>(
                    find.descendant(
                      of: filmstrip,
                      matching: find.byType(ListView),
                    ),
                  )
                  .controller!;
              expect(controller.offset, 0);
              await tester.tap(tile);
              await tester.pump();
              if (reduced) {
                expect(controller.offset, greaterThan(0), reason: '减弱动效直接定位胶片');
              } else {
                await tester.pump(const Duration(milliseconds: 45));
                expect(controller.offset, greaterThan(0));
              }
              await tester.pump(KonataTheme.motionFast);
              expect(tester.getSize(clip), imageSize);
              for (var round = 0; round < 40; round++) {
                await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 25)),
                );
                await tester.pump(const Duration(milliseconds: 25));
                if (memoryWindow.get(items[3].id) != null) break;
              }
              expect(memoryWindow.get(items[3].id), isNotNull);
              expect(tester.takeException(), isNull);
            }

            // 通过页面返回栈退出，确认底层页面和内存滑窗均正确恢复。
            Navigator.of(tester.element(viewer)).pop();
            await tester.pumpAndSettle();
            expect(viewer, findsNothing);
            expect(find.text('打开画册'), findsOneWidget);
            expect(memoryWindow.totalBytes, 0);
            expect(memoryWindow.isEmpty, isTrue);
          }
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
        scheduler.dispose();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)),
        );
      }
    });
  });
}
