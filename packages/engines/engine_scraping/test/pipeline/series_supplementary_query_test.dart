import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  test('共享视频只取原作品最新的非音频有效进度，忽略跨批次错挂与墓碑', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    final owners = {for (var i = 0; i < 805; i++) 'ep$i': 'work$i'};
    bundle.userState.engine.runTransaction((tx) {
      void play(String id, String work, String ep, int time, {int? removed}) {
        bundle.userState.playbackRecords.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id: id,
            workId: WorkId(work),
            episodeId: EpisodeId(ep),
            variantId: VariantId('v-$id'),
            playedAtMs: time,
            positionSeconds: time,
            deletedAtMs: removed,
          ),
        );
      }

      for (final entry in owners.entries) {
        play(entry.key, entry.value, entry.key, 2);
      }
      play('wrong', 'work0', 'ep400', 60);
      play('cd::later', 'work400', 'ep400', 50);
      play('gone', 'work400', 'ep400', 40, removed: 80);
      play('z', 'work400', 'ep400', 3);
      play('a', 'work400', 'ep400', 3);
      play('audio', 'work0', 'cd::only', 10);
      play('moved', 'work1', 'no-owner', 10);
    });
    owners.addAll({'cd::only': 'work0', 'no-owner': 'work0'});
    final rows = await repository.getSharedVideoPlaybacks(owners);
    expect(rows, hasLength(805));
    expect(rows['ep0']?.id, 'ep0');
    expect(rows['ep804']?.id, 'ep804');
    final expected = (await repository.getPlaybacksByWork(
      'work400',
    )).firstWhere((r) => !r.isAudioRecord);
    expect(rows['ep400']?.id, expected.id);
    expect(rows['ep400']?.positionSeconds, 3);
    expect(rows.containsKey('cd::only'), isFalse);
    expect(rows.containsKey('no-owner'), isFalse);
    expect(await repository.getSharedVideoPlaybacks({}), isEmpty);
  });

  test('跨批次保留徽标冷却和独享版本，删除或跨作品的分集不得成为特典入口', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    final library = bundle.library;
    const source = SourceId.trusted('s');
    const series = SeriesGroupId.trusted('g');
    library.seriesGroups.upsert(
      const SeriesGroupRecord(id: series, title: '系列'),
    );
    library.mediaSources.upsert(
      const MediaSourceRecord(
        id: source,
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/测试',
      ),
    );
    final ids = List.generate(402, (i) => 'work$i');
    library.engine.runTransaction((tx) {
      for (final id in ids) {
        library.works.upsertInTx(
          tx,
          WorkRecord(id: WorkId(id), title: id, seriesId: series),
        );
      }
      for (final id in ['active', 'deleted', 'another']) {
        library.episodes.upsertInTx(
          tx,
          EpisodeRecord(
            id: EpisodeId(id),
            workId: WorkId(id == 'another' ? 'work0' : 'work401'),
            seasonNumber: 0,
            category: EpisodeCategory.extra,
            deletedAtMs: id == 'deleted' ? 5 : null,
          ),
        );
      }
      void add(String id, String? ep, AssetKind kind, {int? deletedAt}) {
        library.mediaVariants.upsertInTx(
          tx,
          MediaVariantRecord(
            id: VariantId(id),
            sourceId: source,
            workId: WorkId('work401'),
            episodeId: ep == null ? null : EpisodeId(ep),
            fileName: id,
            relativePath: id,
            fileSize: 42,
            assetKind: kind,
            deletedAtMs: deletedAt,
            assetScope: SupplementaryAssetScope.workExclusive,
          ),
        );
      }

      add('z', 'active', AssetKind.video);
      add('a', 'active', AssetKind.video);
      add('removed', 'active', AssetKind.video, deletedAt: 6);
      add('no-episode', null, AssetKind.video);
      add('not-owned', 'another', AssetKind.video);
      add('gone', 'deleted', AssetKind.video);
      add('album', 'deleted', AssetKind.cdAlbum);
      add('scan', 'another', AssetKind.scanGallery);
    });
    library.engine.execute(
      'UPDATE ${MediaVariantsSchema.table} SET ${MediaVariantsSchema.colAssetKind} = ? '
      'WHERE ${MediaVariantsSchema.colId} = ?;',
      ['unknown', 'z'],
    );
    for (final id in ['work0', 'work401', 'unrelated']) {
      bundle.cache.artworkNegativeCache.upsert(
        ArtworkNegativeCacheRecord(
          workId: WorkId(id),
          slot: ArtworkSlot.logo,
          negativeUntilMs: 200,
          probedSourceMask: 3,
          updatedAtMs: 5,
        ),
      );
    }
    final works = await repository.getWorksBySeries(series.value);
    expect(works, hasLength(ids.length));
    expect(
      works.where((w) => w.logoNegativeMask == 3).map((w) => w.id),
      unorderedEquals(['work0', 'work401']),
    );
    final selected = await repository.getSupplementaryByWorkIds([
      ...ids,
      ids.last,
    ]);
    expect(selected.keys, [ids.last]);
    final entries = selected[ids.last]!;
    expect(entries.map((row) => row.variant.id), ['z', 'a', 'album', 'scan']);
    expect(entries.map((row) => row.episode?.id), [
      'active',
      'active',
      null,
      null,
    ]);
    expect(await repository.getSupplementaryByWorkIds([]), isEmpty);
    // 两个批次互换位置后，旧的语句绑定和结果不能泄漏到另一组作品。
    final reversed = await repository.getSupplementaryByWorkIds(
      ids.reversed.toList(),
    );
    expect(reversed.keys, ['work401']);
    expect(reversed['work401']!.map((row) => row.variant.id), [
      'z',
      'a',
      'album',
      'scan',
    ]);
    library.engine.execute(
      "UPDATE episodes SET category = 'main' WHERE id = 'active'",
    );
    final removed = await repository.getSupplementaryByWorkIds(ids);
    expect(removed['work401']!.map((row) => row.variant.id), ['album', 'scan']);
    expect(
      await repository.getSupplementaryByWorkIds(ids.take(400).toList()),
      isEmpty,
    );
  });
}
