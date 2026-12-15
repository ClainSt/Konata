import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  const current = WorkId.trusted('here');
  const other = WorkId.trusted('other');
  const series = SeriesGroupId.trusted('series');
  late KonataDatabaseBundle db;
  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    db.library.seriesGroups.upsert(
      const SeriesGroupRecord(id: series, title: '同系列'),
    );
    for (final owner in [current, other]) {
      db.library.works.upsert(
        WorkRecord(
          id: owner,
          title: owner.value,
          seriesId: series,
          seriesOrder: owner == current ? 1 : 2,
        ),
      );
    }
  });

  void addSource(String id, MediaSourceKind kind, String location) {
    db.library.mediaSources.upsert(
      MediaSourceRecord(
        id: SourceId.trusted(id),
        kind: kind,
        label: id,
        location: location,
      ),
    );
  }

  void add(String id, String src, WorkId work, String path, {String? remote}) {
    db.library.mediaVariants.upsert(
      MediaVariantRecord(
        id: VariantId.trusted(id),
        workId: work,
        sourceId: SourceId.trusted(src),
        relativePath: path,
        fileName: path.split('/').last,
        remoteFileId: remote,
        fileSize: 517,
        assetKind: AssetKind.scanGallery,
        assetScope: SupplementaryAssetScope.seriesShared,
      ),
    );
  }

  for (final (kind, location, fold) in [
    (MediaSourceKind.webdav, 'https://example.invalid/media/', false),
    (MediaSourceKind.cloudDrive, 'drive://fixture', false),
    (MediaSourceKind.local, 'content://tree/media', false),
    (MediaSourceKind.local, '/storage/media', false),
    (MediaSourceKind.local, 'D:/Media', true),
    (MediaSourceKind.local, '//server/folder', true),
    (MediaSourceKind.smb, 'smb://server/folder', true),
  ]) {
    test('自身和共享的扫图路径按实际媒体源去重 $location', () {
      addSource('test', kind, location);
      add('a', 'test', current, 'Book/Scan.JPG');
      add('b', 'test', other, 'Book/scan.jpg');
      add('c', 'test', other, 'Book/Scan.JPG');
      final result = ScanGalleryRepository.loadWorkDataset(db, current);
      expect(
        result.scanVariants.map((v) => v.id),
        unorderedEquals(['a', if (!fold) 'b']),
      );
      expect(
        ScanGalleryRepository.countScansForWork(db, current),
        fold ? 1 : 2,
      );
      expect(ScanGalleryRepository.hasScansForWork(db, current), isTrue);
    });
  }
  test('来源标识和文件名内的分隔符不能串在一起去重', () {
    addSource('drive::a', MediaSourceKind.cloudDrive, 'drive://fixture1');
    addSource('drive', MediaSourceKind.cloudDrive, 'drive://fixture2');
    add('a', 'drive::a', current, 'book.jpg');
    add('b', 'drive', other, 'a::book.jpg');
    expect(ScanGalleryRepository.countScansForWork(db, current), 2);
    expect(
      ScanGalleryRepository.loadWorkDataset(db, current).scanVariants,
      hasLength(2),
    );
  });
  test('保留云盘扫图的稳定远程文件编号', () {
    addSource('drive', MediaSourceKind.cloudDrive, 'drive://fixture');
    add('a', 'drive', current, 'book.jpg', remote: 'remote-file');
    final result = ScanGalleryRepository.loadWorkDataset(db, current);
    expect(result.scanVariants.single.remoteFileId, 'remote-file');
  });
}
