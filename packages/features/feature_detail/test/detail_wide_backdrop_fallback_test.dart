import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/detail_test_fixtures.dart';

const _still = '/oad01.jpg';
const _saved = '/show.jpg';
const _poster = '/poster.jpg';
const _special = Work(
  id: 'special',
  title: '特别篇',
  seriesId: 'series',
  tmdbId: 1429,
  tmdbMediaType: TmdbMediaType.tv,
  matchedSeason: 0,
  backdropPath: _saved,
  posterPath: _poster,
);
const _parent = Work(
  id: 'parent',
  title: '第一季',
  seriesId: 'series',
  tmdbId: 1429,
  tmdbMediaType: TmdbMediaType.tv,
  matchedSeason: 1,
  backdropPath: _saved,
);
final _bundle = WorkDetailBundle(
  work: _special,
  seriesMembers: const [_special, _parent],
  episodes: const [Episode(id: 'oad01', workId: 'special', seasonNumber: 0, episodeNumber: 1, stillPath: _still)],
  variants: const [],
  sourcesById: const {},
  latestPlayback: null,
);

typedef _Request = (String, String?, ManagedArtwork?, TmdbImageSize?);
const _first = (_still, 'special', ManagedArtwork.backdrop, TmdbImageSize.original);
const _second = (_saved, 'special', ManagedArtwork.backdrop, TmdbImageSize.original);
const _last = (_poster, 'special', ManagedArtwork.poster, null);

Future<List<_Request>> _showStage(
  WidgetTester tester, {
  required String? available,
  String? saved,
  String? poster,
  String? owner,
  bool corruptStill = false,
}) async {
  final calls = <_Request>[];
  final hero = _bundle.effectiveHeroBackdrop!;
  await tester.pumpWidget(
    wrapDetailTestApp(
      child: DetailWideBackdropStage(
        workId: _special.id,
        bgPath: hero.path,
        backdropOwnerWorkId: owner ?? hero.ownerWorkId,
        hasBackdrop: true,
        fallbackBackdropPath: saved ?? SeriesSeasonFormatter.savedSpecialBackdrop(_special)!,
        fallbackPosterPath: poster ?? _bundle.portraitArtwork.$2,
        imageLoader: bindManagedArtworkLoader((url, {targetWidth, imageSize, ownerWorkId, artwork}) async {
          calls.add((url, ownerWorkId, artwork, imageSize));
          if (url == available) return kMinimalValidPngBytes;
          if (corruptStill && url == _still) return Uint8List.fromList([1, 2, 3]);
          return Uint8List(0);
        }),
      ),
    ),
  );

  final frame = find.byWidgetPredicate((w) => w is RawImage && w.image != null);
  if (available == null) {
    await tester.pumpAndSettle();
    expect(frame, findsNothing);
  } else {
    // 等待真实解码首帧，并确认仅海报兜底时套用模糊滤镜。
    final clock = Stopwatch()..start();
    while (frame.evaluate().isEmpty && clock.elapsed < const Duration(seconds: 2)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump();
    }
    expect(frame, findsOneWidget);
    final blurred = find.ancestor(of: frame, matching: find.byType(ImageFiltered));
    expect(blurred, available == _poster ? findsOneWidget : findsNothing);
  }
  expect(tester.takeException(), isNull);
  return calls;
}

void main() {
  testWidgets('特别篇与母剧共用横图时优先加载本作剧照，成功不请求其他图', (tester) async {
    expect(await _showStage(tester, available: _still), [_first]);
  });

  testWidgets('首图损坏则按本作归属读取保存的横图，成功不加载模糊海报', (tester) async {
    final calls = await _showStage(tester, available: _saved, corruptStill: true, owner: _parent.id);
    expect(calls, [(_still, 'parent', ManagedArtwork.backdrop, TmdbImageSize.original), _second]);
  });

  testWidgets('剧照和已存横图依次失败后才显示模糊海报', (tester) async {
    expect(await _showStage(tester, available: _poster), [_first, _second, _last]);
  });

  testWidgets('备用横图与首图为同一图片的不同尺寸时只尝试一次', (tester) async {
    final calls = await _showStage(tester, available: _poster, saved: 'https://image.tmdb.org/t/p/w780$_still');
    expect(calls, [_first, _last]);
  });

  for (final path in [_still, _saved]) {
    testWidgets('模糊海报与已失败的 $path 同图时不再请求', (tester) async {
      final calls = await _showStage(tester, available: null, poster: 'https://image.tmdb.org/t/p/w500$path');
      expect(calls, [_first, _second]);
    });
  }
}
