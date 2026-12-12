import 'dart:io';

import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  test('同一批恢复中混合增改删，逐行核对空值、二进制、墓碑与提交后独立重开', () async {
    const total = 1000;
    final base = Directory('.dart_tool/konata_dual_wal_tests').absolute
      ..createSync(recursive: true);
    final samples = <int>[];
    for (var i = 0; i <= 5; i++) {
      final root = base.createTempSync('mixed_');
      final paths = PortableStorageRootService(overrideRootPath: root.path);
      var bundle = await KonataDatabaseBundle.openFromStorageRoot(paths);
      try {
        // 用不同的旧值与目标值检查语句复用后是否残留上一行的参数、结果或二进制内容。
        const insert = '''
WITH RECURSIVE series(n) AS (
  SELECT 1 UNION ALL SELECT n+1 FROM series WHERE n < ?
)
INSERT INTO playback_records(id,work_id,episode_id,variant_id,episode_number,
  canonical_key,episode_title,played_at_ms,position_seconds,updated_at_ms,deleted_at_ms)
SELECT ?||n, 'w', 'e'||n, 'v'||n, n, 'key'||n, '分集'||n, n+10, n, n+20,
  CASE WHEN n%13=0 THEN 50 ELSE NULL END FROM series;
''';
        final user = bundle.userState.engine;
        user.runTransaction((tx) {
          tx.execute(insert, [total, 'update']);
          tx.execute(insert, [total, 'remove']);
          tx.execute("INSERT INTO sync_meta VALUES ('probe', X'010203', 12);");
        });
        final watch = Stopwatch()..start();
        bundle.runRecoverableWrite((libTx, tx) {
          libTx.execute("INSERT INTO works(id,title) VALUES ('w','新标题')", [], {
            'works',
          });
          const tables = {'playback_records'};
          tx.execute(
            "DELETE FROM playback_records WHERE id LIKE 'remove%'",
            [],
            tables,
          );
          tx.execute(
            'UPDATE playback_records SET position_seconds=position_seconds+7, '
            'episode_number=NULL, canonical_key=NULL, deleted_at_ms=NULL',
            [],
            tables,
          );
          tx.execute(insert, [total, 'add'], tables);
          tx.execute(
            "UPDATE sync_meta SET meta_value=X'0009A2FF' WHERE meta_key='probe'",
            [],
            {'sync_meta'},
          );
          tx.execute(
            "INSERT INTO sync_meta VALUES ('other', X'FF00', 45)",
            [],
            {'sync_meta'},
          );
        });
        watch.stop();
        if (i > 0) samples.add(watch.elapsedMicroseconds);
        await bundle.close();
        bundle = await KonataDatabaseBundle.openFromStorageRoot(paths);
        expect(bundle.isCacheOpen, isFalse);
        expect(
          bundle.library.engine.select('SELECT * FROM konata_pair_decision'),
          isEmpty,
        );
        expect(
          bundle.library.engine
              .select('SELECT title FROM works')
              .single['title'],
          '新标题',
        );
        final rows = bundle.userState.engine.select(
          'SELECT id,episode_id,variant_id,episode_number,canonical_key,episode_title,'
          'position_seconds,deleted_at_ms FROM playback_records',
        );
        expect(rows, hasLength(2 * total));
        final records = {for (final row in rows.rows) row[0]: row};
        for (var n = 1; n <= total; n++) {
          expect(records['add$n'], [
            'add$n',
            'e$n',
            'v$n',
            n,
            'key$n',
            '分集$n',
            n,
            n % 13 == 0 ? 50 : null,
          ]);
          expect(records['update$n'], [
            'update$n',
            'e$n',
            'v$n',
            null,
            null,
            '分集$n',
            n + 7,
            null,
          ]);
        }
        expect(
          bundle.userState.engine
              .select(
                'SELECT meta_key,hex(meta_value),updated_at_ms FROM sync_meta ORDER BY meta_key',
              )
              .rows,
          [
            ['other', 'FF00', 45],
            ['probe', '0009A2FF', 12],
          ],
        );
      } finally {
        await bundle.close();
        root.deleteSync(recursive: true);
      }
    }
    stdout.writeln('磁盘库混合增改删各千条双库提交耗时（微秒）$samples');
  });
}
