import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  test('大小媒体源待复核聚合保留文件归属、入库顺序、人工锁与徽标状态', () {
    final (:bundle, :repository) = openTestScrapeDatabase();
    final db = bundle.library.engine;
    db.execute('''
INSERT INTO media_sources(id, kind, label, location) VALUES
  ('a', 'local', '本源', 'D:/A'), ('b', 'local', '其他源', 'D:/B');
''');
    db.execute('''
INSERT INTO works(id, title, scrape_status, updated_at_ms, is_manual_locked, deleted_at_ms) VALUES
  ('review', '待复核', 'needsReview', 1, 0, NULL),
  ('art', '仅素材', 'needsReview', 1, 1, NULL),
  ('gone', '已删除', 'needsReview', 1, 0, 1),
  ('unknown', '未匹配', 'unmatched', 2, 0, NULL),
  ('other', '视频在另一源', 'unmatched', 2, 0, NULL),
  ('locked', '手动锁定', 'unmatched', 2, 1, NULL),
  ('done', '已匹配', 'matched', 3, 0, NULL);
''');
    db.execute('''
INSERT INTO media_variants(id, work_id, source_id, relative_path, file_name, asset_kind, deleted_at_ms) VALUES
  ('1', 'review', 'b', '别处.mkv', '别处.mkv', 'video', NULL),
  ('2', 'review', 'a', '删除.mkv', '删除.mkv', 'video', 1),
  ('3', 'review', 'a', 'z.jpg', 'z.jpg', 'scanGallery', NULL),
  ('4', 'review', 'a', 'a.mkv', 'a.mkv', 'video', NULL),
  ('5', 'art', 'a', 'cd.flac', 'cd.flac', 'cdAlbum', NULL),
  ('6', 'gone', 'a', '删除.mkv', '删除.mkv', 'video', NULL),
  ('7', 'unknown', 'a', 'bg.jpg', 'bg.jpg', 'scanGallery', NULL),
  ('8', 'unknown', 'a', 'ep.mkv', 'ep.mkv', 'video', NULL),
  ('9', 'other', 'a', 'cd.flac', 'cd.flac', 'cdAlbum', NULL),
  ('10', 'other', 'b', 'ep.mkv', 'ep.mkv', 'video', NULL),
  ('11', 'locked', 'a', 'ep.mkv', 'ep.mkv', 'video', NULL);
''');
    bundle.cache.artworkNegativeCache.upsert(
      const ArtworkNegativeCacheRecord(
        workId: WorkId.trusted('review'),
        slot: ArtworkSlot.logo,
        negativeUntilMs: 12345,
        probedSourceMask: 3,
        updatedAtMs: 1,
      ),
    );

    void checkReview() {
      final review = repository.getPendingReviewForSource('a');
      expect(review.map((r) => r.work.id), ['art', 'review']);
      expect(review.last.work.logoNegativeMask, 3);
      expect(review.last.work.logoNegativeUntil?.millisecondsSinceEpoch, 12345);
      final all = repository.getPendingReviewForSource('a', includeUnmatched: true);
      expect(all.map((r) => (r.work.id, r.variantCount, r.sampleRelativePath)), [
        ('unknown', 2, 'bg.jpg'),
        ('art', 1, 'cd.flac'),
        ('review', 2, 'z.jpg'),
      ]);
      expect(repository.getPendingReviewForSource('b').single.sampleRelativePath, '别处.mkv');
      expect(repository.getPendingReviewForSource('missing'), isEmpty);
    }

    checkReview();
    // 同一来源增加足量已匹配文件，切换读取路径后结果应完全一致。
    db.execute('''
WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i + 1 FROM ids WHERE i < 4096)
INSERT INTO media_variants(id, work_id, source_id, relative_path, file_name)
SELECT 'f' || i, 'done', 'a', i || '.mkv', i || '.mkv' FROM ids;
''');
    checkReview();
  });
}
