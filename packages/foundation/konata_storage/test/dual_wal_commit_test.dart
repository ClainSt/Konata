import 'dart:io';
import 'dart:isolate';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late PortableStorageRootService paths;
  late KonataDatabaseBundle bundle;
  final libEvents = <Set<String>>[];
  final userEvents = <Set<String>>[];

  Future<KonataDatabaseBundle> open() => KonataDatabaseBundle.openFromStorageRoot(paths);
  String? title(KonataDatabaseBundle db) => db.library.works.findById(const WorkId.trusted('work'))?.title;
  String? value(KonataDatabaseBundle db) => db.userState.syncMeta.get('probe')?.value;

  void write(SqliteTransaction library, SqliteTransaction user) {
    library.execute("UPDATE works SET title='after' WHERE id='work';", const [], {'works'});
    user.execute("UPDATE sync_meta SET meta_value='after' WHERE meta_key='probe';", const [], {'sync_meta'});
  }

  Future<ProcessResult> crash(String mode) async {
    final uri = await Isolate.resolvePackageUri(Uri.parse('package:konata_storage/konata_storage.dart'));
    final package = File.fromUri(uri!).parent.parent;
    return Process.run(Platform.resolvedExecutable, [
      'run',
      'test/dual_wal_crash_worker.dart',
      root.path,
      mode,
    ], workingDirectory: package.path);
  }

  setUp(() async {
    final parent = Directory('.dart_tool/konata_dual_wal_tests').absolute;
    parent.createSync(recursive: true);
    root = parent.createTempSync('case_');
    paths = PortableStorageRootService(overrideRootPath: root.path);
    bundle = await open();
    bundle.library.works.upsert(const WorkRecord(id: WorkId.trusted('work'), title: 'before'));
    bundle.userState.syncMeta.put('probe', 'before', updatedAtMs: 1);
    libEvents.clear();
    userEvents.clear();
  });

  tearDown(() async {
    await bundle.close();
    root.deleteSync(recursive: true);
  });

  void addDesktopPlayer() {
    bundle.userState.engine.execute(ExternalPlayersSchema.createSql);
    bundle.userState.engine.execute(
      "INSERT INTO external_players(id,name,kind,executable_path) VALUES ('one','本机播放器','video','D:/bin/player.exe');",
    );
  }

  test('桌面播放器配置不阻断分集改绑，双库提交也不能改写设备配置', () {
    addDesktopPlayer();
    var reached = false;
    expect(
      () => bundle.runRecoverableWrite((library, user) {
        write(library, user);
        reached = true;
        user.execute("DELETE FROM external_players WHERE id='one';", const [], {ExternalPlayersSchema.table});
      }),
      throwsStateError,
    );
    expect(reached, isTrue);
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    bundle.runRecoverableWrite(write);
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
    expect(bundle.userState.engine.select('SELECT name FROM external_players;').single['name'], '本机播放器');
  });

  test('媒体库提交后异常退出，可重放用户库且不丢失外部播放器', () async {
    addDesktopPlayer();
    await bundle.close();
    final result = await crash('after-library');
    expect(result.exitCode, 82, reason: result.stderr.toString());
    bundle = await open();
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
    expect(bundle.userState.engine.select('SELECT name FROM external_players;').single['name'], '本机播放器');
    expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
  });

  test('存在桌面播放器配置仍拒绝未知表和缺少的必需表', () {
    addDesktopPlayer();
    final user = bundle.userState.engine;
    user.execute('CREATE TABLE unknown_table(id TEXT NOT NULL PRIMARY KEY);');
    expect(() => bundle.runRecoverableWrite(write), throwsStateError);
    user.execute('DROP TABLE unknown_table;');
    user.execute('DROP TABLE tracker_sync_queue;');
    expect(() => bundle.runRecoverableWrite(write), throwsStateError);
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
  });

  test('双库正常提交、嵌套保存点及完整提交后通知', () async {
    final libSub = bundle.library.engine.changeBus.stream.listen((event) {
      expect(title(bundle), 'after');
      expect(value(bundle), 'after');
      libEvents.add(event);
    });
    final userSub = bundle.userState.engine.changeBus.stream.listen((event) {
      expect(title(bundle), 'after');
      expect(value(bundle), 'after');
      userEvents.add(event);
    });
    addTearDown(libSub.cancel);
    addTearDown(userSub.cancel);
    final result = bundle.runRecoverableWrite((library, user) {
      write(library, user);
      try {
        bundle.userState.engine.runTransaction((inner) {
          inner.execute("UPDATE sync_meta SET meta_value='discarded' WHERE meta_key='probe';", const [], {'discarded'});
          throw StateError('回滚嵌套保存点');
        });
      } on StateError {
        expect(user.select("SELECT meta_value FROM sync_meta WHERE meta_key='probe';").single['meta_value'], 'after');
      }
      expect(libEvents, isEmpty);
      expect(userEvents, isEmpty);
      return 42;
    });
    expect(result, 42);
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
    await Future<void>.delayed(Duration.zero);
    expect(libEvents, [
      {'works'},
    ]);
    expect(userEvents, [
      {'sync_meta'},
    ]);
    expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
    expect(bundle.userState.engine.select('SELECT * FROM konata_pair_applied;'), hasLength(1));
    for (final engine in [bundle.library.engine, bundle.userState.engine]) {
      expect(engine.select('PRAGMA journal_mode;').single.columnAt(0), 'wal');
      expect(engine.select('PRAGMA synchronous;').single.columnAt(0), 1);
    }
    expect(bundle.isCacheOpen, isFalse);
  });

  test('回调失败及首次提交约束失败均回滚两库，不产生决策或事件', () async {
    final libSub = bundle.library.engine.changeBus.stream.listen(libEvents.add);
    final userSub = bundle.userState.engine.changeBus.stream.listen(userEvents.add);
    addTearDown(libSub.cancel);
    addTearDown(userSub.cancel);
    expect(
      () => bundle.runRecoverableWrite((library, user) {
        write(library, user);
        throw StateError('业务写入失败');
      }),
      throwsStateError,
    );
    expect(
      () => bundle.runRecoverableWrite((library, user) {
        write(library, user);
        library.execute('PRAGMA defer_foreign_keys=ON;');
        library.execute(
          "INSERT INTO ignored_folders(id, source_id, relative_path) VALUES ('bad','missing','fixture');",
        );
      }),
      throwsA(anything),
    );
    await Future<void>.delayed(Duration.zero);
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    expect(libEvents, isEmpty);
    expect(userEvents, isEmpty);
    expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
    expect(bundle.userState.engine.select('SELECT * FROM konata_pair_applied;'), isEmpty);
    bundle.runRecoverableWrite(write);
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
  });

  test('拒绝嵌套双库事务与异步回调，保留原事务及数据', () {
    bundle.library.engine.runTransaction((_) {
      expect(() => bundle.runRecoverableWrite(write), throwsStateError);
    });
    expect(
      () => bundle.runRecoverableWrite((library, user) {
        write(library, user);
        return Future<void>.value();
      }),
      throwsStateError,
    );
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    bundle.runRecoverableWrite(write);
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
  });

  test('禁止未支持的用户状态表写入，回滚两库', () {
    expect(
      () => bundle.runRecoverableWrite((library, user) {
        write(library, user);
        bundle.userState.trackerSyncQueue.enqueue(
          const TrackerSyncQueueItem(
            queueKey: 'fixture',
            trackerId: 'fixture',
            externalSubjectId: '1',
            seasonNumber: 1,
            episodeNumber: 1,
            targetStatus: 2,
            enqueuedAtMs: 1,
            nextRetryAtMs: 1,
          ),
        );
      }),
      throwsStateError,
    );
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    expect(bundle.userState.trackerSyncQueue.listDueForTracker('fixture', nowMs: 2), isEmpty);
  });

  test('提交决策之后写标记失败，当前连接拒绝开放，重启恢复', () async {
    bundle.userState.engine.execute(
      'CREATE TEMP TRIGGER fail_marker '
      'BEFORE INSERT ON main.konata_pair_applied '
      "BEGIN SELECT RAISE(ABORT,'fixture'); END;",
    );
    final libSub = bundle.library.engine.changeBus.stream.listen(libEvents.add);
    final userSub = bundle.userState.engine.changeBus.stream.listen(userEvents.add);
    addTearDown(libSub.cancel);
    addTearDown(userSub.cancel);
    expect(() => bundle.runRecoverableWrite(write), throwsStateError);
    expect(() => title(bundle), throwsStateError);
    expect(() => value(bundle), throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(libEvents, isEmpty);
    expect(userEvents, isEmpty);
    await bundle.close();
    bundle = await open();
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
    expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
  });

  for (final entry in {'before-decision': 81, 'after-library': 82, 'after-user': 83}.entries) {
    test('真实进程退出：${entry.key}，重启恢复且重复打开幂等', () async {
      await bundle.close();
      final result = await crash(entry.key);
      expect(result.exitCode, entry.value, reason: '${result.stdout}\n${result.stderr}');
      final expected = entry.key == 'before-decision' ? 'before' : 'after';
      final libraryPath = await paths.resolveDatabaseFilePath(StoragePathNames.libraryDbFile);
      final userPath = await paths.resolveDatabaseFilePath(StoragePathNames.userStateDbFile);
      final lib = LibraryDatabase.openFile(libraryPath);
      final user = UserStateDatabase.openFile(userPath);
      try {
        expect(lib.works.findById(const WorkId.trusted('work'))?.title, expected);
        expect(user.syncMeta.get('probe')?.value, entry.key == 'after-user' ? 'after' : 'before');
        expect(
          lib.engine.select('SELECT * FROM konata_pair_decision;'),
          hasLength(entry.key == 'before-decision' ? 0 : 1),
        );
      } finally {
        await user.close();
        await lib.close();
      }
      bundle = await open();
      expect(title(bundle), expected);
      expect(value(bundle), expected);
      expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
      expect(bundle.isCacheOpen, isFalse);
      final marker = bundle.userState.engine
          .select('SELECT * FROM konata_pair_applied;')
          .map((r) => r['token'])
          .toList();
      await bundle.close();
      bundle = await open();
      expect(title(bundle), expected);
      expect(value(bundle), expected);
      expect(
        bundle.userState.engine.select('SELECT * FROM konata_pair_applied;').map((r) => r['token']).toList(),
        marker,
      );
    });
  }

  test('重放冲突拒绝开放，保留决策及冲突数据', () async {
    await bundle.close();
    final result = await crash('after-library');
    expect(result.exitCode, 82, reason: '${result.stdout}\n${result.stderr}');
    final userPath = await paths.resolveDatabaseFilePath(StoragePathNames.userStateDbFile);
    final libraryPath = await paths.resolveDatabaseFilePath(StoragePathNames.libraryDbFile);
    final user = UserStateDatabase.openFile(userPath);
    try {
      user.syncMeta.put('probe', 'conflict', updatedAtMs: 2);
    } finally {
      await user.close();
    }
    await expectLater(open(), throwsStateError);
    final lib = LibraryDatabase.openFile(libraryPath);
    final conflict = UserStateDatabase.openFile(userPath);
    try {
      expect(lib.engine.select('SELECT * FROM konata_pair_decision;'), hasLength(1));
      expect(conflict.syncMeta.get('probe')?.value, 'conflict');
      expect(conflict.engine.select('SELECT * FROM konata_pair_applied;'), isEmpty);
    } finally {
      await conflict.close();
      await lib.close();
    }
  });

  test('原有媒体库 v4 和用户库 v1 原位增量迁移', () async {
    bundle.library.engine.execute('DROP TABLE konata_pair_decision;');
    bundle.library.engine.execute('PRAGMA user_version=4;');
    bundle.userState.engine.execute('DROP TABLE konata_pair_applied;');
    bundle.userState.engine.execute('PRAGMA user_version=1;');
    await bundle.close();
    bundle = await open();
    expect(bundle.library.engine.userVersion, LibraryMigrations.currentVersion);
    expect(bundle.userState.engine.userVersion, UserStateMigrations.currentVersion);
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    bundle.runRecoverableWrite(write);
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
    expect(bundle.isCacheOpen, isFalse);
  });

  test('禁止双库同步覆盖设备本地配置，保留原记录', () {
    bundle.userState.engine.execute(
      "INSERT INTO scoped_prefs(namespace,sync_policy,payload_json) VALUES ('fixture.local','deviceLocal','{}');",
    );
    expect(
      () => bundle.runRecoverableWrite((library, user) {
        write(library, user);
        user.execute("UPDATE scoped_prefs SET sync_policy='portable' WHERE namespace='fixture.local';");
      }),
      throwsStateError,
    );
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    expect(
      bundle.userState.engine
          .select("SELECT sync_policy FROM scoped_prefs WHERE namespace='fixture.local';")
          .single['sync_policy'],
      'deviceLocal',
    );
  });

  test('只修改媒体库时用户库不写恢复标记，也不触发播放历史故障', () async {
    final user = bundle.userState.engine;
    user.execute(
      "CREATE TRIGGER reject_history BEFORE INSERT ON playback_records BEGIN SELECT RAISE(ABORT,'仅拒绝历史'); END;",
    );
    final before = user.select('SELECT * FROM konata_pair_applied;').length;
    final libSub = bundle.library.engine.changeBus.stream.listen(libEvents.add);
    final userSub = user.changeBus.stream.listen(userEvents.add);
    addTearDown(libSub.cancel);
    addTearDown(userSub.cancel);
    bundle.runRecoverableWrite((library, _) {
      library.execute("UPDATE works SET title='only' WHERE id='work';", const [], {'works'});
    });
    expect(user.select('SELECT * FROM konata_pair_applied;').length, before);
    expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
    expect(title(bundle), 'only');
    expect(value(bundle), 'before');
    await Future<void>.delayed(Duration.zero);
    expect(libEvents.last, contains('works'));
    expect(userEvents, isEmpty);
    user.execute('DROP TRIGGER reject_history;');
    await bundle.close();
    bundle = await open();
    expect(title(bundle), 'only');
    expect(value(bundle), 'before');
  });
  test('有真实用户写入时即使触发器未拦截语句仍拒绝不安全的重放', () {
    final user = bundle.userState.engine;
    user.execute("CREATE TRIGGER additional AFTER UPDATE ON sync_meta BEGIN SELECT 1; END;");
    expect(() => bundle.runRecoverableWrite(write), throwsStateError);
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
    user.execute('DROP TRIGGER additional;');
  });
  test('真实用户写入触发器中断第二条写入，双库回滚', () {
    bundle.userState.engine.execute(
      "CREATE TRIGGER fail_second BEFORE INSERT ON sync_meta WHEN NEW.meta_key='second' BEGIN SELECT RAISE(ABORT,'fixture second'); END;",
    );
    var reached = false;
    expect(
      () => bundle.runRecoverableWrite((library, user) {
        write(library, user);
        reached = true;
        user.execute("INSERT INTO sync_meta(meta_key,meta_value) VALUES ('second','new');");
      }),
      throwsA(anything),
    );
    expect(reached, isTrue);
    expect(title(bundle), 'before');
    expect(value(bundle), 'before');
    expect(bundle.userState.syncMeta.get('second'), isNull);
    bundle.userState.engine.execute('DROP TRIGGER fail_second;');
    bundle.runRecoverableWrite(write);
    expect(title(bundle), 'after');
  });

  test('真实进程退出后恢复跨表新增、删除、NULL 和二进制行镜像', () async {
    for (final id in ['update', 'delete', 'next']) {
      bundle.userState.engine.execute(
        "INSERT INTO playback_records(id,canonical_key,work_id,episode_id,variant_id,episode_number) VALUES (?,'old','work','e1','v1',7);",
        [id],
      );
    }
    bundle.userState.engine.execute("INSERT INTO sync_meta(meta_key,meta_value) VALUES ('blob',X'010203');");
    bundle.userState.engine.execute(
      "INSERT INTO sync_meta(meta_key,meta_value) VALUES ('short','长文本'),('text',X'01020304');",
    );
    bundle.userState.engine.execute(
      "INSERT INTO scoped_prefs(namespace,sync_policy,payload_json) VALUES ('fixture.local','deviceLocal','{}');",
    );
    await bundle.close();
    final result = await crash('after-library-rich');
    expect(result.exitCode, 82, reason: '${result.stdout}\n${result.stderr}');
    bundle = await open();
    final rows = bundle.userState.engine.select(
      'SELECT id,canonical_key,episode_number,position_seconds FROM playback_records ORDER BY id;',
    );
    expect(rows.map((row) => row['id']), ['insert', 'next', 'update']);
    expect(rows[1]['canonical_key'], '保留文字');
    expect(rows[1]['episode_number'], 4);
    expect(rows[1]['position_seconds'], 42);
    expect(rows.last['canonical_key'], isNull);
    expect(rows.last['episode_number'], isNull);
    expect(rows.last['position_seconds'], 20);
    expect(
      bundle.userState.engine.select("SELECT meta_value FROM sync_meta WHERE meta_key='blob';").single['meta_value'],
      [7, 8, 9],
    );
    expect(
      bundle.userState.engine
          .select(
            "SELECT meta_key,typeof(meta_value),meta_value FROM sync_meta WHERE meta_key IN ('short','text') ORDER BY meta_key",
          )
          .rows,
      [
        [
          'short',
          'blob',
          [0],
        ],
        ['text', 'text', '普通文本'],
      ],
    );
    expect(
      bundle.userState.engine
          .select('SELECT namespace,sync_policy FROM scoped_prefs ORDER BY namespace;')
          .map((row) => row['sync_policy']),
      ['deviceLocal', 'portable'],
    );
    expect(bundle.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
    expect(title(bundle), 'after');
    expect(value(bundle), 'after');
  });

  test('内存组合沿用相同提交语义，保留缓存惰性', () async {
    final memory = KonataDatabaseBundle.openInMemory();
    addTearDown(memory.close);
    memory.library.works.upsert(const WorkRecord(id: WorkId.trusted('work'), title: 'before'));
    memory.userState.syncMeta.put('probe', 'before', updatedAtMs: 1);
    memory.runRecoverableWrite(write);
    expect(title(memory), 'after');
    expect(value(memory), 'after');
    expect(memory.isCacheOpen, isFalse);
  });
}
