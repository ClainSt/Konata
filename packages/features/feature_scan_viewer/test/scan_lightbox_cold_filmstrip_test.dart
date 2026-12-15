import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

Future<Uint8List> _png(int width, int height, Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  testWidgets('原图解码失败仍保留清晰可用的占位，并可只重试原图', (tester) async {
    final root = Directory.systemTemp.createTempSync('retry_full_');
    const source = MediaSourceView(
      id: SourceId.trusted('source'),
      kind: MediaSourceKind.webdav,
      label: '画册',
      location: 'https://fixture.invalid',
    );
    const page = MediaVariant(
      id: 'one',
      workId: 'book',
      sourceId: 'source',
      relativePath: 'Scans/one.png',
      fileName: 'one.png',
      assetKind: AssetKind.scanGallery,
      fileSize: 123,
    );
    final photos = PhotosStorage(overrideRoot: root);
    final scheduler = ScanThumbnailScheduler(photosStorage: photos);
    addTearDown(() async {
      scheduler.dispose();
      if (root.existsSync()) await root.delete(recursive: true);
    });
    late Uint8List png;
    await tester.runAsync(() async {
      png = await _png(64, 48, const Color(0xff25ac64));
      await photos.writeScanThumbnail(
        workId: 'book',
        title: '画册',
        variantId: page.id,
        relativePath: page.relativePath,
        fileSize: page.fileSize,
        source: source,
        webpBytes: CompactWebpEncoder.encodeRgba(
          rgba: Uint8List(64 * 4)..fillRange(0, 256, 227),
          width: 8,
          height: 8,
        ),
      );
    });
    var reads = 0;
    final loader = ScanLightboxLoader(
      gatewayFactory: MediaSourceGatewayFactory(),
      streamOpener: (_, _, _) async {
        reads++;
        return (
          stream: Stream<List<int>>.value(
            reads == 1 ? png.sublist(0, 32) : png,
          ),
          close: () async {},
        );
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: ScanLightboxDialog(
          workId: const WorkId.trusted('book'),
          workTitle: '画册',
          scans: [page],
          sourcesById: {source.id.value: source},
          initialVariant: page,
          loader: loader,
          scheduler: scheduler,
          platform: KonataPlatform.androidPhone,
        ),
      ),
    );
    final retry = find.text('重试原图');
    Future<void> waitReady(int width) async {
      final raw = find.descendant(
        of: find.byType(InteractiveViewer),
        matching: find.byType(RawImage),
      );
      bool ready() => tester
          .widgetList<RawImage>(raw)
          .any((image) => image.image?.width == width);
      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 10));
        if (ready() && (width != 8 || retry.evaluate().isNotEmpty)) break;
      }
      expect(ready(), isTrue);
      expect(tester.takeException(), isNull);
    }

    await waitReady(8);
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await waitReady(64);
    expect(reads, 2);
    expect(retry, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final small in [true, false]) {
    testWidgets('损坏的 WebP 像素不阻断${small ? '画廊卡片重建' : '灯箱胶片预览'}', (tester) async {
      final root = Directory.systemTemp.createTempSync('damaged_thumb_');
      const source = MediaSourceView(
        id: SourceId.trusted('fixture'),
        kind: MediaSourceKind.webdav,
        label: '画册',
        location: 'https://example.invalid',
      );
      const page = MediaVariant(
        id: 'corrupt',
        workId: 'book',
        sourceId: 'fixture',
        relativePath: 'Scans/image.png',
        fileName: 'image.png',
        assetKind: AssetKind.scanGallery,
        fileSize: 256,
      );
      const other = MediaVariant(
        id: 'other',
        workId: 'book',
        sourceId: 'fixture',
        relativePath: 'Scans/other.png',
        fileName: 'other.png',
        assetKind: AssetKind.scanGallery,
        fileSize: 256,
      );
      final photos = PhotosStorage(overrideRoot: root);
      late Uint8List png;
      final corrupt = CompactWebpEncoder.encodeRgba(
        rgba: Uint8List(64 * 4)..fillRange(0, 256, 240),
        width: 8,
        height: 8,
      );
      corrupt.fillRange(25, corrupt.length, 255);
      expect(ImageHeaderParser.parseAspectRatio(corrupt), 1.0);
      await tester.runAsync(() async {
        png = await _png(64, 48, const Color(0xff25ac64));
        await photos.writeScanThumbnail(
          workId: 'book',
          title: '画册',
          variantId: page.id,
          relativePath: page.relativePath,
          fileSize: page.fileSize,
          source: source,
          webpBytes: corrupt,
        );
      });
      final window = ScanLightboxMemoryWindow();
      window.put(
        ScanMemoryWindowEntry(variantId: other.id, pageIndex: 1, bytes: png),
      );
      var thumbnailReads = 0;
      var imageReads = 0;
      final scheduler = ScanThumbnailScheduler(
        photosStorage: photos,
        streamOpener: (_, _, _) async {
          thumbnailReads++;
          return (stream: Stream<List<int>>.value(png), close: () async {});
        },
      );
      addTearDown(() async {
        scheduler.dispose();
        if (root.existsSync()) await root.delete(recursive: true);
      });
      final loader = ScanLightboxLoader(
        gatewayFactory: MediaSourceGatewayFactory(),
        streamOpener: (_, _, _) async {
          imageReads++;
          return (stream: Stream<List<int>>.value(png), close: () async {});
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: small
              ? Center(
                  child: SizedBox(
                    width: 180,
                    height: 240,
                    child: ScanThumbnailCard(
                      workId: 'book',
                      workTitle: '画册',
                      variant: page,
                      source: source,
                      scheduler: scheduler,
                      showSeriesSharedBadge: false,
                      onTap: () {},
                    ),
                  ),
                )
              : ScanLightboxDialog(
                  workId: const WorkId.trusted('book'),
                  workTitle: '画册',
                  scans: [page, other],
                  memoryWindow: window,
                  sourcesById: {source.id.value: source},
                  initialVariant: page,
                  loader: loader,
                  scheduler: scheduler,
                  platform: KonataPlatform.windows,
                ),
        ),
      );
      final region = small
          ? find.byType(ScanThumbnailCard)
          : find.byKey(const ValueKey('scan_lightbox_filmstrip'));
      final raw = find.descendant(of: region, matching: find.byType(RawImage));
      bool ready() =>
          tester
              .widgetList<RawImage>(raw)
              .where((image) => image.image != null)
              .length ==
          (small ? 1 : 2);
      for (var i = 0; i < 100 && !ready(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(region, findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(ready(), isTrue);
      expect(thumbnailReads, small ? 1 : 0);
      expect(imageReads, small ? 0 : 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final cached in [false, true]) {
    testWidgets('原图解码失败后清除坏帧并可手动重试，预读缓存 $cached', (tester) async {
      final root = Directory.systemTemp.createTempSync('scan_retry_');
      final scheduler = ScanThumbnailScheduler(
        photosStorage: PhotosStorage(overrideRoot: root),
      );
      addTearDown(() async {
        scheduler.dispose();
        if (root.existsSync()) await root.delete(recursive: true);
      });
      final window = ScanLightboxMemoryWindow();
      const source = MediaSourceView(
        id: SourceId.trusted('source'),
        kind: MediaSourceKind.webdav,
        label: '画册',
        location: 'https://example.invalid',
      );
      late Uint8List png;
      await tester.runAsync(() async {
        png = await _png(64, 48, const Color(0xff9121a1));
      });
      final corrupt = Uint8List.fromList(png.sublist(0, 32));
      final page = MediaVariant(
        id: 'one',
        workId: 'book',
        sourceId: source.id.value,
        relativePath: 'scan/one.png',
        fileName: 'one.png',
        assetKind: AssetKind.scanGallery,
        fileSize: png.length,
      );
      var reads = 0;
      if (cached) {
        window.put(
          ScanMemoryWindowEntry(
            variantId: page.id,
            pageIndex: 0,
            bytes: corrupt,
          ),
        );
      }
      final loader = ScanLightboxLoader(
        gatewayFactory: MediaSourceGatewayFactory(),
        streamOpener: (_, _, _) async {
          reads++;
          return (
            stream: Stream<List<int>>.value(
              !cached && reads == 1 ? corrupt : png,
            ),
            close: () async {},
          );
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: ScanLightboxDialog(
            workId: const WorkId.trusted('book'),
            workTitle: '画册',
            scans: [page],
            sourcesById: {source.id.value: source},
            initialVariant: page,
            scheduler: scheduler,
            loader: loader,
            memoryWindow: window,
            platform: KonataPlatform.androidPhone,
          ),
        ),
      );
      Future<void> waitUntil(bool Function() ready) async {
        for (var i = 0; i < 80 && !ready(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
      }

      await waitUntil(() => find.text('重新加载').evaluate().isNotEmpty);
      expect(find.text('重新加载'), findsOneWidget);
      expect(window.contains(page.id), isFalse);
      expect(tester.takeException(), isNull);
      expect(reads, cached ? 0 : 1);
      await tester.tap(find.text('重新加载'));
      await waitUntil(() => window.contains(page.id));
      expect(reads, cached ? 1 : 2);
      expect(window.peek(page.id)?.bytes, orderedEquals(png));
      expect(find.text('重新加载'), findsNothing);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final mode in ['翻页接管', '容量不足', '预读失败', '连续翻页']) {
    testWidgets('灯箱相邻页预读 $mode', (tester) async {
      final root = Directory.systemTemp.createTempSync('konata_adjacent_');
      late Uint8List png;
      await tester.runAsync(() async {
        png = await _png(64, 48, const Color(0xff216385));
      });
      final scheduler = ScanThumbnailScheduler(
        photosStorage: PhotosStorage(overrideRoot: root),
      );
      addTearDown(() async {
        scheduler.dispose();
        if (root.existsSync()) await root.delete(recursive: true);
      });
      const source = MediaSourceView(
        id: SourceId.trusted('fixture'),
        kind: MediaSourceKind.webdav,
        label: '画册',
        location: 'https://fixture.invalid',
      );
      final scans = [
        for (final id in ['one', 'two', if (mode == '连续翻页') 'three'])
          MediaVariant(
            id: id,
            workId: 'book',
            sourceId: source.id.value,
            relativePath: 'Scans/$id.png',
            fileName: '$id.png',
            assetKind: AssetKind.scanGallery,
            fileSize: png.length,
          ),
      ];
      final window = ScanLightboxMemoryWindow(
        maxTotalBytes: mode == '容量不足' ? png.length : png.length * 4,
      );
      window.put(
        ScanMemoryWindowEntry(variantId: 'one', pageIndex: 0, bytes: png),
      );
      final requests = <String>[];
      var closed = 0;
      final second = StreamController<List<int>>();
      final loader = ScanLightboxLoader(
        gatewayFactory: MediaSourceGatewayFactory(),
        streamOpener: (_, variant, _) async {
          requests.add(variant.id);
          if (variant.id == 'two' && requests.length == 1 && mode != '容量不足') {
            return (
              stream: second.stream,
              close: () async {
                closed++;
                await second.close();
              },
            );
          }
          return (
            stream: Stream<List<int>>.value(png),
            close: () async {
              closed++;
            },
          );
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: ScanLightboxDialog(
            workId: const WorkId.trusted('book'),
            workTitle: '画册',
            scans: scans,
            sourcesById: {source.id.value: source},
            initialVariant: scans.first,
            scheduler: scheduler,
            loader: loader,
            memoryWindow: window,
            platform: KonataPlatform.androidPhone,
          ),
        ),
      );
      await tester.pump();
      Future<void> advance([int times = 8]) async {
        for (var i = 0; i < times; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
      }

      await advance(2);
      expect(requests, mode == '容量不足' ? isEmpty : equals(['two']));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await advance();
      if (mode == '容量不足') {
        expect(requests, ['two']);
        expect(window.contains('two'), isTrue);
        expect(window.contains('one'), isFalse);
        expect(window.totalBytes, png.length);
      } else if (mode == '连续翻页') {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        await advance();
        expect(find.textContaining('3 / 3'), findsOneWidget);
        expect(window.contains('three'), isTrue);
        expect(second.isClosed, isTrue);
        expect(requests.take(2), ['two', 'three']);
      } else {
        expect(requests, ['two']);
        expect(second.isClosed, isFalse);
        if (mode == '预读失败') {
          second.addError(StateError('预读连接断开'));
        } else {
          second.add(png);
        }
        await second.close();
        await advance();
        if (mode == '预读失败') {
          expect(find.text('重新加载'), findsOneWidget);
          await tester.tap(find.text('重新加载'));
          await advance();
          expect(requests, ['two', 'two']);
        }
        expect(window.contains('two'), isTrue);
        expect(find.textContaining('2 / 2'), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(closed, requests.length);
      expect(tester.takeException(), isNull);
    });
  }
  for (final mode in ['初始定位', '重显定位', '无缓存重试', '缩略图重试']) {
    testWidgets('灯箱从画册后段打开并隐藏工具栏后支持$mode', (tester) async {
      final root = Directory.systemTemp.createTempSync('konata_lightbox_');
      final photos = PhotosStorage(overrideRoot: root);
      final scheduler = ScanThumbnailScheduler(photosStorage: photos);
      addTearDown(() async {
        scheduler.dispose();
        if (root.existsSync()) await root.delete(recursive: true);
      });
      const source = MediaSourceView(
        id: SourceId.trusted('fixture'),
        kind: MediaSourceKind.webdav,
        label: '画册',
        location: 'https://fixture.invalid',
      );
      final scans = [
        for (var i = 1; i <= 50; i++)
          MediaVariant(
            id: 'page-$i',
            workId: 'book',
            sourceId: source.id.value,
            relativePath: 'Scans/$i.png',
            fileName: '$i.png',
            assetKind: AssetKind.scanGallery,
            fileSize: 100,
          ),
      ];
      late final Uint8List png;
      await tester.runAsync(() async {
        png = await _png(64, 48, const Color(0xFFBA5272));
        if (mode == '缩略图重试') {
          final page = scans[40];
          await photos.writeScanThumbnail(
            source: source,
            workId: page.workId,
            title: '画册',
            variantId: page.id,
            relativePath: page.relativePath,
            fileSize: page.fileSize,
            webpBytes: CompactWebpEncoder.encodeRgba(
              rgba: Uint8List(4 * 4 * 4)..fillRange(0, 64, 255),
              width: 4,
              height: 4,
            ),
          );
        }
      });
      final window = ScanLightboxMemoryWindow();
      var offline = mode.endsWith('重试');
      for (final (index, page) in scans.indexed) {
        if (offline && index == 40) continue;
        window.put(
          ScanMemoryWindowEntry(
            variantId: page.id,
            pageIndex: index,
            bytes: png,
          ),
        );
      }
      var attempts = 0;
      final loader = ScanLightboxLoader(
        gatewayFactory: MediaSourceGatewayFactory(),
        streamOpener: (_, variant, _) async {
          attempts++;
          if (offline) throw StateError('原图读取失败');
          return (stream: Stream<List<int>>.value(png), close: () async {});
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: ScanLightboxDialog(
            workId: const WorkId.trusted('book'),
            workTitle: '画册',
            scans: scans,
            sourcesById: {source.id.value: source},
            initialVariant: scans[39],
            scheduler: scheduler,
            loader: loader,
            memoryWindow: window,
            platform: KonataPlatform.androidPhone,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final strip = find.byKey(const ValueKey('scan_lightbox_filmstrip'));
      final viewer = find.byType(InteractiveViewer);
      Future<void> toggleBars() async {
        await tester.tap(viewer);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpAndSettle();
      }

      Future<void> waitFor(bool Function() ready) async {
        for (var i = 0; i < 100 && !ready(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(ready(), isTrue);
      }

      expect(find.textContaining('40 / 50'), findsOneWidget);
      if (mode == '初始定位') {
        expect(
          find.descendant(of: strip, matching: find.text('40')).hitTestable(),
          findsWidgets,
        );
      } else {
        await toggleBars();
        expect(strip, findsNothing);
        if (mode == '重显定位') {
          for (var i = 0; i < 10; i++) {
            await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
            await tester.pump();
          }
          await toggleBars();
          expect(find.textContaining('50 / 50'), findsOneWidget);
          expect(
            find.descendant(of: strip, matching: find.text('50')).hitTestable(),
            findsWidgets,
          );
        } else {
          final before = attempts;
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await waitFor(() => attempts > before);
          await tester.pump();
          if (mode == '缩略图重试') {
            expect(viewer, findsOneWidget);
            expect(find.text('重试原图'), findsOneWidget);
          } else {
            expect(find.text('重新加载'), findsOneWidget);
          }
          expect(find.textContaining('41 / 50'), findsOneWidget);
          expect(strip, findsOneWidget);
          offline = false;
          await tester.tap(find.text(mode == '缩略图重试' ? '重试原图' : '重新加载'));
          await waitFor(() => window.contains('page-41'));
          expect(viewer, findsOneWidget);
          expect(find.text('重试原图'), findsNothing);
        }
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(scheduler.isRemotePaused, isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('冷缓存灯箱已读原图生成实际胶片预览，不重复远程读取', (tester) async {
    final root = Directory.systemTemp.createTempSync('konata_cold_filmstrip_');
    final photos = PhotosStorage(overrideRoot: root);
    late Uint8List first;
    late Uint8List second;
    await tester.runAsync(() async {
      first = await _png(640, 480, const Color(0xFFBA5272));
      second = await _png(480, 640, const Color(0xFF5272BA));
    });
    final bytes = {'page-a': first, 'page-b': second};
    final loads = <String>[];
    var thumbnailLoads = 0;
    final scheduler = ScanThumbnailScheduler(
      photosStorage: photos,
      streamOpener: (_, _, _) async {
        thumbnailLoads++;
        throw StateError('灯箱不得追加远程微缩图请求');
      },
    );
    final loader = ScanLightboxLoader(
      gatewayFactory: MediaSourceGatewayFactory(),
      streamOpener: (_, variant, _) async {
        loads.add(variant.id);
        return (
          stream: Stream<List<int>>.value(bytes[variant.id]!),
          close: () async {},
        );
      },
    );
    final window = ScanLightboxMemoryWindow(maxEntries: 2);
    const source = MediaSourceView(
      id: SourceId.trusted('cold-filmstrip-source'),
      kind: MediaSourceKind.webdav,
      label: '隔离只读源',
      location: 'https://fixture.invalid',
    );
    final scans = [
      for (final entry in bytes.entries)
        MediaVariant(
          id: entry.key,
          workId: 'cold-filmstrip-work',
          sourceId: source.id.value,
          relativePath: 'Scans/${entry.key}.png',
          fileName: '${entry.key}.png',
          assetKind: AssetKind.scanGallery,
          fileSize: entry.value.length,
        ),
    ];
    addTearDown(() async {
      scheduler.dispose();
      if (root.existsSync()) await root.delete(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => GestureDetector(
              onTap: () => unawaited(
                showScanLightboxDialog(
                  context,
                  workId: const WorkId.trusted('cold-filmstrip-work'),
                  workTitle: '冷缓存画册',
                  scans: scans,
                  sourcesById: {source.id.value: source},
                  initialVariant: scans.first,
                  scheduler: scheduler,
                  loader: loader,
                  memoryWindow: window,
                  platform: KonataPlatform.androidPhone,
                ),
              ),
              child: const Text('打开冷缓存画册'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开冷缓存画册'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final filmstrip = find.byKey(const ValueKey('scan_lightbox_filmstrip'));
    final images = find.descendant(of: filmstrip, matching: find.byType(Image));
    final rawImages = find.descendant(
      of: filmstrip,
      matching: find.byType(RawImage),
    );
    for (var round = 0; round < 100; round++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 25));
      if (window.length == 2 &&
          tester
                  .widgetList<RawImage>(rawImages)
                  .where((raw) => raw.image != null)
                  .length ==
              2) {
        break;
      }
    }
    expect(window.length, 2, reason: '当前与邻页原图均已加载');
    expect(loads, ['page-a', 'page-b']);
    expect(thumbnailLoads, 0);
    expect(scheduler.isRemotePaused, isTrue);
    expect(images, findsNWidgets(2), reason: '已读原图不能永久显示编号占位');
    expect(
      tester.widgetList<RawImage>(rawImages).where((raw) => raw.image != null),
      hasLength(2),
    );
    for (final image in tester.widgetList<Image>(images)) {
      final provider = image.image as MemoryImage;
      final dimensions = ImageHeaderParser.parseDimensions(provider.bytes)!;
      expect(dimensions.width, lessThanOrEqualTo(160));
      expect(dimensions.height, lessThanOrEqualTo(160));
    }
    expect(window.peek('page-a')!.bytes, first);
    expect(window.peek('page-b')!.bytes, second);
    await tester.runAsync(() async {
      for (final scan in scans) {
        expect(
          await scheduler.readCachedThumbnailOnly(
            source: source,
            workId: 'cold-filmstrip-work',
            workTitle: '冷缓存画册',
            variant: scan,
          ),
          isNull,
          reason: '灯箱预览与原图均不落盘',
        );
      }
    });
    Navigator.of(tester.element(filmstrip)).pop();
    await tester.pumpAndSettle();
    expect(window.isEmpty, isTrue);
    expect(scheduler.isRemotePaused, isFalse);
    expect(tester.takeException(), isNull);
  });
}
