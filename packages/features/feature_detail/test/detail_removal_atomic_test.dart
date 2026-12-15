import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final delta in ['改绑', '换目录', '新增版本', '更换媒体源', '控制器重载', '保持不变']) {
    test('详情移除确认期间$delta，按用户看到的文件清单校验', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      final source = MediaSource(
        id: 's',
        kind: MediaSourceKind.local,
        label: '源',
        location: h.tempRoot.path,
      );
      const work = Work(
        id: 'w',
        title: '作品',
        tmdbId: 1,
        scrapeStatus: ScrapeStatus.matched,
      );
      const file = MediaVariant(
        id: 'v',
        workId: 'w',
        sourceId: 's',
        relativePath: 'A/01.mkv',
        fileName: '01.mkv',
        fileSize: 3,
      );
      await repo.upsertMediaSource(source);
      await repo.upsertWork(work);
      await repo.upsertMediaVariant(file);
      await repo.saveScrapeCandidates('w', const [
        ScrapeCandidateSummary(
          workId: 'w',
          tmdbId: 123,
          mediaType: TmdbMediaType.tv,
          title: '待选作品',
          score: .95,
          rank: 1,
        ),
      ]);
      final controller = h.createController(const WorkId.trusted('w'));
      await controller.load();
      expect(controller.bundle!.variants.single.id, file.id);
      final displayed = controller.bundle!;
      if (delta == '控制器重载') {
        await repo.upsertWork(work.copyWith(title: '替换后的作品'));
        await controller.load();
        expect(controller.bundle!.work.title, '替换后的作品');
      }
      if (delta == '改绑') await repo.upsertWork(work.copyWith(tmdbId: 2));
      if (delta == '换目录') {
        await repo.upsertMediaVariant(file.copyWith(relativePath: 'B/01.mkv'));
      }
      if (delta == '新增版本') {
        await repo.upsertMediaVariant(
          const MediaVariant(
            id: 'v2',
            workId: 'w',
            sourceId: 's',
            relativePath: 'B/02.mkv',
            fileName: '02.mkv',
            fileSize: 4,
          ),
        );
      }
      if (delta == '更换媒体源') {
        await repo.upsertMediaSource(
          source.copyWith(location: '${source.location}/新目录'),
        );
      }
      final events = <LibraryWorkChangedEvent>[];
      final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(
        events.add,
      );
      addTearDown(sub.cancel);
      final result = controller.deleteWorkFromLibrary(
        addToIgnoreList: true,
        displayed: delta == '控制器重载' ? displayed : null,
      );
      if (delta == '保持不变') {
        expect((await result).removed, isTrue);
        expect(await repo.findWorkById('w'), isNull);
        expect(await repo.getIgnoredFolders('s'), ['A']);
        return;
      }
      await expectLater(result, throwsA(isA<ScrapeWorkConflict>()));
      await Future<void>.delayed(Duration.zero);
      expect((await repo.findWorkById('w'))!.tmdbId, delta == '改绑' ? 2 : 1);
      expect(
        (await repo.getVariantsByWork('w')).length,
        delta == '新增版本' ? 2 : 1,
      );
      expect(await repo.getIgnoredFolders('s'), isEmpty);
      expect(await repo.getScrapeCandidates('w'), hasLength(1));
      expect(events, isEmpty);
    });
  }

  for (final relationFailure in [true, false]) {
    test('详情移除事务与独立清理故障：关系=$relationFailure', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      final db = h.databases;
      final file = File('${h.tempRoot.path}/source/A/01.mkv');
      await file.parent.create(recursive: true);
      await file.writeAsBytes([1, 2, 3]);
      await repo.upsertMediaSource(
        MediaSource(
          id: 's',
          kind: MediaSourceKind.local,
          label: '隔离媒体源',
          location: '${h.tempRoot.path}/source',
        ),
      );
      await repo.upsertWork(const Work(id: 'w', title: '测试移除'));
      await repo.upsertWork(const Work(id: 'keep', title: '保留作品'));
      await repo.upsertEpisode(
        const Episode(id: 'ep', workId: 'w', seasonNumber: 1, episodeNumber: 1),
      );
      await repo.upsertMediaVariant(
        const MediaVariant(
          id: 'v',
          workId: 'w',
          episodeId: 'ep',
          sourceId: 's',
          relativePath: 'A/01.mkv',
          fileName: '01.mkv',
          fileSize: 3,
        ),
      );
      await repo.saveScrapeCandidates('w', const [
        ScrapeCandidateSummary(
          workId: 'w',
          tmdbId: 100,
          mediaType: TmdbMediaType.tv,
          title: '测试移除',
          score: .95,
          rank: 1,
          reasons: ['title_exact'],
        ),
      ]);
      await h.photosStorage.writeArtwork(
        workId: 'w',
        subfolder: PhotoSubfolder.posters,
        cacheKey: 'poster.jpg',
        bytes: Uint8List.fromList([1, 2, 3]),
        title: '测试移除',
      );
      Future<Uint8List?> image() => h.photosStorage.readArtwork(
        workId: 'w',
        subfolder: PhotoSubfolder.posters,
        cacheKey: 'poster.jpg',
        title: '测试移除',
      );
      expect(await image(), isNotNull);
      final controller = h.createController(const WorkId.trusted('w'));
      final events = <LibraryWorkChangedEvent>[];
      final sourceEvents = <MediaSourceChangedEvent>[];
      final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(
        events.add,
      );
      final sourceSub = h.domainEventBus.on<MediaSourceChangedEvent>().listen(
        sourceEvents.add,
      );
      addTearDown(sub.cancel);
      addTearDown(sourceSub.cancel);
      if (relationFailure) {
        db.library.engine.execute("""
          CREATE TRIGGER reject_detail_removal BEFORE UPDATE ON media_variants
          WHEN NEW.id = 'v' AND NEW.deleted_at_ms IS NOT NULL
          BEGIN SELECT RAISE(ABORT, '注入媒体墓碑失败'); END;
        """);
        await expectLater(
          controller.deleteWorkFromLibrary(addToIgnoreList: true),
          throwsA(predicate((error) => error.toString().contains('注入媒体墓碑失败'))),
        );
        await Future<void>.delayed(Duration.zero);
        expect(await repo.getIgnoredFolders('s'), isEmpty);
        expect(await repo.findWorkById('w'), isNotNull);
        expect(await repo.getVariantsByWork('w'), hasLength(1));
        expect(await repo.getEpisodesByWork('w'), hasLength(1));
        expect(await repo.getScrapeCandidates('w'), hasLength(1));
        expect(await image(), isNotNull);
        expect(events, isEmpty);
        expect(sourceEvents, isEmpty);
        db.library.engine.execute('DROP TRIGGER reject_detail_removal');
      } else {
        db.cache.engine.execute("""
          CREATE TRIGGER reject_detail_cache BEFORE DELETE ON scrape_candidates
          WHEN OLD.work_id = 'w'
          BEGIN SELECT RAISE(ABORT, '注入候选清理失败'); END;
        """);
      }
      final result = await controller.deleteWorkFromLibrary(
        addToIgnoreList: true,
      );
      expect(result.removed, isTrue);
      expect(result.followUpComplete, relationFailure);
      expect(
        result.followUpFailures,
        relationFailure ? isEmpty : {WorkRemovalFollowUp.scrapeCandidates},
      );
      await Future<void>.delayed(Duration.zero);
      expect(await repo.findWorkById('w'), isNull);
      expect(await repo.findWorkById('keep'), isNotNull);
      expect(await repo.getVariantsByWork('w'), isEmpty);
      expect(await repo.getEpisodesByWork('w'), isEmpty);
      expect(await repo.getIgnoredFolders('s'), ['A']);
      expect(
        await repo.getScrapeCandidates('w'),
        hasLength(relationFailure ? 0 : 1),
      );
      expect(await image(), isNull);
      expect(events.map((event) => event.reason), ['deleted']);
      expect(sourceEvents.map((event) => event.sourceId.value), ['s']);
      expect(await file.readAsBytes(), [1, 2, 3]);
    });
  }
}
