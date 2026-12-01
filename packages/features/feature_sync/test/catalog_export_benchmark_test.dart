import 'dart:convert';
import 'dart:io';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  test('大型目录导出及合并规划五轮基准，完整保留墓碑和规范哈希', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final lib = db.library;
    const works = 1000;
    const perWork = 12;
    const sources = 20;
    void seed(LibraryDatabase lib) {
      lib.engine.runTransaction((tx) {
        for (var i = 0; i < sources; i++) {
          final source = SourceId.trusted('bench-source-$i');
          lib.mediaSources.upsertInTx(
            tx,
            MediaSourceRecord(
              id: source,
              kind: MediaSourceKind.webdav,
              label: 'Source $i',
              location: 'https://fixture.invalid/dav/$i',
              updatedAtMs: 1000,
            ),
          );
          lib.ignoredFolders.upsertInTx(
            tx,
            IgnoredFolderRecord(
              id: '${source.value}::ignore',
              sourceId: source,
              relativePath: 'ignore',
              updatedAtMs: 1000,
              deletedAtMs: i.isEven ? 1000 : null,
            ),
          );
        }
        for (var i = 0; i < works; i++) {
          final work = WorkId.trusted('bench-work-$i');
          lib.works.upsertInTx(
            tx,
            WorkRecord(
              id: work,
              title: 'Fixture $i',
              tmdbId: 100000 + i,
              tmdbMediaType: TmdbMediaType.tv,
              matchedSeason: 1,
              updatedAtMs: 1000,
            ),
          );
          for (var n = 1; n <= perWork; n++) {
            final episode = EpisodeId.trusted('bench-ep-$i-$n');
            final deleted = n == perWork ? 1000 : null;
            lib.episodes.upsertInTx(
              tx,
              EpisodeRecord(
                id: episode,
                workId: work,
                seasonNumber: 1,
                episodeNumber: n,
                updatedAtMs: 1000,
                deletedAtMs: deleted,
              ),
            );
            lib.mediaVariants.upsertInTx(
              tx,
              MediaVariantRecord(
                id: VariantId.trusted('bench-var-$i-$n'),
                workId: work,
                episodeId: episode,
                sourceId: SourceId.trusted('bench-source-${i % sources}'),
                relativePath: 'work-$i/$n.mkv',
                fileName: '$n.mkv',
                fileSize: 100,
                updatedAtMs: 1000,
                deletedAtMs: deleted,
              ),
            );
          }
        }
      });
    }

    seed(lib);
    final slice = LibraryCatalogSyncSlice(libraryDb: lib, nowMs: () => 1000);
    final warm = await slice.exportSlice(localDeviceId: 'benchmark');
    expect(warm.data['works'], hasLength(works));
    expect(warm.data['episodes'], hasLength(works * perWork));
    expect(warm.data['variants'], hasLength(works * perWork));
    expect(warm.data['ignoredFolders'], hasLength(sources));
    final hash = SyncSanitizer.computeSliceDataSha256(
      sliceId: slice.sliceId,
      schemaVersion: slice.schemaVersion,
      data: warm.data,
    );
    // 固定优化前规范哈希，保护排序、墓碑和导出协议不发生隐式变化。
    expect(
      hash,
      '32b3fbdba04f1bfcc9ffec5179e1b140766992d150d35e007e84f5d898880fd8',
    );
    expect(slice.planMerge(local: warm, remote: warm).hasChanges, isFalse);
    final exports = <int>[];
    final plans = <int>[];
    for (var i = 0; i < 5; i++) {
      final timer = Stopwatch()..start();
      final next = await slice.exportSlice(localDeviceId: 'benchmark');
      timer.stop();
      exports.add(timer.elapsedMicroseconds);
      expect(
        SyncSanitizer.computeSliceDataSha256(
          sliceId: slice.sliceId,
          schemaVersion: slice.schemaVersion,
          data: next.data,
        ),
        hash,
      );
      timer.reset();
      timer.start();
      final plan = slice.planMerge(local: warm, remote: next);
      timer.stop();
      plans.add(timer.elapsedMicroseconds);
      expect(plan.hasChanges, isFalse);
    }
    stdout.writeln(
      'CATALOG_BENCHMARK ${jsonEncode({'works': works, 'episodes': works * perWork, 'variants': works * perWork, 'sources': sources, 'sha256': hash, 'export_us': exports, 'plan_us': plans})}',
    );
    // 真实变更使用同一初始目录，每轮新建内存库，避免上一轮已提交的结果影响工作量。
    final remote = SyncSlicePayload(
      sliceId: slice.sliceId,
      schemaVersion: slice.schemaVersion,
      exportedAtMs: 2000,
      sourceDeviceId: 'remote-benchmark',
      data: {
        ...warm.data,
        'works': [
          for (final row
              in (warm.data['works'] as List).cast<Map<String, Object?>>())
            {
              ...row,
              'title': 'Remote ${row['title']}',
              'updatedAtMs': 2000,
              'sourceDeviceId': 'remote-benchmark',
            },
        ],
        'variants': [
          for (final row
              in (warm.data['variants'] as List).cast<Map<String, Object?>>())
            if ((row['id'] as String).endsWith('-11'))
              {
                ...row,
                'updatedAtMs': 2000,
                'deletedAtMs': 2000,
                'sourceDeviceId': 'remote-benchmark',
              }
            else
              row,
        ],
      },
    );
    final changePlans = <int>[];
    final commits = <int>[];
    // 锁定完整提交后的规范数据，后续优化不得隐式改变任一记录。
    const mergedHash =
        '414ebee2f90c54e9d74da5aebb850089cd7f0df750c8c180aa06dd037c91178b';
    for (var round = 0; round <= 5; round++) {
      final isolated = KonataDatabaseBundle.openInMemory();
      try {
        seed(isolated.library);
        final target = LibraryCatalogSyncSlice(
          libraryDb: isolated.library,
          nowMs: () => 3000,
        );
        final initial = await target.exportSlice(localDeviceId: 'benchmark');
        String hashOf(SyncSlicePayload payload) =>
            SyncSanitizer.computeSliceDataSha256(
              sliceId: payload.sliceId,
              schemaVersion: payload.schemaVersion,
              data: payload.data,
            );
        expect(hashOf(initial), hash);
        final clock = Stopwatch()..start();
        final plan = target.planMerge(local: initial, remote: remote);
        clock.stop();
        if (round > 0) changePlans.add(clock.elapsedMicroseconds);
        expect(plan.insertCount, 0);
        expect(plan.updateCount, works);
        expect(plan.deleteCount, works);
        expect(plan.planData.worksToUpsert, hasLength(works));
        expect(plan.planData.variantsToUpsert, hasLength(works));
        clock.reset();
        clock.start();
        isolated.library.engine.runTransaction((tx) {
          target.applyMergePlan(
            DatabaseBundleSyncTransactionContext(
              localDeviceId: 'benchmark',
              appliedAtMs: 3000,
              libraryTx: tx,
            ),
            plan,
          );
        });
        clock.stop();
        if (round > 0) commits.add(clock.elapsedMicroseconds);
        final actual = await target.exportSlice(localDeviceId: 'benchmark');
        final actualWorks = (actual.data['works'] as List)
            .cast<Map<String, Object?>>();
        final actualVariants = (actual.data['variants'] as List)
            .cast<Map<String, Object?>>();
        expect(actualWorks, hasLength(works));
        expect(
          actualWorks.every(
            (row) =>
                (row['title'] as String).startsWith('Remote ') &&
                row['updatedAtMs'] == 2000 &&
                row['sourceDeviceId'] == 'remote-benchmark',
          ),
          isTrue,
        );
        expect(actualVariants, hasLength(works * perWork));
        expect(
          actualVariants.where((row) => row['deletedAtMs'] == 2000),
          hasLength(works),
        );
        expect(
          actualVariants.where((row) => row['deletedAtMs'] == 1000),
          hasLength(works),
        );
        expect(
          actualVariants.where((row) => row['deletedAtMs'] == null),
          hasLength(works * (perWork - 2)),
        );
        expect(actual.data['episodes'], initial.data['episodes']);
        expect(actual.data['ignoredFolders'], initial.data['ignoredFolders']);
        expect(
          target.planMerge(local: actual, remote: remote).hasChanges,
          isFalse,
        );
        expect(
          target.planMerge(local: actual, remote: initial).hasChanges,
          isFalse,
        );
        final digest = hashOf(actual);
        expect(digest, mergedHash, reason: '第 $round 轮提交结果不一致');
      } finally {
        await isolated.close();
      }
    }
    stdout.writeln(
      'CATALOG_CHANGE_BENCHMARK ${jsonEncode({'works': works, 'updated': works, 'deleted': works, 'sha256': mergedHash, 'plan_us': changePlans, 'commit_us': commits})}',
    );
  });
}
