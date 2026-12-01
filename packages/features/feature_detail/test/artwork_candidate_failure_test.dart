import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:feature_detail/src/ui/detail_artwork_candidate_image.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/detail_test_fixtures.dart';

final class _FaultingCache implements ArtworkCacheStore {
  _FaultingCache(this.invalidPayload);
  final bool invalidPayload;
  int reads = 0;

  @override
  Future<Uint8List?> read(
    String key, {
    int minimumQuality = 0,
    String? owner,
    PhotoSubfolder? subfolder,
  }) async {
    reads++;
    if (invalidPayload) return Uint8List.fromList('<html>错误页</html>'.codeUnits);
    throw const FileSystemException('模拟远程缓存读取失败');
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? owner,
    int quality = 0,
    PhotoSubfolder? subfolder,
  }) async {}

  @override
  Future<Uint8List?> readLocalWorkFile({
    required String owner,
    required PhotoSubfolder subfolder,
    required String fileName,
  }) async => null;
}

void main() {
  for (final (name, message, handler) in <(String, String, HttpTestHandler)>[
    (
      '不存在',
      '图源返回不存在，点击重试',
      (_, _) => KonataHttpResponse.text('', statusCode: 404),
    ),
    (
      '响应失败',
      '图源响应异常，点击重试',
      (_, _) => KonataHttpResponse.text('', statusCode: 503),
    ),
    (
      '无效格式',
      '图片数据无效，点击重试',
      (_, _) => KonataHttpResponse.text('<html>错误页</html>'),
    ),
    (
      '解码失败',
      '图片解码失败，点击重试',
      (_, _) => KonataHttpResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList([1, 2, 3, 4]),
      ),
    ),
    ('超时', '网络请求失败，点击重试', (_, _) => throw TimeoutException('模拟超时')),
    ('连接失败', '网络请求失败，点击重试', (_, _) => throw const SocketException('模拟连接失败')),
    ('本地不存在', '本地图片不存在，点击重试', (_, _) => throw StateError('本地路径不应请求网络')),
    (
      '缓存读取失败',
      '图源返回不存在，缓存读取失败，点击重试',
      (_, _) => KonataHttpResponse.text('', statusCode: 404),
    ),
    (
      '缓存数据无效',
      '图源返回不存在，缓存数据无效，点击重试',
      (_, _) => KonataHttpResponse.text('', statusCode: 404),
    ),
  ]) {
    testWidgets('真实详情图片加载链终态区分$name并允许单图重试', (tester) async {
      var online = false;
      var requests = 0;
      final cache = name.startsWith('缓存')
          ? _FaultingCache(name == '缓存数据无效')
          : null;
      if (cache != null) {
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      final (harness, container) = (await tester.runAsync(() async {
        final harness = await DetailTestHarness.create(
          httpHandler: (method, uri) {
            requests++;
            return online
                ? KonataHttpResponse(
                    statusCode: 200,
                    bodyBytes: kMinimalValidPngBytes,
                  )
                : handler(method, uri);
          },
        );
        final container = ProviderContainer(
          overrides: [
            featureDetailDependenciesProvider.overrideWithValue(
              harness.buildDependencies(),
            ),
            if (cache != null)
              detailTmdbServiceProvider.overrideWithValue(
                TmdbService(
                  httpClient: harness.httpClient,
                  artworkCache: cache,
                ),
              ),
          ],
        );
        addTearDown(container.dispose);
        return (harness, container);
      }))!;
      final loader = container.read(detailManagedImageLoaderProvider);
      final path = name == '本地不存在'
          ? File('${harness.tempRoot.path}/missing.png').absolute.path
          : '/failure-$name.jpg';
      var resolved = 0;
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Center(
            child: SizedBox(
              width: 260,
              height: 160,
              child: DetailArtworkCandidateImage(
                previewPath: path,
                loader: loader,
                owner: 'failure-$name',
                artwork: ManagedArtwork.backdrop,
                decodeWidth: 480,
                fit: BoxFit.cover,
                compact: true,
                keyPrefix: 'failure',
                onImageResolved: (_, _) => resolved++,
              ),
            ),
          ),
        ),
      );
      final failure = find.text(message);
      for (var i = 0; i < 60 && failure.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(failure, findsOneWidget);
      expect(
        tester.renderObject<RenderParagraph>(failure).didExceedMaxLines,
        isFalse,
      );
      expect(failure.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      final priorRequests = requests;
      final priorCacheReads = cache?.reads;
      if (cache != null) expect(priorCacheReads, greaterThan(0));
      online = true;
      if (name == '本地不存在') {
        expect(requests, 0);
        await tester.runAsync(
          () => File(path).writeAsBytes(kMinimalValidPngBytes),
        );
      }
      await tester.tap(failure);
      await tester.pump();
      for (var i = 0; i < 60 && resolved == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(resolved, 1);
      expect(failure, findsNothing);
      expect(requests, name == '本地不存在' ? 0 : greaterThan(priorRequests));
      if (cache != null) expect(cache.reads, priorCacheReads);
      expect(tester.takeException(), isNull);
    });
  }
}
