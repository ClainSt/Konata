import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  const source = SourceId.trusted('source');
  const own = WorkId.trusted('own');
  const other = WorkId.trusted('other');
  const shared = SupplementaryAssetScope.seriesShared;
  late LibraryDatabase db;
  late MediaVariantDao variants;

  setUp(() {
    db = LibraryDatabase.openInMemory();
    addTearDown(db.close);
    variants = db.mediaVariants;
    db.mediaSources.upsert(
      const MediaSourceRecord(
        id: source,
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/测试',
      ),
    );
    for (final work in [own, other]) {
      db.works.upsert(WorkRecord(id: work, title: work.value));
    }
  });

  void add(
    String id,
    String path,
    AssetKind kind, {
    WorkId work = own,
    SupplementaryAssetScope scope = SupplementaryAssetScope.workExclusive,
    bool deleted = false,
  }) {
    variants.upsert(
      MediaVariantRecord(
        id: VariantId(id),
        workId: work,
        sourceId: source,
        relativePath: path,
        fileName: path,
        fileSize: 1024,
        assetKind: kind,
        assetScope: scope,
        deletedAtMs: deleted ? 21 : null,
      ),
    );
  }

  test('扫图标签按当前作品和其他季的有效共享资源判断，重复读取可见事务内变化和回滚', () {
    const series = SeriesGroupId.trusted('series');
    db.seriesGroups.upsert(const SeriesGroupRecord(id: series, title: '系列'));
    for (final work in [own, other]) {
      db.works.upsert(
        WorkRecord(id: work, title: work.value, seriesId: series, tmdbId: 1),
      );
    }
    bool visible() => variants.hasVisibleScansForWork(own);
    expect(
      variants.hasVisibleScansForWork(const WorkId.trusted('missing')),
      isFalse,
    );
    add('v', 'v.mkv', AssetKind.video, scope: shared);
    add('p', 'p.jpg', AssetKind.scanGallery, work: other);
    expect(visible(), isFalse);
    add('p', 'p.jpg', AssetKind.scanGallery, work: other, scope: shared);
    expect(visible(), isFalse);
    void update(String column, Object? value) => db.engine.execute(
      'UPDATE works SET $column = ? WHERE id = ?',
      [value, other.value],
    );
    update('tmdb_media_type', '未知类型');
    expect(visible(), isFalse);
    update('tmdb_media_type', TmdbMediaType.movie.name);
    expect(visible(), isTrue);
    update('tmdb_media_type', null);
    update('matched_season', 0);
    expect(visible(), isTrue);
    update('matched_season', null);
    update('tmdb_id', null);
    expect(visible(), isTrue);
    update('series_id', null);
    expect(visible(), isFalse);
    update('series_id', series.value);
    expect(visible(), isTrue);
    expect(
      () => db.engine.runTransaction<void>((tx) {
        update('deleted_at_ms', 1);
        expect(visible(), isFalse);
        throw StateError('回滚');
      }),
      throwsStateError,
    );
    expect(visible(), isTrue);
    variants.softDelete(const VariantId.trusted('p'), deletedAtMs: 123);
    expect(visible(), isFalse);
    add('local', 'local.jpg', AssetKind.scanGallery);
    expect(visible(), isTrue);
    db.works.softDelete(own, deletedAtMs: 10);
    expect(visible(), isFalse);
  });

  test('分类与全量解码一致，保留未知视频、同路径版本和墓碑选项', () async {
    add('old', 'movie.mkv', AssetKind.video);
    add('b', 'movie.mkv', AssetKind.video);
    add('a', 'movie.mkv', AssetKind.video);
    add('cd', 'album.flac', AssetKind.cdAlbum);
    add('cue', 'album.cue', AssetKind.cdAlbum);
    add('image', 'book.jpg', AssetKind.scanGallery);
    add('gone', 'old.flac', AssetKind.cdAlbum, deleted: true);
    add('other', 'other.flac', AssetKind.cdAlbum, work: other);
    db.engine.execute('UPDATE media_variants SET asset_kind = ? WHERE id = ?', [
      'unknown',
      'old',
    ]);
    for (final deleted in [false, true]) {
      final all = variants.listByWork(own, includeDeleted: deleted);
      expect(all, hasLength(deleted ? 7 : 6));
      for (final kind in AssetKind.values) {
        final filtered = variants.listByWork(
          own,
          assetKind: kind,
          includeDeleted: deleted,
        );
        expect(
          filtered.map((v) => v.id),
          all.where((v) => v.assetKind == kind).map((v) => v.id),
        );
      }
    }
    expect(
      variants
          .listByWork(own, assetKind: AssetKind.video)
          .map((v) => v.id.value),
      ['a', 'b', 'old'],
    );
    expect(
      variants
          .listByWork(own, assetKind: AssetKind.cdAlbum)
          .map((v) => v.id.value),
      ['cue', 'cd'],
    );
    final watched = await variants.watchByWork(own).first;
    expect(watched, hasLength(6));
    expect(watched.map((v) => v.assetKind).toSet(), AssetKind.values.toSet());
  });

  test('数据库列序变化后仍按列名读取完整版本和字幕，查询不复用旧数据', () {
    const ep = EpisodeId.trusted('episode');
    const id = VariantId.trusted('full');
    db.episodes.upsert(
      const EpisodeRecord(id: ep, workId: own, seasonNumber: 1),
    );
    variants.upsert(
      const MediaVariantRecord(
        id: id,
        canonicalKey: 'key',
        workId: own,
        episodeId: ep,
        sourceId: source,
        relativePath: '目录/原片.mkv',
        fileName: '原片.mkv',
        remoteFileId: 'remote',
        fileSize: 1234,
        assetKind: AssetKind.video,
        releaseGroup: '压制组',
        subtitleGroup: '字幕组',
        videoCodec: 'HEVC',
        bitDepth: '10bit',
        resolution: '1920×1080',
        audioCodec: 'FLAC',
        externalSubtitles: ['目录/字幕.ass', '目录/字幕.srt'],
        mappingLocked: true,
        workLocked: false,
        assetScope: shared,
        scopeLocked: true,
        updatedAtMs: 105,
        sourceDeviceId: '本机',
      ),
    );
    expect(variants.listByWork(own).single.id, id);
    final columns = db.engine
        .select('PRAGMA table_info(media_variants)')
        .map((r) => r['name'] as String)
        .toList()
        .reversed;
    db.engine.execute(
      'CREATE TEMP VIEW media_variants AS SELECT ${columns.join(',')} FROM main.media_variants',
    );
    for (final item in [
      variants.listByWork(own).single,
      variants.findByIds([id])[id]!,
      variants.findById(id)!,
      variants.listAll().single,
      variants.listBySource(source).single,
    ]) {
      expect(item.id, id);
      expect(item.canonicalKey, 'key');
      expect(item.workId, own);
      expect(item.episodeId, ep);
      expect(item.sourceId, source);
      expect(item.relativePath, '目录/原片.mkv');
      expect(item.remoteFileId, 'remote');
      expect(item.fileName, '原片.mkv');
      expect(item.fileSize, 1234);
      expect(item.assetKind, AssetKind.video);
      expect(item.releaseGroup, '压制组');
      expect(item.subtitleGroup, '字幕组');
      expect(item.videoCodec, 'HEVC');
      expect(item.bitDepth, '10bit');
      expect(item.resolution, '1920×1080');
      expect(item.audioCodec, 'FLAC');
      expect(item.externalSubtitles, ['目录/字幕.ass', '目录/字幕.srt']);
      expect(item.externalSubtitles.clear, throwsUnsupportedError);
      expect(item.mappingLocked, isTrue);
      expect(item.workLocked, isFalse);
      expect(item.assetScope, shared);
      expect(item.scopeLocked, isTrue);
      expect(item.updatedAtMs, 105);
      expect(item.sourceDeviceId, '本机');
      expect(item.deletedAtMs, isNull);
    }
    db.engine.execute('DROP VIEW temp.media_variants');
    variants.softDelete(id, deletedAtMs: 201);
    expect(variants.listByWork(own), isEmpty);
    expect(
      variants.listByWork(own, includeDeleted: true).single.deletedAtMs,
      201,
    );
  });

  test('三种扫图查询跨批去重，独享授权不扩展查询范围', () {
    final ids = [
      own,
      for (var i = 1; i < 500; i++) WorkId('missing-$i'),
      other,
      own,
      other,
    ];
    add('local', 'a.jpg', AssetKind.scanGallery);
    add('video', 'b.mkv', AssetKind.video, scope: shared);
    add('album', 'c.cue', AssetKind.cdAlbum, work: other, scope: shared);
    add(
      'deleted',
      'd.jpg',
      AssetKind.scanGallery,
      work: other,
      scope: shared,
      deleted: true,
    );
    add('private', 'e.jpg', AssetKind.scanGallery, work: other);
    db.engine.execute(
      'UPDATE media_variants SET asset_scope = ? WHERE id = ?',
      ['unknown', 'private'],
    );
    for (final members in [<WorkId>[], ids]) {
      expect(variants.hasScansForWorks(members), isFalse);
      expect(variants.scanPathsForWorks(members), isEmpty);
      expect(variants.scansByWork(members), isEmpty);
    }
    expect(
      variants.hasScansForWorks([other], includeExclusiveFor: own),
      isFalse,
    );
    expect(
      variants.hasScansForWorks([other], includeExclusiveFor: other),
      isTrue,
    );
    add('second', 'f.jpg', AssetKind.scanGallery, work: other, scope: shared);
    add('first', 'f.jpg', AssetKind.scanGallery, work: other, scope: shared);
    expect(variants.hasScansForWorks(ids), isTrue);
    expect(
      variants.scanPathsForWorks(ids, includeExclusiveFor: own),
      unorderedEquals([
        (sourceId: source, relativePath: 'a.jpg'),
        for (var i = 0; i < 2; i++) (sourceId: source, relativePath: 'f.jpg'),
      ]),
    );
    final groups = variants.scansByWork(ids, includeExclusiveFor: own);
    expect(groups.keys, unorderedEquals([own, other]));
    expect(groups[own]!.single.id.value, 'local');
    expect(groups[other]!.map((v) => v.id.value), ['first', 'second']);
    for (final id in ['first', 'second']) {
      variants.softDelete(VariantId(id), deletedAtMs: 32);
    }
    expect(variants.hasScansForWorks(ids), isFalse);
    expect(variants.scansByWork(ids, includeExclusiveFor: own).keys, [own]);
  });
}
