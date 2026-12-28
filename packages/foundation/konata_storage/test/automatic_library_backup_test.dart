import 'dart:io';

import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  test('已配置但尚未扫描时，主动移除媒体源前也能保护配置，损坏的副本不复用', () async {
    final tmp = await Directory.current.createTemp('.backup-');
    addTearDown(() => tmp.delete(recursive: true));
    final databases = await KonataDatabaseBundle.openFromStorageRoot(
      PortableStorageRootService(overrideRootPath: tmp.path),
    );
    addTearDown(databases.close);
    databases.library.engine.execute(
      "INSERT INTO media_sources(id,kind,label,location) VALUES('s','local','本地','D:/动画')",
    );
    expect(await AutomaticLibraryBackup.ensure(databases), isNull);
    final first = await AutomaticLibraryBackup.ensure(databases, force: true);
    expect(first, isNotNull);
    final saved = sqlite3.open(p.join(first!, 'library.db'), mode: OpenMode.readOnly);
    try {
      expect(saved.select('SELECT location FROM media_sources').single['location'], 'D:/动画');
    } finally {
      saved.close();
    }
    databases.library.engine.execute("INSERT INTO works(id,title) VALUES('w','动画')");
    final damaged = File(p.join(first, 'library.db'));
    await damaged.writeAsString('模拟副本损坏', flush: true);
    final fresh = await AutomaticLibraryBackup.ensure(databases);
    expect(fresh, isNotNull);
    expect(fresh, isNot(first));
    expect(await damaged.readAsString(), '模拟副本损坏');
    final verified = sqlite3.open(p.join(fresh!, 'library.db'), mode: OpenMode.readOnly);
    try {
      expect(verified.select('SELECT title FROM works').single['title'], '动画');
    } finally {
      verified.close();
    }
  });

  test('空库跳过，有进度后并发请求合并，恢复可读，最多轮换三份且不动陌生文件', () async {
    final tmp = await Directory.current.createTemp('.backup-');
    addTearDown(() => tmp.delete(recursive: true));
    final storage = PortableStorageRootService(overrideRootPath: tmp.path);
    final databases = await KonataDatabaseBundle.openFromStorageRoot(storage);
    addTearDown(databases.close);
    expect(await AutomaticLibraryBackup.ensure(databases), isNull);
    final db = sqlite3.open(databases.userState.engine.filePath!);
    addTearDown(db.close);
    db.execute(
      "INSERT INTO playback_records(id,work_id,episode_id,variant_id,position_seconds) VALUES('p','w','e','v',234)",
    );
    final lib = sqlite3.open(databases.library.engine.filePath!);
    addTearDown(lib.close);
    lib.execute("INSERT INTO works(id,title) VALUES('w','动画')");
    final together = await Future.wait([
      AutomaticLibraryBackup.ensure(databases),
      AutomaticLibraryBackup.ensure(databases),
    ]);
    final first = together.first!;
    expect(together.last, first);
    expect(await AutomaticLibraryBackup.ensure(databases), first);
    final recovered = sqlite3.open(p.join(first, 'user_state.db'), mode: OpenMode.readOnly);
    expect(recovered.select('SELECT position_seconds FROM playback_records').single['position_seconds'], 234);
    recovered.close();
    final extra = File(p.join(first, 'keep.txt'))..writeAsStringSync('保留');
    for (var i = 0; i < 4; i++) {
      await AutomaticLibraryBackup.ensure(databases, force: true);
    }
    final copies = Directory(first).parent.listSync().whereType<Directory>().toList();
    expect(copies, hasLength(4));
    expect(extra.readAsStringSync(), '保留');
    db.execute('UPDATE playback_records SET position_seconds=678');
    lib.execute("INSERT INTO konata_pair_decision VALUES(1,'test',1,'',x'')");
    await expectLater(AutomaticLibraryBackup.ensure(databases, force: true), throwsStateError);
    expect(Directory(first).parent.listSync(), hasLength(4));
  });
}
