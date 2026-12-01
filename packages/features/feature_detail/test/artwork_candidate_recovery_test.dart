import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/src/ui/detail_artwork_candidate_image.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/detail_test_fixtures.dart';

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 50 && !ready(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue);
}

void main() {
  testWidgets('预览解码失败回退同一候选原图而非改变选择身份', (tester) async {
    final requests = <String>[];
    final resolved = <String>[];
    Future<Uint8List> loader(
      String url, {
      int? targetWidth,
      TmdbImageSize? imageSize,
    }) async {
      requests.add(url);
      if (url == 'preview') return Uint8List.fromList([1, 2, 3, 4]);
      return kMinimalValidPngBytes;
    }

    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Center(
          child: SizedBox(
            width: 150,
            height: 225,
            child: DetailArtworkCandidateImage(
              previewPath: 'preview',
              originalPath: 'original',
              loader: loader,
              owner: 'work',
              artwork: ManagedArtwork.poster,
              decodeWidth: 480,
              fit: BoxFit.cover,
              compact: true,
              keyPrefix: 'test',
              onImageResolved: (_, _) => resolved.add('decoded'),
            ),
          ),
        ),
      ),
    );
    await _until(tester, () => resolved.isNotEmpty);
    expect(requests, ['preview', 'original']);
    expect(find.byKey(const ValueKey('test_original_0')), findsOneWidget);
    expect(find.text('图片加载失败，点击重试'), findsNothing);
    expect(find.text('图片解码失败，点击重试'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('明确取消不自动回退原图，手动重试仍可恢复同一候选', (tester) async {
    final requests = <String>[];
    var decoded = 0;
    Future<Uint8List> loader(
      String url, {
      int? targetWidth,
      TmdbImageSize? imageSize,
    }) async {
      requests.add(url);
      if (requests.length == 1) {
        throw ArtworkFetchFailure(ArtworkFetchFailureKind.cancelled);
      }
      return kMinimalValidPngBytes;
    }

    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Center(
          child: SizedBox(
            width: 180,
            height: 220,
            child: DetailArtworkCandidateImage(
              previewPath: 'preview',
              originalPath: 'original',
              loader: loader,
              owner: 'work',
              artwork: ManagedArtwork.poster,
              decodeWidth: 480,
              fit: BoxFit.cover,
              compact: true,
              keyPrefix: 'cancelled',
              onImageResolved: (_, _) => decoded++,
            ),
          ),
        ),
      ),
    );
    final retry = find.text('图片请求已取消，点击重试');
    await _until(tester, () => retry.evaluate().isNotEmpty);
    expect(requests, ['preview']);
    expect(decoded, 0);
    await tester.tap(retry);
    await tester.pump();
    await _until(tester, () => decoded == 1);
    expect(requests, ['preview', 'preview']);
    expect(retry, findsNothing);
    expect(find.byKey(const ValueKey('cancelled_preview_1')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手动重试仅更新当前候选缓存，其他已解码图片与选中态保留', (tester) async {
    var attempts = 0;
    var selected = 0;
    var decoded = 0;
    final refreshes = <bool>[];
    Future<Uint8List> loader(
      String url, {
      int? targetWidth,
      TmdbImageSize? imageSize,
      String? ownerWorkId,
      ManagedArtwork? artwork,
      bool? forceRefresh,
    }) async {
      expect(url, 'retry');
      expect(ownerWorkId, 'work');
      expect(artwork, ManagedArtwork.poster);
      refreshes.add(forceRefresh ?? false);
      attempts++;
      return forceRefresh == true
          ? kMinimalValidPngBytes
          : Uint8List.fromList([1, 2, 3, 4]);
    }

    final hostKey = GlobalKey();
    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Center(
          key: hostKey,
          child: SizedBox(
            width: 180,
            height: 220,
            child: GestureDetector(
              onTap: () => selected++,
              child: DetailArtworkCandidateImage(
                previewPath: 'retry',
                loader: loader,
                owner: 'work',
                artwork: ManagedArtwork.poster,
                decodeWidth: 480,
                fit: BoxFit.cover,
                compact: true,
                keyPrefix: 'test',
                onImageResolved: (_, _) => decoded++,
              ),
            ),
          ),
        ),
      ),
    );
    final retry = find.text('图片解码失败，点击重试');
    await _until(tester, () => retry.evaluate().isNotEmpty);
    final sentinel = MemoryImage(kMinimalValidPngBytes);
    await tester.runAsync(
      () => precacheImage(sentinel, hostKey.currentContext!),
    );
    await tester.pump();
    final cache = PaintingBinding.instance.imageCache;
    expect(cache.containsKey(sentinel), isTrue);
    await tester.tap(retry);
    await tester.pump();
    await _until(tester, () => decoded == 1);
    expect(attempts, 2);
    expect(refreshes, [false, true]);
    expect(selected, 0);
    expect(retry, findsNothing);
    expect(cache.containsKey(sentinel), isTrue);
    expect(find.byKey(const ValueKey('test_retry_1')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
