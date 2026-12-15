import 'dart:async';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/src/ui/supplementary_asset_cards.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  testWidgets('同条目跨专辑目录与作品重映射，旧封面请求不得覆盖新结果', (tester) async {
    const original = MediaVariant(
      id: 'cd-mapping-fixture',
      workId: 'work-before',
      sourceId: 'src-fixture',
      relativePath: 'CD/old/track.flac',
      fileName: 'track.flac',
      fileSize: 100,
      assetKind: AssetKind.cdAlbum,
    );
    const source = MediaSource(
      id: 'src-fixture',
      kind: MediaSourceKind.local,
      label: '测试',
      location: 'D:/Fixture',
    );
    final requests = <MediaVariant>[];
    final pending = <Completer<Uint8List?>>[];
    Future<Uint8List?> load(MediaVariant variant, MediaSource source) {
      requests.add(variant);
      final result = Completer<Uint8List?>();
      pending.add(result);
      return result.future;
    }

    Widget card(MediaVariant variant, MediaSource currentSource) => MaterialApp(
      theme: KonataTheme.darkTheme(),
      home: Scaffold(
        body: Center(
          child: CdDrawerCard(
            variant: variant,
            source: currentSource,
            coverLoader: load,
            showSeriesSharedBadge: false,
            onTap: () {},
          ),
        ),
      ),
    );
    await tester.pumpWidget(card(original, source));
    expect(requests, hasLength(1));
    final moved = original.copyWith(relativePath: 'CD/new/track.flac');
    await tester.pumpWidget(card(moved, source));
    expect(requests.map((item) => item.relativePath), [
      'CD/old/track.flac',
      'CD/new/track.flac',
    ]);
    pending[0].complete(kMinimalValidPngBytes);
    await tester.pumpAndSettle();
    expect(find.byType(KonataCdDiscPlaceholder), findsOneWidget);
    pending[1].complete(kMinimalValidPngBytes);
    await tester.pumpAndSettle();
    expect(find.byType(KonataCdDiscPlaceholder), findsNothing);
    final reassigned = moved.copyWith(workId: 'work-after');
    await tester.pumpWidget(card(reassigned, source));
    expect(requests, hasLength(3));
    expect(requests.last.workId, 'work-after');
    expect(find.byType(KonataCdDiscPlaceholder), findsOneWidget);
    // 仅更改媒体源显示名不应触发无关的重新加载。
    await tester.pumpWidget(card(reassigned, source.copyWith(label: '重命名')));
    expect(requests, hasLength(3));

    pending[2].complete(null);
    await tester.pumpAndSettle();
    expect(find.byType(KonataCdDiscPlaceholder), findsOneWidget);
    await tester.pumpWidget(
      card(
        reassigned,
        const MediaSource(
          id: 'src-fixture',
          kind: MediaSourceKind.local,
          label: '测试',
          location: 'D:/Fixture',
          updatedAtMs: 2,
        ),
      ),
    );
    expect(requests, hasLength(4));
    pending[3].complete(kMinimalValidPngBytes);
    await tester.pumpAndSettle();
    expect(find.byType(KonataCdDiscPlaceholder), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('来源与曲目不符或加载器同步报错时安全回退', (tester) async {
    const source = MediaSource(
      id: 'valid',
      kind: MediaSourceKind.local,
      label: '测试',
      location: 'D:/Fixture',
    );
    var calls = 0;
    Widget card(String sourceId) => MaterialApp(
      theme: KonataTheme.darkTheme(),
      home: Scaffold(
        body: CdDrawerCard(
          variant: MediaVariant(
            id: 'fixture',
            workId: 'work',
            sourceId: sourceId,
            relativePath: 'track.flac',
            fileName: 'track.flac',
            fileSize: 4096,
            assetKind: AssetKind.cdAlbum,
          ),
          source: source,
          coverLoader: (_, _) {
            calls++;
            throw StateError('模拟失效加载器');
          },
          showSeriesSharedBadge: false,
          onTap: () {},
        ),
      ),
    );
    await tester.pumpWidget(card('stale'));
    expect(calls, 0);
    await tester.pumpWidget(card('valid'));
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.byType(KonataCdDiscPlaceholder), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('无专辑独立封面时显示智能裁切作品海报而非唱片占位', (tester) async {
    const variant = MediaVariant(
      id: 'cd-test',
      workId: 'work-test',
      sourceId: 'src-test',
      relativePath: 'CD/Track.flac',
      fileName: 'Track.flac',
      fileSize: 100,
      assetKind: AssetKind.cdAlbum,
    );
    const source = MediaSource(
      id: 'src-test',
      kind: MediaSourceKind.local,
      label: '测试',
      location: 'D:/Test',
    );
    Widget card({required bool hasPoster, required bool hasAlbum}) =>
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: Center(
              child: CdDrawerCard(
                variant: variant,
                source: source,
                workId: 'work-test',
                workPosterPath: hasPoster ? '/poster-test.png' : null,
                imageLoader: createStubImageLoader(),
                coverLoader: (_, _) async => hasAlbum
                    ? await createStubImageLoader()('/album-test.png')
                    : null,
                showSeriesSharedBadge: false,
                onTap: () {},
              ),
            ),
          ),
        );
    await tester.pumpWidget(card(hasPoster: true, hasAlbum: false));
    await tester.pumpAndSettle();
    expect(find.byType(KonataCoverAlignmentBuilder), findsOneWidget);
    expect(find.byType(KonataCdDiscPlaceholder), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(card(hasPoster: false, hasAlbum: false));
    await tester.pumpAndSettle();
    expect(find.byType(KonataCdDiscPlaceholder), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(card(hasPoster: true, hasAlbum: true));
    await tester.pumpAndSettle();
    expect(find.byType(KonataCoverAlignmentBuilder), findsNothing);
    expect(find.byType(KonataCdDiscPlaceholder), findsNothing);
    expect(find.byType(Image), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  for (final width in [96.0, 132.0, 148.0]) {
    testWidgets('共享专辑格式与归属徽标不相交：$width', (tester) async {
      const variant = MediaVariant(
        id: 'shared-cd',
        workId: 'work-test',
        sourceId: 'src-test',
        relativePath: 'CD/Track.flac',
        fileName: 'Track.flac',
        fileSize: 100,
        assetKind: AssetKind.cdAlbum,
        assetScope: SupplementaryAssetScope.seriesShared,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: Center(
              child: CdDrawerCard(
                variant: variant,
                cardWidth: width,
                showSeriesSharedBadge: true,
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Rect badge(String label) => tester.getRect(
        find
            .ancestor(of: find.text(label), matching: find.byType(Container))
            .first,
      );
      final format = badge('FLAC');
      final scope = badge('系列共用');
      final card = tester.getRect(find.byType(CdDrawerCard));
      expect(format.overlaps(scope), isFalse);
      expect(card.contains(format.topLeft), isTrue);
      expect(card.contains(scope.topLeft), isTrue);
      expect(tester.takeException(), isNull);
    });
  }
}
