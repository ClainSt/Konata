import 'dart:async';
import 'dart:io';

import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('KonataSqliteEngine 核心能力', () {
    test('复用查询重新绑定参数，遵循事务可见性、回滚和连接生命周期', () async {
      final db = LibraryDatabase.openInMemory();
      final engine = db.engine;
      addTearDown(db.close);
      engine.execute('CREATE TABLE sample(id TEXT PRIMARY KEY, value TEXT);');
      engine.execute("INSERT INTO sample VALUES ('a','甲'),('b','乙');");
      const sql = 'SELECT value FROM sample WHERE id = ?';
      String read(String id) => engine.selectRepeated(sql, [id]).single['value'] as String;
      final original = engine.selectRepeated(sql, ['a']);
      expect(read('b'), '乙');
      expect(original.single['value'], '甲');
      expect(
        () => engine.runTransaction<void>((tx) {
          tx.execute("UPDATE sample SET value = '临时' WHERE id = 'a'");
          expect(read('a'), '临时');
          throw StateError('回滚测试');
        }),
        throwsStateError,
      );
      expect(read('a'), '甲');
      engine.execute("UPDATE sample SET value = '已更新' WHERE id = 'a'");
      expect(read('a'), '已更新');
      expect(original.single['value'], '甲');
      expect(() => engine.selectRepeated(sql, []), throwsArgumentError);
      expect(() => engine.selectRepeated('DELETE FROM sample'), throwsArgumentError);
      expect(() => engine.selectRepeated('SELECT 1; DELETE FROM sample'), throwsArgumentError);
      for (var i = 0; i < 20; i++) {
        expect(engine.selectRepeated('SELECT $i AS n').single['n'], i);
      }
      expect(read('b'), '乙');
      await db.close();
      expect(() => read('a'), throwsStateError);
    });

    test('文件库后台聚合使用只读连接，事务读取自己的修改，退出等待查询释放文件', () async {
      final temp = await Directory.systemTemp.createTemp('konata_stats_');
      addTearDown(() => temp.delete(recursive: true));
      final engine = KonataSqliteEngine.openFile(
        filePath: p.join(temp.path, 'stats.db'),
        databaseName: 'stats',
        migrations: const [],
      );
      addTearDown(engine.close);
      engine.execute('CREATE TABLE sample (n INTEGER); INSERT INTO sample VALUES (10),(20);');
      const sql = 'SELECT SUM(n) AS total, (SELECT query_only FROM pragma_query_only) AS ro FROM sample WHERE n >= ?';
      final before = engine.readSnapshotToken;
      expect((await engine.selectInBackground(sql, [15])).single, {'total': 20, 'ro': 1});
      expect(engine.readSnapshotToken, before);
      engine.execute('BEGIN; INSERT INTO sample VALUES (30);');
      try {
        expect((await engine.selectInBackground(sql, [10])).single, {'total': 60, 'ro': 0});
      } finally {
        engine.execute('ROLLBACK');
      }
      await expectLater(engine.selectInBackground('SELECT 1; DELETE FROM sample'), throwsArgumentError);
      await expectLater(engine.selectInBackground('DELETE FROM sample'), throwsArgumentError);
      await expectLater(engine.selectInBackground(sql), throwsArgumentError);
      final pending = engine.selectInBackground(sql, [10]);
      await engine.close();
      expect((await pending).single, {'total': 30, 'ro': 1});
      await expectLater(engine.selectInBackground(sql, [10]), throwsStateError);
    });

    test('后台查询在内存库中读取同一连接', () async {
      final engine = KonataSqliteEngine.openInMemory(databaseName: 'memory', migrations: const []);
      addTearDown(engine.close);
      engine.execute('CREATE TABLE local (n INTEGER); INSERT INTO local VALUES (12);');
      expect((await engine.selectInBackground('SELECT n FROM local')).single['n'], 12);
    });

    test('独立 PRAGMA user_version 多步迁移与外键/超时配置生效', () async {
      final engine = KonataSqliteEngine.openInMemory(
        databaseName: 'test_engine',
        migrations: <SqliteMigration>[
          SqliteMigration(
            targetVersion: 1,
            migrate: (db) {
              db.execute('CREATE TABLE parents (id TEXT PRIMARY KEY, name TEXT NOT NULL);');
            },
          ),
          SqliteMigration(
            targetVersion: 2,
            migrate: (db) {
              db.execute(
                'CREATE TABLE children ('
                'id TEXT PRIMARY KEY, '
                'parent_id TEXT NOT NULL REFERENCES parents(id) ON DELETE CASCADE'
                ');',
              );
            },
          ),
        ],
      );
      addTearDown(engine.close);

      expect(engine.userVersion, 2);
      expect(engine.select('PRAGMA foreign_keys;').first.columnAt(0), 1);
      expect(engine.select('PRAGMA busy_timeout;').first.columnAt(0), 5000);

      // 外键开启后插入悬空子记录应被 SQLite 拦截。
      expect(
        () => engine.execute('INSERT INTO children (id, parent_id) VALUES (?, ?);', <Object?>['c1', 'missing_parent']),
        throwsA(isA<Object>()),
      );
    });

    test('watchQuery 响应式触发且事务回滚绝不广播伪变更', () async {
      final engine = KonataSqliteEngine.openInMemory(
        databaseName: 'test_watch',
        migrations: <SqliteMigration>[
          SqliteMigration(
            targetVersion: 1,
            migrate: (db) {
              db.execute('CREATE TABLE items (id TEXT PRIMARY KEY, title TEXT NOT NULL);');
              db.execute('CREATE TABLE other (id TEXT PRIMARY KEY);');
            },
          ),
        ],
      );
      addTearDown(engine.close);

      final snapshots = <List<String>>[];
      final sub = engine
          .watchQuery<List<String>>(
            tables: const <String>{'items'},
            query: (db) => <String>[
              for (final row in db.select('SELECT title FROM items ORDER BY id ASC;')) row['title'] as String,
            ],
          )
          .listen(snapshots.add);
      addTearDown(sub.cancel);

      await Future<void>.delayed(Duration.zero);
      expect(snapshots, equals(<List<String>>[<String>[]]));

      // 写入无关表不得误触发 items 订阅。
      engine.runTransaction((tx) {
        tx.execute('INSERT INTO other (id) VALUES (?);', <Object?>['o1'], const <String>{'other'});
      });
      await Future<void>.delayed(Duration.zero);
      expect(snapshots, hasLength(1));

      // 事务中途抛异常回滚：数据库无残留且绝不广播 TableChangeBus。
      expect(
        () => engine.runTransaction((tx) {
          tx.execute('INSERT INTO items (id, title) VALUES (?, ?);', <Object?>['1', '回滚条目'], const <String>{'items'});
          throw StateError('模拟事务异常');
        }),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      expect(snapshots, hasLength(1));
      expect(engine.select('SELECT COUNT(*) FROM items;').first.columnAt(0), 0);

      // 正常提交后应精确触发一次新快照。
      engine.runTransaction((tx) {
        tx.execute('INSERT INTO items (id, title) VALUES (?, ?);', <Object?>['1', '轻音少女'], const <String>{'items'});
      });
      await Future<void>.delayed(Duration.zero);
      expect(snapshots, hasLength(2));
      expect(snapshots.last, equals(<String>['轻音少女']));
    });

    test('延迟外键导致提交失败后仍可正确回滚及重试事务', () async {
      final engine = KonataSqliteEngine.openInMemory(
        databaseName: 'test_commit_failure',
        migrations: [
          SqliteMigration(
            targetVersion: 1,
            migrate: (db) {
              db.execute('CREATE TABLE parent (id INTEGER PRIMARY KEY);');
              db.execute(
                'CREATE TABLE child (id INTEGER PRIMARY KEY, '
                'parent_id INTEGER REFERENCES parent(id) '
                'DEFERRABLE INITIALLY DEFERRED);',
              );
            },
          ),
        ],
      );
      addTearDown(engine.close);
      final events = <Set<String>>[];
      final subscription = engine.changeBus.stream.listen(events.add);
      addTearDown(subscription.cancel);

      expect(
        () => engine.runTransaction((tx) {
          tx.execute('INSERT INTO child VALUES (1, 9);', [], {'child'});
        }),
        throwsA(isA<Object>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(engine.select('SELECT * FROM child;'), isEmpty);
      expect(events, isEmpty);

      expect(
        () => engine.runTransaction((tx) {
          tx.execute('INSERT INTO parent VALUES (9);', [], {'parent'});
          throw StateError('模拟重试过程失败');
        }),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      expect(engine.select('SELECT * FROM parent;'), isEmpty);
      expect(events, isEmpty);

      engine.runTransaction((tx) {
        tx.execute('INSERT INTO parent VALUES (9);', [], {'parent'});
        tx.execute('INSERT INTO child VALUES (1, 9);', [], {'child'});
      });
      await Future<void>.delayed(Duration.zero);
      expect(engine.select('SELECT * FROM child;'), hasLength(1));
      expect(
        events,
        equals([
          {'parent', 'child'},
        ]),
      );
    });

    test('保存点回滚不将引擎直接写入的表名泄漏至外层提交', () async {
      final engine = KonataSqliteEngine.openInMemory(
        databaseName: 'test_savepoint',
        migrations: [
          SqliteMigration(
            targetVersion: 1,
            migrate: (db) {
              db.execute('CREATE TABLE outer_items (id INTEGER PRIMARY KEY);');
              db.execute('CREATE TABLE inner_items (id INTEGER PRIMARY KEY);');
            },
          ),
        ],
      );
      addTearDown(engine.close);
      final events = <Set<String>>[];
      final subscription = engine.changeBus.stream.listen(events.add);
      addTearDown(subscription.cancel);

      engine.runTransaction((outer) {
        outer.execute('INSERT INTO outer_items VALUES (1);', [], {'outer_items'});
        expect(
          () => engine.runTransaction((inner) {
            engine.execute('INSERT INTO inner_items VALUES (1);', [], {'inner_items'});
            throw StateError('模拟保存点回滚');
          }),
          throwsStateError,
        );
      });
      await Future<void>.delayed(Duration.zero);
      expect(engine.select('SELECT * FROM inner_items;'), isEmpty);
      expect(engine.select('SELECT * FROM outer_items;'), hasLength(1));
      expect(
        events,
        equals([
          {'outer_items'},
        ]),
      );

      engine.runTransaction((outer) {
        engine.runTransaction((inner) {
          engine.execute('INSERT INTO inner_items VALUES (2);', [], {'inner_items'});
        });
      });
      await Future<void>.delayed(Duration.zero);
      expect(
        events,
        equals([
          {'outer_items'},
          {'inner_items'},
        ]),
      );
    });

    test('文件库启用 WAL 且后台 Isolate 批量写入后主线程 watchQuery 自动刷新', () async {
      final tempDir = await Directory.systemTemp.createTemp('konata_eng_');
      addTearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      final dbPath = p.join(tempDir.path, 'batch.db');
      final engine = KonataSqliteEngine.openFile(
        filePath: dbPath,
        databaseName: 'batch_test',
        migrations: <SqliteMigration>[
          SqliteMigration(
            targetVersion: 1,
            migrate: (db) {
              db.execute('CREATE TABLE entries (id INTEGER PRIMARY KEY);');
            },
          ),
        ],
      );
      addTearDown(engine.close);

      final journalMode = (engine.select('PRAGMA journal_mode;').first.columnAt(0) as String).toLowerCase();
      expect(journalMode, 'wal');

      final counts = <int>[];
      final sub = engine
          .watchQuery<int>(
            tables: const <String>{'entries'},
            query: (db) => db.select('SELECT COUNT(*) FROM entries;').first.columnAt(0) as int,
          )
          .listen(counts.add);
      addTearDown(sub.cancel);

      await Future<void>.delayed(Duration.zero);
      expect(counts, equals(<int>[0]));

      final inserted = await engine.runWriteBatchInIsolate<int>(
        affectedTables: const <String>{'entries'},
        action: (bgDb) {
          final stmt = bgDb.prepare('INSERT INTO entries (id) VALUES (?);');
          try {
            for (var i = 1; i <= 25; i++) {
              stmt.execute(<Object?>[i]);
            }
          } finally {
            stmt.close();
          }
          return 25;
        },
      );

      await Future<void>.delayed(Duration.zero);
      expect(inserted, 25);
      expect(counts, equals(<int>[0, 25]));
    });
  });
}
