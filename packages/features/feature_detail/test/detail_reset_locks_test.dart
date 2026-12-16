import 'dart:async';
import 'dart:convert';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

Future<WorkDetailController> _seed(
  DetailTestHarness h, {
  bool bound = true,
  bool onlyPortrait = false,
  bool bangumi = false,
}) async {
  final repo = h.repository;
  await repo.upsertMediaSource(
    const MediaSource(id: 'source', kind: MediaSourceKind.local, label: '测试', location: 'D:/Tests'),
  );
  await repo.upsertWork(
    Work(
      id: 'item',
      title: '自定名称',
      tmdbId: bound ? 77 : null,
      tmdbMediaType: bound ? TmdbMediaType.movie : null,
      bangumiId: bangumi ? 26 : null,
      year: 2019,
      metadataLocked: !onlyPortrait,
      posterLocked: !onlyPortrait,
      backdropLocked: !onlyPortrait,
      portraitBackdropLocked: true,
      logoLocked: !onlyPortrait,
      isManualLocked: true,
      scrapeStatus: ScrapeStatus.matched,
      posterPath: 'https://art.invalid/old-poster.jpg',
      backdropPath: 'https://art.invalid/old-bg.jpg',
      portraitBackdropPath: 'https://art.invalid/old-tall.jpg',
      logoPath: 'https://art.invalid/old-logo.png',
      seriesLocked: true,
    ),
  );
  for (final i in [1, 2]) {
    await repo.upsertEpisode(
      Episode(
        id: 'e$i',
        workId: 'item',
        seasonNumber: 1,
        episodeNumber: i,
        category: EpisodeCategory.main,
        title: '自定义第$i话',
      ),
    );
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'v$i',
        workId: 'item',
        episodeId: 'e$i',
        sourceId: 'source',
        relativePath: '影片/01-$i.mkv',
        fileName: '01-$i.mkv',
        fileSize: 100,
        mappingLocked: true,
        scopeLocked: i == 2,
        workLocked: i == 1,
      ),
    );
  }
  return h.createController(const WorkId.trusted('item'));
}

Future<Work?> _reset(WorkDetailController ctrl, String kind) => switch (kind) {
  '元数据' => ctrl.resetMetadataLockToAuto(),
  '映射' => ctrl.resetFileMappingsToAuto(),
  _ => ctrl.resetArtworkLockToAuto(
    resetPoster: kind == '封面',
    resetBackdrop: kind == '背景',
    resetPortraitBackdrop: kind == '竖图',
    resetLogo: kind == '徽标',
  ),
};

KonataHttpResponse _missing() => KonataHttpResponse.text('{}', statusCode: 404);
KonataHttpResponse _movie() => KonataHttpResponse.text(
  jsonEncode({
    'id': 77,
    'title': '自动标题',
    'original_title': 'Film',
    'release_date': '2023-06-01',
    'overview': '新简介',
    'vote_average': 8,
    'vote_count': 100,
    'poster_path': '/poster.jpg',
    'backdrop_path': '/backdrop.jpg',
    'images': {
      'posters': [
        {
          'file_path': '/poster.jpg',
          'iso_639_1': 'zh',
          'width': 1400,
          'height': 2100,
          'vote_average': 8,
          'vote_count': 10,
        },
        {
          'file_path': '/portrait.jpg',
          'iso_639_1': 'xx',
          'width': 1100,
          'height': 1650,
          'vote_average': 8,
          'vote_count': 10,
        },
      ],
      'logos': [
        {'file_path': '/logo.png', 'iso_639_1': 'zh', 'width': 700, 'height': 200, 'vote_average': 8, 'vote_count': 10},
      ],
    },
  }),
  statusCode: 200,
);

void main() {
  group('重新自动选图', () {
    late DetailTestHarness h;
    late WorkDetailController ctrl;
    late Work current;

    setUp(() async {
      h = await DetailTestHarness.create(
        httpHandler: (_, uri) async => uri.path.endsWith('/movie/77') ? _movie() : _missing(),
      );
      ctrl = await _seed(h);
      current = (await h.repository.findWorkById('item'))!.copyWith(
        posterLocked: false,
        backdropLocked: false,
        posterPath: '/old-poster.jpg',
        backdropPath: 'https://assets.fanart.tv/fanart/movies/77/moviebackground/old.jpg',
      );
      await h.repository.upsertWork(current);
      await ctrl.load();
    });

    Future<void> open(WidgetTester tester, Work work, WorkArtworkKind kind) async {
      const home = SizedBox(key: ValueKey('home'));
      await tester.pumpWidget(wrapDetailTestApp(child: home));
      unawaited(
        showKonataGlassDialog<bool>(
          context: tester.element(find.byWidget(home)),
          builder: (_) =>
              WorkArtworkPickerDialog(controller: ctrl, work: work, kind: kind, imageLoader: createStubImageLoader()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('应用选中图片'), findsOneWidget);
    }

    for (final kind in [WorkArtworkKind.poster, WorkArtworkKind.backdrop]) {
      testWidgets('重选 ${kind.name} 只更新所选远程图，保留绑定和其他锁', (tester) async {
        await open(tester, current, kind);
        expect(find.text('恢复自动抓取默认'), findsNothing);
        await tester.tap(find.text('重新自动选图'));
        await tester.pumpAndSettle();
        expect(find.byType(WorkArtworkPickerDialog), findsNothing);
        final next = (await h.repository.findWorkById('item'))!;
        expect(next.posterPath, kind == WorkArtworkKind.poster ? '/portrait.jpg' : current.posterPath);
        expect(next.backdropPath, kind == WorkArtworkKind.backdrop ? '/backdrop.jpg' : current.backdropPath);
        expect(next.posterLocked || next.backdropLocked, isFalse);
        expect(next.tmdbId, current.tmdbId);
        expect(next.title, current.title);
        expect(next.metadataLocked && next.logoLocked && next.portraitBackdropLocked, isTrue);
      });
    }

    testWidgets('跳过本地、未知、未绑定和其他槽位，手动锁定保留原恢复入口', (tester) async {
      for (final (work, kind) in [
        (current.copyWith(posterPath: 'cover://local.jpg'), WorkArtworkKind.poster),
        (current.copyWith(backdropPath: '/storage/emulated/0/bg.jpg'), WorkArtworkKind.backdrop),
        (current.copyWith(posterPath: 'https://cdn.example.org/poster.jpg'), WorkArtworkKind.poster),
        (const Work(id: 'item', title: '未绑定', posterPath: '/old.jpg'), WorkArtworkKind.poster),
        (
          current.copyWith(portraitBackdropLocked: false, portraitBackdropPath: '/old.jpg'),
          WorkArtworkKind.portraitBackdrop,
        ),
        (current.copyWith(logoLocked: false, logoPath: '/old.png'), WorkArtworkKind.logo),
        (current.copyWith(backdropLocked: true), WorkArtworkKind.backdrop),
      ]) {
        await open(tester, work, kind);
        expect(find.text('重新自动选图'), findsNothing);
        expect(find.text('恢复自动抓取默认'), work.backdropLocked ? findsOneWidget : findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      }
    });
  });

  for (final kind in ['元数据', '封面', '背景', '竖图', '徽标', '映射']) {
    test('成功恢复$kind只修改所选内容，不改系列、文件归属、作品绑定', () async {
      final requests = <String>[];
      final h = await DetailTestHarness.create(
        httpHandler: (_, uri) async {
          requests.add(uri.path);
          return uri.path.endsWith('/movie/77') ? _movie() : _missing();
        },
      );
      final ctrl = await _seed(h);
      final repo = h.repository;
      final old = (await repo.findWorkById('item'))!;
      final original = await repo.getVariantsByWork('item');
      await _reset(ctrl, kind);
      final next = (await repo.findWorkById('item'))!;
      expect(next.tmdbId, 77);
      expect(next.isManualLocked, isTrue);
      expect(next.seriesLocked, isTrue);
      expect(next.metadataLocked, kind != '元数据');
      expect(next.title, kind == '元数据' ? '自动标题' : old.title);
      expect(next.year, kind == '元数据' ? 2023 : old.year);
      expect(next.posterLocked, kind != '封面');
      expect(next.backdropLocked, kind != '背景');
      expect(next.portraitBackdropLocked, kind != '竖图');
      expect(next.logoLocked, kind != '徽标');
      expect(next.posterPath, kind == '封面' ? '/portrait.jpg' : old.posterPath);
      expect(next.backdropPath, kind == '背景' ? '/backdrop.jpg' : old.backdropPath);
      expect(next.portraitBackdropPath, kind == '竖图' ? '/portrait.jpg' : old.portraitBackdropPath);
      expect(next.logoPath, kind == '徽标' ? '/logo.png' : old.logoPath);
      final files = await repo.getVariantsByWork('item');
      expect(files, hasLength(2));
      for (final file in files) {
        final prior = original.singleWhere((v) => v.id == file.id);
        expect(file.mappingLocked, kind != '映射');
        expect(file.workLocked, prior.workLocked);
        expect(file.scopeLocked, prior.scopeLocked);
        if (kind != '映射') expect(prior.hasSameScanIdentity(file), isTrue);
      }
      expect(requests, hasLength(1));
    });
  }
  test('仅有番组编号时从准确条目恢复海报且不改名', () async {
    final h = await DetailTestHarness.create(
      httpHandler: (_, uri) async => uri.path.endsWith('/subjects/26')
          ? KonataHttpResponse.text(
              jsonEncode({
                'id': 26,
                'type': 2,
                'name': '原名',
                'images': {'large': 'https://art.invalid/bgm.jpg'},
              }),
              statusCode: 200,
            )
          : _missing(),
    );
    final ctrl = await _seed(h, bound: false, bangumi: true);
    final work = (await _reset(ctrl, '封面'))!;
    expect(work.posterLocked, isFalse);
    expect(work.posterPath, 'https://art.invalid/bgm.jpg');
    expect(work.title, '自定名称');
    expect(work.bangumiId, 26);
    expect(work.tmdbId, isNull);
  });
  test('同时恢复两张图时其中一张没有可用候选，全部保留', () async {
    final h = await DetailTestHarness.create(
      httpHandler: (_, uri) async => uri.path.endsWith('/movie/77')
          ? KonataHttpResponse.text(jsonEncode({'id': 77, 'title': '新标题', 'poster_path': '/new.jpg'}), statusCode: 200)
          : _missing(),
    );
    final ctrl = await _seed(h);
    final old = (await h.repository.findWorkById('item'))!;
    await expectLater(ctrl.resetArtworkLockToAuto(resetPoster: true, resetBackdrop: true), throwsStateError);
    expect(old.hasSameScrapeState((await h.repository.findWorkById('item'))!), isTrue);
  });
  test('恢复自动映射后写分集失败，作品和文件同时回滚', () async {
    final h = await DetailTestHarness.create(
      httpHandler: (_, uri) async => uri.path.endsWith('/movie/77') ? _movie() : _missing(),
    );
    final ctrl = await _seed(h);
    final repo = h.repository;
    final old = (await repo.findWorkById('item'))!;
    h.databases.library.engine.execute(
      "CREATE TEMP TRIGGER abort_reset BEFORE INSERT ON episodes BEGIN SELECT RAISE(ABORT,'reset failed'); END",
    );
    await expectLater(ctrl.resetFileMappingsToAuto(), throwsA(anything));
    expect(old.hasSameScrapeState((await repo.findWorkById('item'))!), isTrue);
    expect((await repo.getVariantsByWork('item')).where((v) => v.mappingLocked), hasLength(2));
  });
  for (final kind in ['元数据', '封面', '背景', '竖图', '徽标', '映射']) {
    test('恢复自动$kind时详情不可用，保留人工设置且不发布变更', () async {
      final h = await DetailTestHarness.create(httpHandler: (_, _) async => _missing());
      final ctrl = await _seed(h);
      final repo = h.repository;
      final work = (await repo.findWorkById('item'))!;
      final variants = await repo.getVariantsByWork('item');
      final events = <LibraryWorkChangedEvent>[];
      final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(events.add);
      addTearDown(sub.cancel);
      await expectLater(_reset(ctrl, kind), throwsA(anything));
      final fileMap = {for (final v in await repo.getVariantsByWork('item')) v.id: v};
      expect(variants.every((v) => v.hasSameScanIdentity(fileMap[v.id])), isTrue);
      expect(work.hasSameScrapeState((await repo.findWorkById('item'))!), isTrue);
      expect(events, isEmpty);
    });
  }
  test('本地恢复文件映射时第二个文件写入失败，所有映射仍锁定', () async {
    final h = await DetailTestHarness.create();
    final ctrl = await _seed(h, bound: false);
    final repo = h.repository;
    final variants = await repo.getVariantsByWork('item');
    h.databases.library.engine.execute(
      "CREATE TEMP TRIGGER abort_reset BEFORE UPDATE ON media_variants WHEN OLD.id='${variants.last.id}' BEGIN SELECT RAISE(ABORT,'reset failed'); END",
    );
    await expectLater(ctrl.resetFileMappingsToAuto(), throwsA(anything));
    expect((await repo.getVariantsByWork('item')).where((v) => v.mappingLocked), hasLength(2));
  });
  test('仅剩竖版原画锁时解除分集映射不会丢失作品保护', () async {
    final h = await DetailTestHarness.create();
    final ctrl = await _seed(h, bound: false, onlyPortrait: true);
    final work = (await ctrl.resetFileMappingsToAuto())!;
    expect(work.portraitBackdropLocked, isTrue);
    expect(work.isManualLocked, isTrue);
    final variants = await h.repository.getVariantsByWork('item');
    expect(variants.any((v) => v.mappingLocked), isFalse);
    expect(variants.singleWhere((v) => v.id == 'v2').scopeLocked, isTrue);
    expect(variants.singleWhere((v) => v.id == 'v1').workLocked, isTrue);
  });
  for (final kind in ['元数据', '封面', '映射']) {
    test('请求自动$kind时保留原值，拒绝覆盖后来编辑的标题', () async {
      final h = await DetailTestHarness.create();
      final ctrl = await _seed(h);
      final repo = h.repository;
      final original = (await repo.findWorkById('item'))!;
      Work? during;
      var allLocked = false;
      h.httpClient.setHandler((_, uri) async {
        if (!uri.path.endsWith('/movie/77')) return _missing();
        if (during == null) {
          during = await repo.findWorkById('item');
          allLocked = (await repo.getVariantsByWork('item')).every((v) => v.mappingLocked);
          await repo.upsertWork(during!.copyWith(title: '用户新输入'));
        }
        return _movie();
      });
      await expectLater(_reset(ctrl, kind), throwsA(isA<ScrapeWorkConflict>()));
      expect(original.hasSameScrapeState((during)!), isTrue);
      expect(allLocked, isTrue);
      expect(original.copyWith(title: '用户新输入').hasSameScrapeState((await repo.findWorkById('item'))!), isTrue);
    });
  }
  test('只绑定番组且获取失败时保留自定海报', () async {
    final h = await DetailTestHarness.create(httpHandler: (_, _) async => _missing());
    final ctrl = await _seed(h, bound: false, bangumi: true);
    final original = (await h.repository.findWorkById('item'))!;
    await expectLater(_reset(ctrl, '封面'), throwsA(anything));
    expect(original.hasSameScrapeState((await h.repository.findWorkById('item'))!), isTrue);
  });
}
