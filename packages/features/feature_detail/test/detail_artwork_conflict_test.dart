import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:feature_detail/src/data/detail_artwork_edits.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/detail_test_fixtures.dart';

const _work = Work(id: 'movie', title: '画面', tmdbId: 34, tmdbMediaType: TmdbMediaType.movie);
const _episode = Episode(
  id: 'main-1',
  workId: 'movie',
  seasonNumber: 1,
  episodeNumber: 1,
  category: EpisodeCategory.main,
  title: '正片',
);
final _png = Uint8List.fromList([50, 45, 32, 19]);

MainEpisodeFrameBackfillService _backfill(
  DetailTestHarness h,
  PhotosStorage photos, {
  void Function(String)? updated,
}) => MainEpisodeFrameBackfillService(
  repository: h.repository,
  photosStorage: photos,
  extractor: MainEpisodeFrameExtractor(
    streamBridge: h.streamBridge,
    gatewayFactory: h.gatewayFactory,
    logStore: h.diagnosticLog,
  ),
  onWorkUpdated: updated,
);

DetailWorkActionsService _actions(DetailTestHarness h, PhotosStorage photos) {
  final tmdb = TmdbService(httpClient: h.httpClient);
  final bgm = BangumiService(httpClient: h.httpClient);
  return DetailWorkActionsService(
    repository: h.repository,
    photosStorage: photos,
    domainEventBus: h.domainEventBus,
    tmdbService: tmdb,
    bangumiService: bgm,
    scrapePipeline: ScrapePipeline(
      repository: h.repository,
      tmdbService: tmdb,
      bangumiService: bgm,
      gatewayBuilder: (_) async => throw StateError('此操作不应访问媒体源'),
    ),
  );
}

void main() {
  for (final slot in ['海报', '横图', '竖图', '徽标']) {
    for (final reset in [false, true]) {
      test('旧选图窗口不能${reset ? '重置' : '替换'}刚保存的$slot', () async {
        final h = await DetailTestHarness.create();
        final repo = h.repository;
        const original = Work(id: 'movie', title: '画面');
        await repo.upsertWork(original);
        final ctrl = h.createController(const WorkId.trusted('movie'));
        final seen = (await ctrl.load())!.work;
        final edited = switch (slot) {
          '海报' => seen.copyWith(posterPath: '/new.png', posterLocked: true),
          '横图' => seen.copyWith(backdropPath: '/new.png', backdropLocked: true),
          '竖图' => seen.copyWith(portraitBackdropPath: '/new.png', portraitBackdropLocked: true),
          _ => seen.copyWith(logoPath: '/new.png', logoLocked: true),
        };
        await repo.upsertWork(edited);
        await ctrl.load();
        final stored = (await repo.findWorkById('movie'))!;
        final attempt = reset
            ? ctrl.resetArtworkLockToAuto(
                expected: seen,
                resetPoster: slot == '海报',
                resetBackdrop: slot == '横图',
                resetPortraitBackdrop: slot == '竖图',
                resetLogo: slot == '徽标',
              )
            : ctrl.updateWorkArtwork(
                expected: seen,
                posterPath: slot == '海报' ? '/older.png' : null,
                backdropPath: slot == '横图' ? '/older.png' : null,
                portraitBackdropPath: slot == '竖图' ? '/older.png' : null,
                logoPath: slot == '徽标' ? '/older.png' : null,
              );
        await expectLater(attempt, throwsA(isA<ScrapeWorkConflict>()));
        final now = (await repo.findWorkById('movie'))!;
        expect(now.hasSameScrapeState(stored), isTrue);
      });
    }
  }
  test('本机自定义封面保留原在线主图，同时保留保存期间更新的其他字段', () async {
    final h = await DetailTestHarness.create();
    final repo = h.repository;
    const remote = 'https://lain.bgm.tv/pic/cover/l/aa/bb/123_cover.jpg';
    await repo.upsertWork(_work.copyWith(posterPath: remote, posterLocked: true));
    final before = (await repo.findWorkById(_work.id))!;
    final path = await DetailArtworkEdits.saveLocal(
      repository: repo,
      photos: h.photosStorage,
      expected: before,
      field: WorkResetField.poster,
      save: () async {
        await repo.upsertWork(before.copyWith(logoPath: '/new.png', logoLocked: true, bangumiScore: 7.8));
        return h.photosStorage.saveCustomArtwork(workId: before.id, subfolder: PhotoSubfolder.posters, bytes: _png);
      },
    );
    final now = (await repo.findWorkById(before.id))!;
    expect(now.posterPath, path);
    expect(now.posterRef, isA<LocalCustomArtworkRef>());
    expect(now.posterFallback, remote);
    expect(now.posterLocked && now.isManualLocked, isTrue);
    expect(now.logoPath, '/new.png');
    expect(now.logoLocked, isTrue);
    expect(now.bangumiScore, 7.8);
  });

  test('自定义封面只补空备用图，不能带入本机路径、凭据、参数或未知图源', () async {
    final h = await DetailTestHarness.create();
    final service = _actions(h, h.photosStorage);
    const local = '/storage/emulated/0/photos/custom.png';
    const tmdb = 'https://image.tmdb.org/t/p/original/poster.jpg';
    const fanart = 'https://assets.fanart.tv/fanart/movies/42/movieposter/cover.jpg';
    for (final (previous, fallback, expected) in [
      ('/poster.jpg', '   ', '/poster.jpg'),
      (tmdb, null, tmdb),
      (fanart, null, fanart),
      (tmdb, '/keep.jpg', '/keep.jpg'),
      (r'D:\photos\old.png', null, null),
      ('https://fixture.invalid/poster.jpg', null, null),
      ('https://image.tmdb.org/t/p/original/%FF.jpg', null, null),
      ('https://user:secret@image.tmdb.org/t/p/original/poster.jpg', null, null),
      ('$tmdb?token=temporary', null, null),
      ('$tmdb#private', null, null),
    ]) {
      await h.repository.upsertWork(_work.copyWith(posterPath: previous, posterFallback: fallback));
      await service.updateWorkArtwork(workId: _work.id, posterPath: local);
      final now = (await h.repository.findWorkById(_work.id))!;
      expect(now.posterFallback, expected, reason: previous);
      expect(now.posterPath, local);
      expect(now.posterLocked, isTrue);
    }
  });

  test('替换在线主图或本地其他槽位不填备用海报，过期编辑不能覆盖新增的备用', () async {
    final h = await DetailTestHarness.create();
    final service = _actions(h, h.photosStorage);
    const local = '/storage/emulated/0/photos/custom.png';
    await h.repository.upsertWork(_work.copyWith(posterPath: '/old.jpg'));
    await service.updateWorkArtwork(workId: _work.id, posterPath: '/new.jpg');
    await service.updateWorkArtwork(workId: _work.id, portraitBackdropPath: local);
    final before = (await h.repository.findWorkById(_work.id))!;
    expect(before.posterFallback, isNull);
    expect(before.portraitBackdropPath, local);
    await h.repository.upsertWork(before.copyWith(posterFallback: '/keep.jpg'));
    await expectLater(
      service.updateWorkArtwork(workId: _work.id, expected: before, posterPath: local),
      throwsA(isA<ScrapeWorkConflict>()),
    );
    final now = (await h.repository.findWorkById(_work.id))!;
    expect(now.posterPath, '/new.jpg');
    expect(now.posterFallback, '/keep.jpg');
  });

  test('选海报期间其他位置的锁和评分应保留', () async {
    final h = await DetailTestHarness.create();
    final repo = h.repository;
    await repo.upsertWork(_work);
    final seen = (await repo.findWorkById(_work.id))!;
    await repo.upsertWork(seen.copyWith(logoPath: '/my-logo.png', logoLocked: true, bangumiScore: 8.3));
    await _actions(h, h.photosStorage).updateWorkArtwork(workId: _work.id, expected: seen, posterPath: '/poster.jpg');
    final current = (await repo.findWorkById(_work.id))!;
    expect(current.posterLocked, isTrue);
    expect(current.posterPath, '/poster.jpg');
    expect(current.logoPath, '/my-logo.png');
    expect(current.logoLocked, isTrue);
    expect(current.bangumiScore, 8.3);
  });
  for (final action in ['已删除', '落盘时删除', '同槽位改图', '重绑条目', '评分变化', '其他槽位改图', '正常保存', '剧照写入异常']) {
    test('保存抽帧背景时$action', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      await repo.upsertWork(_work);
      await repo.upsertEpisode(_episode);
      final before = (await repo.findWorkById(_work.id))!;
      final events = <String>[];
      File? saved;
      final photos = PhotosStorage(
        storageRoot: h.storageRoot,
        onEvictImageFile: (file) async {
          if (saved != null) return;
          saved = file;
          switch (action) {
            case '落盘时删除':
              await repo.deleteWork(before.id);
            case '同槽位改图':
              await repo.upsertWork(
                before.copyWith(backdropPath: 'https://fixture.invalid/new.jpg', backdropLocked: true),
              );
            case '重绑条目':
              await repo.upsertWork(before.copyWith(tmdbId: 123));
            case '评分变化':
              await repo.upsertWork(before.copyWith(bangumiScore: 7.7));
            case '其他槽位改图':
              await repo.upsertWork(before.copyWith(logoPath: 'https://fixture.invalid/logo.png', logoLocked: true));
          }
        },
      );
      if (action == '已删除') await repo.deleteWork(before.id);
      if (action == '剧照写入异常') {
        h.databases.library.engine.execute(
          "CREATE TRIGGER fail_episode BEFORE UPDATE ON episodes BEGIN SELECT RAISE(ABORT,'test reject'); END;",
        );
      }
      Object? error;
      String? path;
      try {
        path = await _backfill(
          h,
          photos,
          updated: events.add,
        ).applyExtractedBackdropFrame(work: before, imageBytes: _png);
      } catch (e) {
        error = e;
      }
      final now = await repo.findWorkById(before.id);
      final episodes = await repo.getEpisodesByWork(before.id);
      if (action.endsWith('删除')) {
        expect(now, isNull);
        expect(episodes, isEmpty);
      } else if (action == '重绑条目') {
        expect(now!.tmdbId, 123);
        expect(now.backdropPath, isNull);
      } else if (action == '同槽位改图') {
        expect(now!.backdropPath, 'https://fixture.invalid/new.jpg');
      } else if (action == '剧照写入异常') {
        expect(now!.backdropPath, isNull);
        expect(episodes.single.stillPath, isNull);
      } else {
        expect(error, isNull);
        expect(saved!.readAsBytesSync(), _png);
        expect(path, saved!.path);
        expect(now!.backdropPath, path);
        expect(now.backdropLocked, isTrue);
        expect(episodes.single.stillPath, path);
        if (action == '评分变化') expect(now.bangumiScore, 7.7);
        if (action == '其他槽位改图') {
          expect(now.logoPath, 'https://fixture.invalid/logo.png');
        }
        expect(events, ['movie']);
        return;
      }
      expect(error, action == '剧照写入异常' ? isNotNull : isA<ScrapeWorkConflict>());
      expect(path, isNull);
      expect(events, isEmpty);
      expect(saved?.existsSync() ?? false, isFalse);
    });
  }
  test('删除作品后选择在线海报应提示冲突', () async {
    final h = await DetailTestHarness.create();
    final service = _actions(h, h.photosStorage);
    await h.repository.upsertWork(_work);
    await h.repository.deleteWork(_work.id);
    await expectLater(
      service.updateWorkArtwork(workId: _work.id, posterPath: 'https://fixture.invalid/poster.jpg'),
      throwsA(isA<ScrapeWorkConflict>()),
    );
    expect(await h.repository.findWorkById(_work.id), isNull);
  });
  test('空白路径不能给作品增加人工锁', () async {
    final h = await DetailTestHarness.create();
    final service = _actions(h, h.photosStorage);
    await h.repository.upsertWork(_work);
    await service.updateWorkArtwork(workId: _work.id, posterPath: '   ');
    final now = (await h.repository.findWorkById(_work.id))!;
    expect(now.isManualLocked, isFalse);
    expect(now.hasFieldLock, isFalse);
  });
}
