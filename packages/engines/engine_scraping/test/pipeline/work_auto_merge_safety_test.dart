import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

class _MergePhotos implements WorkArtworkStoragePort {
  _MergePhotos(this.onMerge);
  final Future<void> Function(String) onMerge;
  @override
  Future<void> mergeWorkPhotos({
    required String sourceWorkId,
    required String targetWorkId,
    String? targetTitle,
  }) => onMerge(sourceWorkId);
  @override
  Future<void> renameWorkFolderIfNeeded(String workId, String newTitle) =>
      throw UnsupportedError('不应改名');
  @override
  Future<void> deleteWorkPhotos(String workId) =>
      throw UnsupportedError('不应清理图片');
  @override
  Future<bool> deleteManagedStill(String workId, String path) =>
      throw UnsupportedError('不应移除剧照');
}

void main() {
  late StorageScrapeRepository repo;
  late void Function() rejectHistory;
  const source = MediaSource(
    id: 's',
    kind: MediaSourceKind.local,
    label: '测试盘',
    location: 'D:/readonly',
  );

  Future<void> add(
    String id, {
    bool target = false,
    String? lock,
    bool extra = false,
    int copies = 1,
    bool occupied = false,
    int subject = 33,
  }) async {
    await repo.upsertWork(
      Work(
        id: id,
        title: id,
        bangumiId: subject,
        scrapeStatus: ScrapeStatus.matched,
        isManualLocked: target,
        metadataLocked: lock == '资料',
        posterLocked: lock == '海报',
        seriesLocked: lock == '系列',
      ),
    );
    final eid = occupied
        ? ScrapeWorkPersister.deterministicId('$id::main::S1::E1')
        : 'ep-$id';
    await repo.upsertEpisode(
      Episode(
        id: eid,
        workId: id,
        seasonNumber: extra ? 0 : 1,
        episodeNumber: occupied ? 7 : 1,
        category: extra ? EpisodeCategory.extra : EpisodeCategory.main,
        extraType: extra ? ExtraKind.sp : null,
        title: '标题$id',
      ),
    );
    for (var i = 1; i <= copies; i++) {
      await repo.upsertMediaVariant(
        MediaVariant(
          id: 'v-$id-$i',
          workId: id,
          episodeId: eid,
          sourceId: 's',
          fileName: '$i.mkv',
          relativePath: '$id/$i.mkv',
          fileSize: i,
          mappingLocked: lock == '分集',
          scopeLocked: lock == '范围',
          workLocked: lock == '归属',
        ),
      );
    }
  }

  Future<void> history(String id) async {
    final v = (await repo.getVariantsByWork(id)).first;
    await repo.recordPlayback(
      PlaybackRecord(
        id: 'r-$id',
        workId: id,
        variantId: v.id,
        episodeId: v.episodeId!,
        seasonNumber: 1,
        episodeNumber: 1,
        episodeTitle: '标题$id',
        sourceType: MediaSourceKind.local,
        playedAt: DateTime.utc(2026),
        positionSeconds: 76,
        durationSeconds: 1200,
      ),
    );
  }

  setUp(() async {
    final db = openTestScrapeDatabase();
    repo = db.repository;
    rejectHistory = () => db.bundle.userState.engine.execute('''
      CREATE TRIGGER reject_history BEFORE INSERT ON playback_records
      WHEN NEW.work_id='a' AND NEW.variant_id='v-b-1' BEGIN SELECT RAISE(ABORT,'历史库写入被拒绝'); END;
    ''');
    await repo.upsertMediaSource(source);
  });

  for (final lock in ['分集', '资料', '海报', '系列', '归属', '范围']) {
    test('自动合并保留人工锁定的源作品 $lock', () async {
      await add('a', target: true);
      await add('b', lock: lock);
      final outcome = await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
        repository: repo,
        sourceId: 's',
      );
      expect(outcome.absorbedIds, isEmpty);
      expect(await repo.findWorkById('b'), isNotNull);
      expect((await repo.getVariantsByWork('b')).single.episodeId, 'ep-b');
    });
  }

  test('自动归并保留同一特典的多个版本，区分其他压制组特典', () async {
    await add('a', target: true, extra: true);
    await add('b', extra: true, copies: 2);
    await add('c', extra: true);
    await history('b');
    final outcome = await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
      repository: repo,
      sourceId: 's',
    );
    expect(outcome.absorbedIds, {'b', 'c'});
    final eps = await repo.getEpisodesByWork('a');
    expect(eps, hasLength(3));
    final ids = {
      for (final v in await repo.getVariantsByWork('a')) v.id: v.episodeId,
    };
    expect(ids['v-b-1'], ids['v-b-2']);
    expect(ids.values.toSet(), hasLength(3));
    final record = (await repo.getPlaybacksByWork('a')).single;
    expect(record.episodeId, ids['v-b-1']);
    expect(record.positionSeconds, 76);
  });

  test('自动归并不能用旧编号的主键覆盖已改号的分集', () async {
    await add('a', target: true, occupied: true);
    await add('b');
    await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
      repository: repo,
      sourceId: 's',
    );
    final eps = await repo.getEpisodesByWork('a');
    expect(
      {for (final ep in eps) ep.episodeNumber: ep.title},
      {1: '标题b', 7: '标题a'},
    );
  });

  for (final fail in ['图片', '播放记录', '同时']) {
    test('后置$fail故障时保留已提交的归并并继续处理下一部', () async {
      await add('a', target: true);
      await add('b');
      await add('c');
      await history('b');
      if (fail != '图片') rejectHistory();
      final called = <String>[];
      final result = await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
        repository: repo,
        sourceId: 's',
        photosStorage: _MergePhotos((id) async {
          called.add(id);
          if (id == 'b' && fail != '播放记录') throw StateError('同名图片冲突');
        }),
      );
      expect(result.absorbedIds, {'b', 'c'});
      expect(result.targets, {'b': 'a', 'c': 'a'});
      expect(result.followUpFailures, {
        'b': {
          if (fail != '图片') WorkMergeFollowUp.playbackHistory,
          if (fail != '播放记录') WorkMergeFollowUp.photos,
        },
      });
      expect(result.warning, contains('1 部已合并'));
      expect(result.warning, isNot(contains('同名图片冲突')));
      expect(called, ['b', 'c']);
      expect(await repo.getVariantsByWork('a'), hasLength(3));
      final kept = await repo.getPlaybacksByWork(fail == '图片' ? 'a' : 'b');
      expect(kept.single.positionSeconds, 76);
    });
  }
  for (final edit in ['分集锁', '作品锁', '忽略目录', '换源', '删除', '重绑']) {
    test('自动归并等待上一部图片期间出现$edit，保留现场并完成其他归并', () async {
      await add('a', target: true);
      await add('b');
      await add('c');
      await add('d');
      final result = await ReleaseGroupWorkMerger.mergeSameSourceIdentityWorks(
        repository: repo,
        sourceId: 's',
        photosStorage: _MergePhotos((id) async {
          if (id != 'b') return;
          final c = (await repo.findWorkById('c'))!;
          switch (edit) {
            case '分集锁':
              final v = (await repo.getVariantsByWork('c')).single;
              await repo.upsertMediaVariant(v.copyWith(mappingLocked: true));
            case '作品锁':
              await repo.upsertWork(c.copyWith(isManualLocked: true));
            case '忽略目录':
              await repo.addIgnoredFolder('s', 'c');
            case '换源':
              await repo.upsertMediaSource(
                source.copyWith(location: 'D:/other'),
              );
            case '删除':
              repo.deleteWorkRelations('c', ignoreFolderOnRescan: false);
            case '重绑':
              await repo.upsertWork(c.copyWith(bangumiId: 44));
          }
        }),
      );
      expect(result.skippedConflicts, {'c', if (edit == '换源') 'd'});
      expect(result.absorbedIds, {'b', if (edit != '换源') 'd'});
      expect((await repo.findVariantById('v-b-1'))?.workId, 'a');
      expect(
        (await repo.findVariantById('v-c-1'))?.workId,
        edit == '删除' ? null : 'c',
      );
      if (edit == '换源') {
        expect((await repo.findVariantById('v-d-1'))?.workId, 'd');
      }
    });
  }
}
