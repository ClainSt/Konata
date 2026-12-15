import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart' show PlaybackRecordEntity;

import 'support/detail_test_fixtures.dart';

void main() {
  for (final hybrid in [false, true]) {
    test('手动绑定${hybrid ? "混合" : "纯番组"}保留原分集断点、缺集与片头分类', () async {
      final h = await DetailTestHarness.create();
      final db = h.databases;
      final repo = h.repository;
      h.httpClient.handler = (method, uri) async =>
          KonataHttpResponse.text('{}', statusCode: 404);
      final ctrl = h.createController(const WorkId.trusted('old'));
      await repo.upsertMediaSource(
        const MediaSource(
          id: 'src',
          kind: MediaSourceKind.local,
          label: '测试库',
          location: 'D:/fixture',
        ),
      );
      await repo.upsertWork(const Work(id: 'old', title: '原剧集', bangumiId: 28));
      await repo.upsertEpisode(
        const Episode(
          id: 'imported',
          workId: 'old',
          seasonNumber: 1,
          episodeNumber: 3,
          title: '人工保留集名',
          stillPath: '/old-03.jpg',
        ),
      );
      for (final (id, name) in [
        ('one', '作品 - 01.mkv'),
        ('three', '作品 - 03.mkv'),
        ('opening', 'NCOP 01.mkv'),
      ]) {
        await repo.upsertMediaVariant(
          MediaVariant(
            id: id,
            workId: 'old',
            sourceId: 'src',
            episodeId: id == 'three' ? 'imported' : null,
            relativePath: id == 'opening' ? '作品/SP/$name' : '作品/$name',
            fileName: name,
            fileSize: 100,
          ),
        );
      }
      db.userState.playbackRecords.upsert(
        const PlaybackRecordEntity(
          id: 'old::imported',
          workId: WorkId.trusted('old'),
          episodeId: EpisodeId.trusted('imported'),
          variantId: VariantId.trusted('three'),
          playedAtMs: 1000,
          positionSeconds: 257,
          durationSeconds: 1500,
        ),
      );
      const subject = BangumiSubjectCandidate(
        id: 28,
        name: '作品',
        score: 8.0,
        summary: '简介',
        posterUrl: 'https://fixture.invalid/poster.jpg',
      );
      const request = HybridMatchRequest(
        bangumiSubject: subject,
        tmdbDetail: TmdbWorkDetail(
          tmdbId: 89,
          mediaType: TmdbMediaType.tv,
          title: '作品',
        ),
        tmdbSeasonNumber: 1,
        startEpisodeNumber: 1,
      );
      await (hybrid
          ? ctrl.bindWorkHybrid(request)
          : ctrl.bindWorkBangumiOnly(subject));
      final episodes = {
        for (final e in await repo.getEpisodesByWork('old')) e.id: e,
      };
      final byFile = {
        for (final v in await repo.getVariantsByWork('old'))
          v.id: episodes[v.episodeId],
      };
      expect(byFile['opening']?.category, EpisodeCategory.extra);
      expect(byFile['one']?.episodeNumber, 1);
      final three = byFile['three']!;
      expect(three.episodeNumber, 3);
      expect(
        db.userState.playbackRecords
            .findLatestByEpisode(EpisodeId(three.id))
            ?.positionSeconds,
        257,
      );
      expect(three.title, '人工保留集名');
      expect(three.stillPath, '/old-03.jpg');
    });
    for (final change in ['正常', '删作品', '改名称', '改文件归属锁', '写分集失败']) {
      test('手动绑定${hybrid ? "混合" : "纯番组"} · $change', () async {
        final h = await DetailTestHarness.create();
        final db = h.databases;
        final repo = h.repository;
        await repo.upsertMediaSource(
          const MediaSource(
            id: 'src',
            kind: MediaSourceKind.local,
            label: '测试库',
            location: 'D:/fixture',
          ),
        );
        const work = Work(
          id: 'old',
          title: '旧剧集',
          tmdbId: 7,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 3,
          tvdbId: 888,
          bangumiId: 999,
          year: 1998,
          bangumiScore: 9.8,
          voteAverage: 8.2,
          posterPath: '/old.jpg',
          logoPath: '/old-logo.png',
          backdropPath: '/old-back.jpg',
          seriesLabel: '旧标签',
          portraitBackdropPath: 'photos/locked.jpg',
          portraitBackdropLocked: true,
        );
        await repo.upsertWork(work);
        await repo.saveScrapeCandidates(work.id, const [
          ScrapeCandidateSummary(
            workId: 'old',
            tmdbId: 7,
            mediaType: TmdbMediaType.tv,
            title: '候选',
            score: 78,
            rank: 1,
          ),
        ]);
        const video = MediaVariant(
          id: 'v',
          sourceId: 'src',
          workId: 'old',
          relativePath: '作品/作品 - 01.mkv',
          fileName: '作品 - 01.mkv',
          fileSize: 100,
        );
        await repo.upsertMediaVariant(video);
        if (change == '写分集失败') {
          db.library.engine.execute(
            "CREATE TEMP TRIGGER fail_episode BEFORE INSERT ON episodes BEGIN SELECT RAISE(ABORT,'分集写入失败'); END;",
          );
        }
        var reached = false;
        Future<void> onRequest() async {
          if (reached) return;
          reached = true;
          switch (change) {
            case '删作品':
              await repo.deleteWork('old');
            case '改名称':
              await repo.upsertWork(
                work.copyWith(title: '已人工编辑', metadataLocked: true),
              );
            case '改文件归属锁':
              await repo.upsertMediaVariant(video.copyWith(workLocked: true));
          }
        }

        const subject = BangumiSubjectCandidate(
          id: 28,
          name: 'New',
          nameCn: '新作品',
          summary: '新简介',
          posterUrl: 'https://fixture.invalid/new.jpg',
        );
        const request = HybridMatchRequest(
          bangumiSubject: subject,
          tmdbDetail: TmdbWorkDetail(
            tmdbId: 73,
            mediaType: TmdbMediaType.movie,
            title: '新电影',
          ),
          tmdbSeasonNumber: 1,
          startEpisodeNumber: 1,
        );
        h.httpClient.handler = (method, uri) async {
          await onRequest();
          return KonataHttpResponse.text('{}', statusCode: 404);
        };
        final ctrl = h.createController(const WorkId.trusted('old'));
        final binding = hybrid
            ? ctrl.bindWorkHybrid(request)
            : ctrl.bindWorkBangumiOnly(subject);
        Object? failure;
        try {
          await binding;
        } catch (e) {
          failure = e;
        }
        expect(reached, isTrue);
        final actual = await repo.findWorkById('old');
        if (change == '正常') {
          expect(failure, isNull);
          expect(actual?.bangumiId, 28);
          expect(actual?.tmdbId, hybrid ? 73 : null);
          expect(actual?.tmdbMediaType, hybrid ? TmdbMediaType.movie : null);
          expect(actual?.matchedSeason, isNull);
          expect(actual?.tvdbId, isNull);
          expect(actual?.year, isNull);
          expect(actual?.bangumiScore, isNull);
          expect(actual?.voteAverage, isNull);
          expect(actual?.logoPath, isNull);
          expect(actual?.backdropPath, isNull);
          expect(actual?.portraitBackdropPath, 'photos/locked.jpg');
          expect((await repo.getScrapeCandidates('old')), isEmpty);
          expect(
            (await repo.getVariantsByWork('old')).single.episodeId,
            isNotNull,
          );
        } else if (change == '删作品') {
          expect(actual, isNull);
          expect(failure, isA<ScrapeWorkConflict>());
        } else {
          expect(actual?.title, change == '改名称' ? '已人工编辑' : '旧剧集');
          expect(actual?.bangumiId, 999);
          expect(await repo.getScrapeCandidates('old'), hasLength(1));
          expect(await repo.getEpisodesByWork('old'), isEmpty);
          final current = (await repo.getVariantsByWork('old')).single;
          expect(current.episodeId, isNull);
          expect(current.workLocked, change == '改文件归属锁');
          if (change == '写分集失败') {
            expect(failure.toString(), contains('分集写入失败'));
          } else {
            expect(failure, isA<ScrapeWorkConflict>());
          }
        }
      });
    }
  }
}
