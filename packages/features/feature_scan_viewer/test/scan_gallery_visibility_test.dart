import 'dart:io';

import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  const series = SeriesGroupId.trusted('series');
  const here = WorkId.trusted('current');
  const src = SourceId.trusted('s');
  const alt = SourceId.trusted('alt');
  const other = WorkId.trusted('z-first');
  const last = WorkId.trusted('a-last');
  const duplicate = WorkId.trusted('duplicate');
  late KonataDatabaseBundle db;
  late LibraryDatabase lib;

  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    lib = db.library;
    for (final source in [src, alt]) {
      lib.mediaSources.upsert(
        MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.local,
          label: source.value,
          location: 'D:/测试',
        ),
      );
    }
    lib.seriesGroups.upsert(const SeriesGroupRecord(id: series, title: '系列'));
  });

  void member(WorkId id, int order, {int? tmdb = 72, int? season}) {
    lib.works.upsert(
      WorkRecord(
        id: id,
        title: '作品$order',
        seriesId: series,
        seriesOrder: order,
        tmdbId: tmdb,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: season,
      ),
    );
  }

  void add(
    WorkId owner,
    String id,
    String path, {
    SourceId source = src,
    bool shared = true,
  }) {
    lib.mediaVariants.upsert(
      MediaVariantRecord(
        id: VariantId(id),
        workId: owner,
        sourceId: source,
        relativePath: path,
        fileName: path.split('/').last,
        fileSize: 32,
        assetKind: AssetKind.scanGallery,
        assetScope: shared
            ? SupplementaryAssetScope.seriesShared
            : SupplementaryAssetScope.workExclusive,
      ),
    );
  }

  ScanWorkDataset verify(List<String> ids, {PhotosStorage? photos}) {
    expect(ScanGalleryRepository.hasScansForWork(db, here), ids.isNotEmpty);
    expect(ScanGalleryRepository.countScansForWork(db, here), ids.length);
    final data = ScanGalleryRepository.loadWorkDataset(
      db,
      here,
      photosStorage: photos,
    );
    expect(data.scanVariants.map((v) => v.id), ids);
    return data;
  }

  test('同季度排除不影响系列角标和标题，空编号不误判为同季度', () async {
    member(duplicate, 2);
    add(duplicate, 'hidden', 'Scan/图.jpg');
    expect(verify([]), same(ScanWorkDataset.empty));
    member(here, 1);
    final root = Directory('build/scan_title_lookup');
    final photos = PhotosStorage(overrideRoot: root);
    final data = verify([], photos: photos);
    expect(data.showSeriesSharedBadge, isTrue);
    expect(
      (await photos.resolveWorkDirectory(duplicate.value)).path,
      endsWith(
        PhotosStorage.formatWorkFolderName(
          workId: duplicate.value,
          title: '作品2',
        ),
      ),
    );
    member(here, 1, tmdb: null);
    member(duplicate, 2, tmdb: null);
    verify(['hidden']);
    lib.works.softDelete(here, deletedAtMs: 91);
    expect(verify([]), same(ScanWorkDataset.empty));
  });

  test('损坏的艺术图不影响扫图标签、计数、标题或跨季画廊', () {
    member(here, 1, season: 1);
    member(other, 2, season: 2);
    add(other, 'shared', 'Scan/图.jpg');
    const corrupt = 'UPDATE works SET poster_ref_json = ? WHERE id = ?';
    lib.engine.execute(corrupt, ['{', other.value]);
    final result = verify(['shared']);
    expect(result.work?.id, here);
    expect(result.work?.title, '作品1');
    expect(result.showSeriesSharedBadge, isTrue);
    lib.engine.execute(corrupt, ['[', here.value]);
    add(here, 'local', 'Scan/图.jpg', shared: false);
    expect(verify(['local']).work?.title, '作品1');
    final rows = lib.engine.select('SELECT poster_ref_json FROM works');
    expect(rows.map((row) => row.columnAt(0)), unorderedEquals(['{', '[']));
  });

  test('媒体类型未知或缺失时，标签与计数和画廊沿用相同的同季判定', () {
    member(here, 1);
    member(other, 2);
    add(other, 'shared', 'Scan/图.jpg');
    const update = 'UPDATE works SET tmdb_media_type = ? WHERE id = ?';
    lib.engine.execute(update, ['未知类型', other.value]);
    verify(['shared']);
    lib.engine.execute(update, [null, here.value]);
    verify([]);
    lib.engine.execute(update, ['另一类型', here.value]);
    verify([]);
    lib.engine.execute(update, [TmdbMediaType.movie.name, other.value]);
    verify(['shared']);
    lib.works.softDelete(other, deletedAtMs: 17);
    verify([]);
    add(here, 'own', 'Scan/图.jpg', shared: false);
    verify(['own']);
  });

  test('同源路径按小写去重，跨批次遵循成员顺序，跨来源同路径独立显示', () {
    member(here, 1, season: 1);
    member(other, 2, season: 2);
    member(last, 501, season: 501);
    lib.engine.runTransaction((tx) {
      for (var i = 3; i <= 500; i++) {
        lib.works.upsertInTx(
          tx,
          WorkRecord(
            id: WorkId('m$i'),
            title: '作品$i',
            seriesId: series,
            seriesOrder: i,
          ),
        );
      }
    });
    add(last, 'last', 'A/Ä.jpg');
    add(other, 'private', 'C/1.jpg', shared: false);
    verify(['last']);
    add(other, 'z', 'A/ä.JPG');
    add(other, 'b', 'A/ä.JPG');
    add(other, 'a', 'A/ä.JPG');
    verify(['a']);
    add(here, 'own', 'Z/图.jpg', shared: false);
    add(other, 'shadow', 'z/图.JPG');
    add(here, 'alternative', 'a/ä.jpg', source: alt);
    final data = verify(['alternative', 'own', 'a']);
    expect(data.sourcesById.keys, unorderedEquals(['s', 'alt']));
    expect(data.sourceViewsById.keys, unorderedEquals(['s', 'alt']));
    expect(data.scanVariants.clear, throwsUnsupportedError);
    add(here, 'local', 'A/Ä.JPG', shared: false);
    final ids = ScanGalleryRepository.loadWorkDataset(
      db,
      here,
    ).scanVariants.map((v) => v.id).toList();
    expect(ids, unorderedEquals(['local', 'alternative', 'own']));
    expect(ids.last, 'own');
    expect(ScanGalleryRepository.countScansForWork(db, here), 3);
    lib.mediaVariants.softDelete(
      const VariantId.trusted('local'),
      deletedAtMs: 45,
    );
    verify(['alternative', 'own', 'a']);
  });
}
