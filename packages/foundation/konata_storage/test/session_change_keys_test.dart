import 'dart:convert';
import 'dart:typed_data';

import 'package:konata_storage/src/engine/session_change_keys.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  test('读取真实会话的混合净变更，跳过未改列、长字段、空值与二进制数据', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute(
      'CREATE TABLE a(n INTEGER,k TEXT NOT NULL PRIMARY KEY,s TEXT,r REAL,b BLOB);',
    );
    db.execute('CREATE TABLE b(k TEXT NOT NULL PRIMARY KEY,v TEXT);');
    db.execute(
      "INSERT INTO a VALUES(2,'删除',NULL,3.25,X'010203'),(4,'更新','原值',1.5,NULL);",
    );
    db.execute("INSERT INTO b VALUES('旧键','旧值');");
    final session = Session(db)..attach();
    addTearDown(session.delete);
    final key = '分组🙂' * 2400;
    db.execute('INSERT INTO a VALUES (?,?,?,?,?)', [
      -50,
      key,
      '多字节' * 4000,
      4.5,
      Uint8List(20000),
    ]);
    db.execute("UPDATE a SET n=10, s=NULL WHERE k='更新';");
    db.execute("DELETE FROM a WHERE k='删除';");
    db.execute("INSERT INTO b VALUES('短暂','不应提交');");
    db.execute("DELETE FROM b WHERE k='短暂';");
    db.execute("UPDATE b SET k='新键' WHERE k='旧键';");
    session.isIndirect = true;
    db.execute("INSERT INTO b VALUES('更新','另一张表');");
    final data = session.changeset().bytes;
    final keys = SessionChangeKeys.read(data, const {
      'a': (columns: 5, primary: 1),
      'b': (columns: 2, primary: 0),
    });
    expect(keys, {
      (table: 'a', key: key),
      (table: 'a', key: '更新'),
      (table: 'a', key: '删除'),
      (table: 'b', key: '旧键'),
      (table: 'b', key: '新键'),
      (table: 'b', key: '更新'),
    });
  });

  test('空变化集无主键，截断、越界、未知表、错误主键与重复记录均拒绝', () {
    const tables = {'a': (columns: 2, primary: 0)};
    const header = [0x54, 2, 1, 0, 97, 0];
    const insert = [0x12, 0, 3, 1, 107, 5];
    Set<({String table, String key})> read(List<int> data) =>
        SessionChangeKeys.read(Uint8List.fromList(data), tables);
    expect(read([]), isEmpty);
    expect(read([...header, ...insert]), {(table: 'a', key: 'k')});
    for (final data in <List<int>>[
      [0x50, 2, 1, 0, 97, 0, ...insert],
      [0x54, 0x80],
      [0x54, 0x80, 0x80, 0x80, 0x80, 0x80, 0],
      [0x54, 2, 1, 0, 97],
      [0x54, 2, 1, 0, 98, 0, ...insert],
      [0x54, 2, 0, 1, 97, 0, ...insert],
      [0x54, 1, 1, 97, 0, ...insert],
      [...header, 0xff, 0],
      [...header, 0x12, 2],
      [...header, 0x12, 0, 4, 1, 107, 5],
      [...header, 0x12, 0, 3, 127, 107, 5],
      [...header, 0x12, 0, 3, 1, 107, 0],
      [...header, 0x12, 0, 3, 1, 107, 6],
      [...header, 0x17, 0, 3, 1, 107, 1, 0, 0],
      [...header, 0x17, 0, 3, 1, 107, 5, 0, 3, 2, 107],
      [...header, ...insert, ...insert],
      for (var i = 1; i < insert.length; i++) [...header, ...insert.take(i)],
    ]) {
      expect(() => read(data), throwsStateError, reason: '错误数据 $data');
    }
    expect(
      () => read([...header, 0x12, 0, 3, 1, 0xff, 5]),
      throwsFormatException,
    );
    final text = utf8.encode('长' * 50);
    expect(
      read([...header, 0x12, 0, 3, 0x81, 22, ...text, 5]).single.key,
      '长' * 50,
    );
  });
}
