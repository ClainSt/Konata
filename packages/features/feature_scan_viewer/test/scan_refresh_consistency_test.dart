import 'dart:async';
import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  const id = WorkId.trusted('album');
  const other = WorkId.trusted('other');
  const source = SourceId.trusted('src');
  late KonataDatabaseBundle db;
  late ScanGalleryController gallery;
  late ScanThumbnailScheduler scheduler;
  late Directory root;
  late int notices;
  void setTitle(String title, {WorkId work = id}) {
    db.library.works.upsert(WorkRecord(id: work, title: title));
  }

  MediaVariantRecord scan(int index, {WorkId work = id}) => MediaVariantRecord(
    id: VariantId.trusted('${work.value}-$index'),
    workId: work,
    sourceId: source,
    relativePath: 'Book/Scans/Vol.${index % 2 + 1}/$index.jpg',
    fileName: '$index.jpg',
    assetKind: AssetKind.scanGallery,
    fileSize: 1024,
  );
  Future<void> settle() async {
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() async {
    db = KonataDatabaseBundle.openInMemory();
    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: source,
        label: '测试',
        kind: MediaSourceKind.webdav,
        location: 'https://example.invalid/',
      ),
    );
    root = await Directory.systemTemp.createTemp('gallery_isolation_');
    scheduler = ScanThumbnailScheduler(
      photosStorage: PhotosStorage(overrideRoot: root),
    );
    gallery = ScanGalleryController(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      scheduler: scheduler,
    );
    setTitle('最初');
    setTitle('另一本', work: other);
    db.library.mediaVariants.upsert(scan(1));
    db.library.mediaVariants.upsert(scan(2));
    await gallery.loadWork(id, prewarmAspectRatios: false);
    await settle();
    notices = 0;
    gallery.addListener(() {
      notices++;
    });
  });
  tearDown(() async {
    gallery.dispose();
    scheduler.dispose();
    await db.close();
    await root.delete(recursive: true);
  });

  test('连续入库只对同一稳定快照重读一次，并合并多个表的最终值', () async {
    for (var i = 0; i < 17; i++) {
      setTitle('标题$i');
      db.library.mediaVariants.upsert(scan(i + 3));
    }
    await settle();
    expect(notices, 1);
    expect(gallery.state.workTitle, '标题16');
    expect(gallery.state.allScans, hasLength(19));
    setTitle('另一次');
    await settle();
    expect(notices, 2);
    expect(gallery.state.workTitle, '另一次');
  });
  test('从画廊一切换到画廊二，不能把前一部的图片当作新作品发布', () async {
    db.library.mediaVariants.upsert(scan(3, work: other));
    await settle();
    var crossed = false;
    gallery.addListener(() {
      final s = gallery.state;
      if (s.workId == other && s.allScans.any((v) => v.workId == id.value)) {
        crossed = true;
      }
    });
    await gallery.loadWork(other, prewarmAspectRatios: false);
    expect(crossed, isFalse);
    expect(gallery.state.allScans.single.id, 'other-3');
  });
  for (final mode in ['回滚', '提交', '切换到其他作品']) {
    test('画廊查询不读还未提交的文件 $mode', () async {
      final repo = StorageScrapeRepository(db);
      final entered = Completer<void>();
      final finish = Completer<void>();
      final pending = repo.runInTransaction(() async {
        await repo.upsertWork(const Work(id: 'album', title: '事务中'));
        entered.complete();
        await finish.future;
        if (mode != '提交') throw StateError('撤回');
      });
      final finished = mode == '提交'
          ? pending
          : expectLater(pending, throwsStateError);
      await entered.future;
      var released = false;
      final read = gallery.reload(prewarmAspectRatios: false).then((_) {
        released = true;
      });
      await settle();
      final early = released;
      final displayed = gallery.state.workTitle;
      final next = mode == '切换到其他作品'
          ? gallery.loadWork(other, prewarmAspectRatios: false)
          : null;
      finish.complete();
      await finished;
      await read;
      await next;
      await settle();
      expect(early, isFalse);
      expect(displayed, '最初');
      expect(
        gallery.state.workTitle,
        mode == '回滚'
            ? '最初'
            : mode == '提交'
            ? '事务中'
            : '另一本',
      );
    });
  }
  test('在途刷新等待事务结束时，保留用户刚选的分卷', () async {
    final key = gallery.state.scanSummary.chips.first.key;
    db.library.engine.execute('BEGIN');
    final refreshing = gallery.reload(prewarmAspectRatios: false);
    gallery.selectVolume(key);
    db.library.engine.execute('COMMIT');
    await refreshing;
    expect(gallery.state.selectedVolumeKey, key);
    expect(gallery.state.visibleScans, hasLength(1));
  });

  test('写入回滚后只发布稳定画廊，不泄露暂存记录', () async {
    final engine = db.library.engine;
    final seen = <String>[];
    gallery.addListener(() => seen.add(gallery.state.workTitle));
    engine.execute('BEGIN');
    engine.execute(
      'UPDATE works SET title = ? WHERE id = ?',
      ['未提交标题', id.value],
      {'works'},
    );
    engine.execute(
      'DELETE FROM media_variants WHERE id = ?',
      ['album-1'],
      {'media_variants'},
    );
    await settle();
    final early = notices;
    engine.execute('ROLLBACK');
    await settle();
    expect(early, 0);
    expect(seen, isNot(contains('未提交标题')));
    expect(gallery.state.allScans, hasLength(2));
    expect(gallery.state.workTitle, '最初');
    setTitle('新提交');
    await settle();
    expect(gallery.state.workTitle, '新提交');
  });

  test('通知与立即手动重载交错时不重复刷新', () async {
    setTitle('新标题');
    await gallery.reload(prewarmAspectRatios: false);
    await settle();
    expect(gallery.state.workTitle, '新标题');
    expect(notices, 1);
  });
}
