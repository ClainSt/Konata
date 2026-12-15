import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

MediaSourceView _source({
  String address = 'https://fixture.invalid/book',
  String label = '画册',
  String? user,
  MediaSourceKind kind = MediaSourceKind.webdav,
}) => MediaSourceView(
  id: const SourceId.trusted('s'),
  kind: kind,
  label: label,
  location: address,
  username: user,
);

MediaVariant _page({
  int size = 1024,
  String path = 'Scans/01.png',
  String? remote,
}) => MediaVariant(
  id: 'same-id',
  workId: 'book',
  sourceId: 's',
  relativePath: path,
  fileName: '01.png',
  assetKind: AssetKind.scanGallery,
  fileSize: size,
  remoteFileId: remote,
);

Future<Uint8List> _png(int w, int h) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(const Color(0xff4095dc), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(w, h);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  late Directory root;
  late PhotosStorage photos;
  setUp(() {
    root = Directory.systemTemp.createTempSync('scan_replacement_');
    photos = PhotosStorage(overrideRoot: root);
  });
  tearDown(() => root.deleteSync(recursive: true));

  for (final change in ['云盘文件', '根目录', '账户', '来源协议', '路径', '大小']) {
    testWidgets('同编号替换$change后重新生成缩略图，重启后旧来源仍可复用', (tester) async {
      await tester.runAsync(() async {
        final cloud = change == '云盘文件';
        final src = cloud
            ? _source(kind: MediaSourceKind.cloudDrive)
            : _source();
        final first = _page(remote: cloud ? 'old-file' : null);
        final second = switch (change) {
          '云盘文件' => _page(remote: 'new-file'),
          '路径' => _page(path: 'Scans/other/01.png'),
          '大小' => _page(size: 2048),
          _ => first,
        };
        final moved = switch (change) {
          '根目录' => _source(address: 'https://fixture.invalid/second'),
          '账户' => _source(user: 'second'),
          '来源协议' => _source(kind: MediaSourceKind.smb),
          _ => src,
        };
        final tall = await _png(24, 48);
        final wide = await _png(48, 24);
        var opened = 0;
        ScanThumbnailScheduler create() => ScanThumbnailScheduler(
          photosStorage: PhotosStorage(overrideRoot: root),
          streamOpener: (_, _, _) async {
            opened++;
            return (
              stream: Stream<List<int>>.value(opened == 1 ? tall : wide),
              close: () async {},
            );
          },
        );
        Future<Uint8List> fetch(
          MediaVariant page,
          MediaSourceView source,
        ) async {
          final scheduler = create();
          try {
            final result = await scheduler
                .schedule(workId: 'book', variant: page, source: source)
                .future;
            expect(result, isNotEmpty);
            return result;
          } finally {
            scheduler.dispose();
          }
        }

        final initial = await fetch(first, src);
        final replaced = await fetch(second, moved);
        expect(opened, 2);
        expect(ImageHeaderParser.parseAspectRatio(initial), 0.5);
        expect(ImageHeaderParser.parseAspectRatio(replaced), 2.0);
        expect(await fetch(first, src), initial);
        expect(await fetch(second, moved), replaced);
        expect(opened, 2);
      });
    });
  }

  testWidgets('同编号替换路径和来源后重载卡片，仅改显示名则不重载', (tester) async {
    final seen = <(String, String)>[];
    final scheduler = ScanThumbnailScheduler(
      photosStorage: photos,
      streamOpener: (src, v, _) async {
        seen.add((src.location, v.relativePath));
        return (stream: const Stream<List<int>>.empty(), close: () async {});
      },
    );
    addTearDown(scheduler.dispose);
    Future<void> show(MediaSourceView src, MediaVariant v) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Center(
            child: SizedBox(
              width: 180,
              height: 240,
              child: ScanThumbnailCard(
                variant: v,
                source: src,
                scheduler: scheduler,
                showSeriesSharedBadge: false,
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 100; i++) {
        await tester.pump();
        if (find.byIcon(Icons.collections_outlined).evaluate().isNotEmpty) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
      expect(find.byIcon(Icons.collections_outlined), findsOneWidget);
    }

    final next = _page(path: 'Book/01.png');
    await show(_source(), _page());
    await show(_source(label: '重新命名'), _page());
    await show(_source(), next);
    final moved = _source(address: 'https://fixture.invalid/third');
    await show(moved, next);
    expect(seen, [
      (_source().location, 'Scans/01.png'),
      (_source().location, 'Book/01.png'),
      (moved.location, 'Book/01.png'),
    ]);
  });

  test('旧缩略图只在当前来源配置早于缓存时复用，云盘不回退到无编号缓存', () async {
    final page = _page();
    final bytes = CompactWebpEncoder.encodeRgba(
      rgba: Uint8List(8 * 16 * 4)..fillRange(0, 8 * 16 * 4, 255),
      width: 8,
      height: 16,
    );
    final file = await photos.writeScanThumbnail(
      workId: 'book',
      variantId: page.id,
      relativePath: page.relativePath,
      fileSize: page.fileSize,
      webpBytes: bytes,
    );
    final timestamp = file.lastModifiedSync().millisecondsSinceEpoch;
    final scheduler = ScanThumbnailScheduler(photosStorage: photos);
    addTearDown(scheduler.dispose);
    Future<Uint8List?> check(
      int updated, {
      bool cloud = false,
      String? remote,
    }) async {
      final source = MediaSourceRecord(
        id: const SourceId.trusted('s'),
        label: '画册',
        location: 'https://fixture.invalid/book',
        kind: cloud ? MediaSourceKind.cloudDrive : MediaSourceKind.webdav,
        updatedAtMs: updated,
      );
      final view = source.toReadView();
      expect(view.updatedAtMs, updated);
      return scheduler.readCachedThumbnailOnly(
        workId: 'book',
        source: view,
        variant: _page(remote: remote),
      );
    }

    expect(await check(timestamp - 10000), bytes);
    expect(await check(timestamp), isNull);
    expect(await check(timestamp + 10000), isNull);
    expect(await check(0), isNull);
    expect(await check(timestamp - 10000, cloud: true), isNull);
    expect(await check(timestamp - 10000, remote: 'new'), isNull);
  });

  test('同批预热合并，取消后不发布过时结果，下一轮仍可读缓存', () async {
    final page = _page();
    final src = _source();
    final bytes = CompactWebpEncoder.encodeRgba(
      rgba: Uint8List(8 * 16 * 4)..fillRange(0, 8 * 16 * 4, 255),
      width: 8,
      height: 16,
    );
    await photos.writeScanThumbnail(
      workId: 'book',
      variantId: page.id,
      relativePath: page.relativePath,
      fileSize: page.fileSize,
      source: src,
      webpBytes: bytes,
    );
    final scheduler = ScanThumbnailScheduler(photosStorage: photos);
    addTearDown(scheduler.dispose);
    Future<void> prewarm() => scheduler.prewarmCachedAndLocalAspectRatios(
      workId: 'book',
      variants: [page, page],
      sourcesById: {'s': src},
    );
    final cancelled = prewarm();
    scheduler.cancelAll();
    await cancelled;
    expect(scheduler.cachedAspectRatio(page.id), isNull);
    expect(scheduler.aspectRatioRevision.value, 0);
    final pending = prewarm();
    await prewarm();
    expect(scheduler.cachedAspectRatio(page.id), 0.5);
    await pending;
    expect(scheduler.aspectRatioRevision.value, 1);
  });

  testWidgets('同编号同大小本地图片路径变更后重新解析宽高比', (tester) async {
    await tester.runAsync(() async {
      final scheduler = ScanThumbnailScheduler(photosStorage: photos);
      addTearDown(scheduler.dispose);
      final src = _source(address: root.path, kind: MediaSourceKind.local);
      for (final wh in [(24, 48), (48, 24)]) {
        final name = 'page_${wh.$1}.png';
        final png = await _png(wh.$1, wh.$2);
        await File('${root.path}/$name').writeAsBytes(png);
        final page = _page(path: name);
        await scheduler.prewarmCachedAndLocalAspectRatios(
          workId: 'book',
          variants: [page],
          sourcesById: {'s': src},
        );
        expect(scheduler.cachedAspectRatio(page.id), wh.$1 / wh.$2);
      }
    });
  });
}
