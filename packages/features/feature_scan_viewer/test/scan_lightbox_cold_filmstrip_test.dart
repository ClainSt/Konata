import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter/foundation.dart';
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
