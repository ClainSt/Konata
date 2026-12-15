import 'dart:io';

import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

KonataSqliteEngine _memory() =>
    KonataSqliteEngine.openInMemory(databaseName: 'test', migrations: const []);

void main() {
  test('写事务只能核对先前的快照，事务内写入后不能沿用旧快照', () async {
    final db = _memory();
    final other = _memory();
    addTearDown(db.close);
    addTearDown(other.close);
    db.execute('CREATE TABLE items(id INTEGER PRIMARY KEY)');
    final initial = db.readSnapshotToken!;
    expect(db.matchesSnapshotBeforeWrite(initial), isFalse);
    db.runTransaction((tx) {
      expect(db.readSnapshotToken, isNull);
      expect(db.matchesSnapshotBeforeWrite(initial), isTrue);
      expect(db.matchesSnapshotBeforeWrite(other.readSnapshotToken!), isFalse);
      tx.execute('INSERT INTO items VALUES(1)');
      expect(db.matchesSnapshotBeforeWrite(initial), isFalse);
    });
    db.runTransaction((tx) {
      expect(db.matchesSnapshotBeforeWrite(initial), isFalse);
      expect(db.readSnapshotToken, isNull);
    });
  });

  test('同一连接只读时可复用，未登记的写入与主库和临时表结构变化均可识别', () async {
    final db = _memory();
    final other = _memory();
    addTearDown(other.close);
    addTearDown(db.close);
    final initial = db.readSnapshotToken;
    expect(initial, isNotNull);
    expect(other.readSnapshotToken, isNot(initial));
    db.execute('CREATE TABLE items(id INTEGER PRIMARY KEY, title TEXT)');
    final schema = db.readSnapshotToken;
    expect(schema, isNot(initial));
    db.execute("INSERT INTO items VALUES(1,'名称')");
    final inserted = db.readSnapshotToken;
    expect(inserted, isNot(schema));
    expect(db.select('SELECT * FROM items').single['title'], '名称');
    expect(db.readSnapshotToken, inserted);
    db.execute("UPDATE items SET title='已修改' WHERE id=1");
    final updated = db.readSnapshotToken;
    expect(updated, isNot(inserted));
    db.execute('CREATE TEMP TABLE items(id INTEGER)');
    expect(db.readSnapshotToken, isNot(updated));
    db.execute('DROP TABLE temp.items');
    final restored = db.readSnapshotToken;
    db.execute('DELETE FROM items');
    expect(db.readSnapshotToken, isNot(restored));
  });

  test('直接开启的事务与嵌套保存点不产生可复用快照，回滚后只能看到提交值', () async {
    final db = _memory();
    addTearDown(db.close);
    db.execute('CREATE TABLE items(id INTEGER PRIMARY KEY)');
    final before = db.readSnapshotToken;
    db.execute('BEGIN IMMEDIATE');
    try {
      expect(db.readSnapshotToken, isNull);
      db.execute('INSERT INTO items VALUES (1)');
      db.execute('SAVEPOINT nested');
      db.execute('INSERT INTO items VALUES (2)');
      expect(db.readSnapshotToken, isNull);
      db.execute('ROLLBACK TO nested');
      db.execute('RELEASE nested');
      expect(db.readSnapshotToken, isNull);
    } finally {
      db.execute('ROLLBACK');
    }
    expect(db.select('SELECT * FROM items'), isEmpty);
    final rolledBack = db.readSnapshotToken;
    expect(rolledBack, isNotNull);
    expect(rolledBack, isNot(before));
    db.runTransaction((tx) {
      expect(db.readSnapshotToken, isNull);
      db.runTransaction((inner) {
        inner.execute('INSERT INTO items VALUES (3)');
        expect(db.readSnapshotToken, isNull);
      });
      expect(db.readSnapshotToken, isNull);
    });
    expect(db.readSnapshotToken, isNot(rolledBack));
    expect(db.select('SELECT * FROM items').single['id'], 3);
  });

  test('同一文件的其他连接和后台事务提交均使旧快照失效', () async {
    final base = Directory('.dart_tool/konata_read_snapshot').absolute
      ..createSync(recursive: true);
    final root = base.createTempSync('case_');
    KonataSqliteEngine open() => KonataSqliteEngine.openFile(
      databaseName: 'fixture',
      filePath: '${root.path}/test.db',
      migrations: const [],
    );
    final first = open();
    final second = open();
    try {
      first.execute('CREATE TABLE items(id INTEGER PRIMARY KEY)');
      final token = first.readSnapshotToken;
      second.execute('BEGIN IMMEDIATE');
      second.execute('INSERT INTO items VALUES (1)');
      expect(first.readSnapshotToken, token);
      second.execute('COMMIT');
      final changed = first.readSnapshotToken;
      expect(changed, isNotNull);
      expect(changed, isNot(token));
      final pending = first.runWriteBatchInIsolate<void>(
        affectedTables: const {'items'},
        action: (db) => db.execute('INSERT INTO items VALUES (2)'),
      );
      expect(first.readSnapshotToken, isNull);
      await pending;
      expect(first.readSnapshotToken, isNotNull);
      expect(first.readSnapshotToken, isNot(changed));
      expect(first.select('SELECT * FROM items ORDER BY id').rows, [
        [1],
        [2],
      ]);
    } finally {
      await second.close();
      await first.close();
      root.deleteSync(recursive: true);
    }
  });
}
