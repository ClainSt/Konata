import 'dart:async';
import 'dart:convert';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

const _timeout = Duration(seconds: 3);

/// 模拟两个展示季共用第一季的分集编号，另一部作品已手动选用候选中的高分图。
Future<DetailTestHarness> _series(HttpTestHandler handler) async {
  final h = await DetailTestHarness.create(httpHandler: handler);
  final date = DateTime.utc(2023);
  await h.repository.upsertSeriesGroup(SeriesGroup(id: 'series', title: '葬送的芙莉莲', createdAt: date, updatedAt: date));
  for (final (season, suffix, ep) in [(2, ' 第二季', 29), (1, '', 1), (3, ' 第三季', 39)]) {
    final id = 's$season';
    await h.repository.upsertWork(
      Work(
        id: id,
        title: '葬送的芙莉莲$suffix',
        seriesId: 'series',
        seriesLabel: '第 1 季',
        tmdbId: 91,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        bangumiId: 100 + season,
        bangumiScore: 8,
        scrapeStatus: ScrapeStatus.matched,
        backdropLocked: season == 3,
        backdropPath: season == 3 ? '/busy.jpg' : '/show.jpg',
      ),
    );
    await h.repository.upsertEpisode(
      Episode(id: 'ep$ep', workId: id, seasonNumber: 1, episodeNumber: ep, stillPath: '/ep$ep.jpg'),
    );
  }
  return h;
}

KonataHttpResponse _images({bool usable = true}) {
  Map<String, Object?> image(String path, int votes, {String? lang, int width = 3840}) => {
    'file_path': '/$path.jpg',
    'iso_639_1': lang,
    'width': width,
    'height': width * 9 ~/ 16,
    'vote_count': votes,
    'vote_average': 9,
  };
  return KonataHttpResponse.text(
    jsonEncode({
      'id': 91,
      'name': '葬送的芙莉莲',
      'backdrop_path': '/show.jpg',
      'images': {
        'backdrops': [
          image('busy', 80),
          image('show', 95),
          image('text', 100, lang: 'ja'),
          image('tiny', 98, width: 640),
          if (usable) ...[image('less-popular', 4), image('second', 38)],
        ],
      },
    }),
    statusCode: 200,
  );
}

WorkDetailController _controller(DetailTestHarness h, [String id = 's2']) =>
    h.createController(WorkId.trusted(id), autoStartWarmupAndBackfill: true);

Future<void> _expectImage(WorkDetailController controller, String path) async {
  final done = Completer<void>();
  void check() {
    if (!done.isCompleted && controller.bundle?.effectiveHeroBackdropPath == path) done.complete();
  }

  controller.addListener(check);
  try {
    check();
    await done.future.timeout(
      _timeout,
      onTimeout: () {
        fail('等待 ${controller.workId.value} 显示 $path 超时，当前为 ${controller.bundle?.effectiveHeroBackdropPath}');
      },
    );
  } finally {
    controller.removeListener(check);
  }
}

void main() {
  test('同一母剧分季展示时首季保留原图，次季先显示本作剧照再复用未占用的高清无字横图', () async {
    final entered = Completer<void>();
    final response = Completer<KonataHttpResponse>();
    final calls = <String>[];
    final h = await _series((_, uri) {
      if (!entered.isCompleted) entered.complete();
      calls.add(uri.path);
      return response.future;
    });
    final second = _controller(h);
    await second.load().timeout(_timeout);
    expect(second.bundle!.effectiveHeroBackdropPath, '/ep29.jpg');
    await entered.future.timeout(_timeout);
    await second.load().timeout(_timeout);
    response.complete(_images());
    await _expectImage(second, '/second.jpg');
    await second.load();
    await _expectImage(second, '/second.jpg');
    expect(calls.single, endsWith('/tv/91'));
    final data = second.bundle!;
    expect(data.effectiveHeroBackdropOwnerId, 's2');
    expect(data.effectiveHeroBackdrop?.isShared, isFalse);
    expect(data.work.matchedSeason, 1);
    expect(data.mainEpisodes.single.episodeNumber, 29);
    expect((await h.repository.findWorkById('s2'))!.backdropPath, '/show.jpg');
    final first = _controller(h, 's1');
    await first.load();
    await _expectImage(first, '/show.jpg');
  });

  test('三季重图时逆序打开仍按季号分图，变更手选图后复用候选并重新分配', () async {
    final calls = <String>[];
    final h = await _series((_, uri) {
      calls.add(uri.path);
      return _images();
    });
    final last = (await h.repository.findWorkById('s3'))!;
    await h.repository.upsertWork(last.copyWith(backdropLocked: false, backdropPath: '/show.jpg'));
    final third = _controller(h, 's3');
    await third.load();
    await _expectImage(third, '/second.jpg');
    final second = _controller(h);
    await second.load();
    await _expectImage(second, '/busy.jpg');
    final before = calls.length;
    await third.updateWorkArtwork(backdropPath: '/busy.jpg');
    await second.load();
    await _expectImage(second, '/second.jpg');
    expect(third.bundle!.effectiveHeroBackdropPath, '/busy.jpg');
    expect(calls, hasLength(before));
  });

  test('TMDB 同图不同尺寸视作已占用，手选的第二季优先保留，第一季避开两张锁图', () async {
    final calls = <String>[];
    final h = await _series((_, uri) {
      calls.add(uri.path);
      return _images();
    });
    const prefix = 'https://image.tmdb.org/t/p';
    for (final (id, path) in [('s1', 'original/show.jpg'), ('s2', 'w780/show.jpg'), ('s3', 'w1280/busy.jpg')]) {
      final work = (await h.repository.findWorkById(id))!;
      await h.repository.upsertWork(work.copyWith(backdropPath: '$prefix/$path', backdropLocked: id != 's1'));
    }
    final second = _controller(h);
    await second.load();
    await Future<void>.delayed(Duration.zero);
    expect(second.bundle!.effectiveHeroBackdropPath, '$prefix/w780/show.jpg');
    expect(calls, isEmpty);
    final first = _controller(h, 's1');
    await first.load();
    await _expectImage(first, '/second.jpg');
    expect(first.bundle!.effectiveHeroBackdropOwnerId, 's1');
    expect(calls.single, endsWith('/tv/91'));
    expect((await h.repository.findWorkById('s2'))!.backdropPath, '$prefix/w780/show.jpg');
  });

  test('第零季特别篇与正季共用整剧横图，正季仍按季号分配，特别篇保留本作剧照', () async {
    final calls = <String>[];
    final h = await _series((_, uri) {
      calls.add(uri.path);
      return _images();
    });
    await h.repository.upsertWork(
      const Work(
        id: 'extra',
        title: '特别篇 Extra Edition',
        seriesId: 'series',
        tmdbId: 91,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 0,
        bangumiId: 110,
        bangumiScore: 8,
        scrapeStatus: ScrapeStatus.matched,
        backdropPath: '/show.jpg',
      ),
    );
    await h.repository.upsertEpisode(
      const Episode(id: 's00e10', workId: 'extra', seasonNumber: 0, episodeNumber: 10, stillPath: '/special.jpg'),
    );
    final extra = _controller(h, 'extra');
    await extra.load();
    expect(extra.bundle!.effectiveHeroBackdropPath, '/special.jpg');
    expect(calls, isEmpty);
    final second = _controller(h);
    await second.load();
    await _expectImage(second, '/second.jpg');
    expect(calls.single, endsWith('/tv/91'));
    expect((await h.repository.findWorkById('extra'))!.backdropPath, '/show.jpg');
  });

  test('FLCL 与异名续作共享母剧，双方只用自己的正片剧照，不查询整剧横图', () async {
    final calls = <String>[];
    final h = await DetailTestHarness.create(
      httpHandler: (_, uri) {
        calls.add(uri.path);
        return _images();
      },
    );
    final date = DateTime.utc(2000);
    await h.repository.upsertSeriesGroup(SeriesGroup(id: 'flcl', title: '特别的她', createdAt: date, updatedAt: date));
    for (final (season, title) in [(1, '特别的她'), (4, 'FLCL: Grunge')]) {
      final id = 's$season';
      await h.repository.upsertWork(
        Work(
          id: id,
          title: title,
          seriesId: 'flcl',
          tmdbId: 5895,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: season,
          bangumiId: 100 + season,
          bangumiScore: 8,
          scrapeStatus: ScrapeStatus.matched,
          backdropPath: '/show.jpg',
        ),
      );
      await h.repository.upsertEpisode(
        Episode(id: 'ep$season', workId: id, seasonNumber: season, episodeNumber: 1, stillPath: '/$id.jpg'),
      );
    }
    for (final id in ['s1', 's4']) {
      final controller = _controller(h, id);
      await controller.load();
      await Future<void>.delayed(Duration.zero);
      expect(controller.bundle!.effectiveHeroBackdropPath, '/$id.jpg');
      expect(controller.bundle!.effectiveHeroBackdropOwnerId, id);
    }
    expect(calls, isEmpty);
  });

  for (final action in ['手选并锁定', '销毁详情页', '无可用候选', '网络异常']) {
    test('横图请求期间$action，延迟响应不会覆盖当前画面', () async {
      final entered = Completer<void>();
      final response = Completer<KonataHttpResponse>();
      final h = await _series((_, uri) async {
        if (!entered.isCompleted) entered.complete();
        return response.future;
      });
      final controller = _controller(h);
      await controller.load().timeout(_timeout);
      await entered.future.timeout(_timeout);
      expect(controller.bundle!.effectiveHeroBackdropPath, '/ep29.jpg');
      final manual = action == '手选并锁定';
      if (manual) await controller.updateWorkArtwork(backdropPath: '/manual.jpg');
      if (action == '销毁详情页') controller.dispose();
      if (action == '网络异常') {
        response.completeError(TimeoutException('模拟横图请求超时'));
      } else {
        response.complete(_images(usable: action != '无可用候选'));
      }
      await Future<void>.delayed(Duration.zero);
      expect(controller.bundle!.effectiveHeroBackdropPath, manual ? '/manual.jpg' : '/ep29.jpg');
      final saved = (await h.repository.findWorkById('s2'))!;
      expect(saved.backdropPath, manual ? '/manual.jpg' : '/show.jpg');
      expect(saved.backdropLocked, manual);
      expect(controller.loadError, isNull);
    });
  }
}
