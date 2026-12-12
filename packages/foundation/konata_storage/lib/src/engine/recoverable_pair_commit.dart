import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

/// 双库低频同步的持久提交协议；决策与媒体库写入同提交，应用标记与用户库写入同提交。
abstract final class RecoverablePairCommit {
  static const decisionTable = 'konata_pair_decision';
  static const appliedTable = 'konata_pair_applied';

  static const createDecisionSql =
      '''
CREATE TABLE IF NOT EXISTS $decisionTable (
  slot INTEGER PRIMARY KEY CHECK (slot = 1),
  token TEXT NOT NULL,
  user_version INTEGER NOT NULL,
  user_schema TEXT NOT NULL,
  changeset BLOB NOT NULL
);
''';

  static const createAppliedSql =
      '''
CREATE TABLE IF NOT EXISTS $appliedTable (
  slot INTEGER PRIMARY KEY CHECK (slot = 1),
  token TEXT NOT NULL
);
''';

  // 仅接收双库同步涉及的既有用户表；未支持的新表必须先明确恢复契约。
  static const _replayTables = {
    'playback_records',
    'scoped_prefs',
    'lyric_user_overrides',
    'sync_meta',
  };
  static const _knownUserTables = {
    ..._replayTables,
    'tracker_sync_queue',
    appliedTable,
  };

  /// 在任何数据库迁移及宿主业务开放前，使用旧版本表结构完成未决提交。
  static void recoverExistingFiles(String libraryPath, String userPath) {
    if (!File(libraryPath).existsSync()) return;
    final library = sqlite3.open(libraryPath, mode: OpenMode.readWrite);
    Database? user;
    try {
      _configureRecovery(library);
      if (library.select(
        "SELECT name FROM sqlite_schema WHERE type='table' AND name=?;",
        [decisionTable],
      ).isEmpty) {
        return;
      }
      library.execute('BEGIN IMMEDIATE;');
      final pending = _readDecision(library);
      if (pending == null) {
        library.execute('ROLLBACK;');
        return;
      }
      if (!File(userPath).existsSync()) {
        throw StateError('存在未完成双库提交，但用户状态库不存在');
      }
      user = sqlite3.open(userPath, mode: OpenMode.readWrite);
      _configureRecovery(user);
      user.execute('BEGIN IMMEDIATE;');
      final schema = _validatedUserSchema(user);
      final changes = _decodeDecision(user, schema, pending);
      final marker = user.select(
        'SELECT token FROM $appliedTable WHERE slot=1;',
      );
      if (marker.isEmpty || marker.single['token'] != pending.token) {
        try {
          _apply(user, schema, changes);
        } finally {
          schema.closeStatements();
        }
        _writeMarker(user, pending.token);
      }
      user.execute('COMMIT;');
      _removeDecision(library, pending.token);
      library.execute('COMMIT;');
    } catch (_) {
      // 关闭连接会释放锁并回滚尚未提交的事务；不删除未完成决策。
      throw StateError('双库恢复未完成，拒绝开放数据库；请保留原数据库文件');
    } finally {
      user?.close();
      library.close();
    }
  }

  /// 同步执行双库事务；持久决策之后发生错误时，禁止当前宿主继续读写。
  static T run<T>({
    required Database library,
    required Database user,
    required T Function() action,
    required void Function() onRecoveryRequired,
  }) {
    if (!library.autocommit || !user.autocommit) {
      throw StateError('双库事务必须独立于其他活动事务');
    }
    final librarySync = _pragmaInt(library, 'synchronous');
    final userSync = _pragmaInt(user, 'synchronous');
    var decisionAttempted = false;
    var decisionCommitted = false;
    var unsafe = false;
    Session? session;
    try {
      library.execute('PRAGMA synchronous=FULL;');
      user.execute('PRAGMA synchronous=FULL;');
      library.execute('BEGIN IMMEDIATE;');
      if (_readDecision(library) != null) {
        unsafe = true;
        throw StateError('存在未完成双库提交，必须先恢复');
      }
      user.execute('BEGIN IMMEDIATE;');
      _requireNoAttachedDatabases(library);
      _requireNoAttachedDatabases(user);
      final userSchema = _validatedUserSchema(
        user,
        allowExistingTriggers: true,
      );
      final userVersion = _pragmaInt(user, 'user_version');
      final libraryVersion = _pragmaInt(library, 'schema_version');
      final libraryUserVersion = _pragmaInt(library, 'user_version');
      final originalUserSchemaVersion = _pragmaInt(user, 'schema_version');
      user.execute('SAVEPOINT konata_pair_prepare;');
      session = Session(user);
      session.attach();
      final result = action();
      if (result is Future) {
        throw StateError('双库事务回调不得异步执行');
      }
      if (library.autocommit || user.autocommit) {
        unsafe = true;
        throw StateError('双库事务回调不得自行提交或回滚');
      }
      _requireNoAttachedDatabases(library);
      _requireNoAttachedDatabases(user);
      if (_pragmaInt(library, 'user_version') != libraryUserVersion ||
          _pragmaInt(library, 'schema_version') != libraryVersion ||
          _pragmaInt(user, 'schema_version') != originalUserSchemaVersion ||
          _pragmaInt(user, 'user_version') != userVersion) {
        throw StateError('双库事务不得修改数据库结构或版本');
      }
      _requireReplaySafeTriggers(user);
      final keys = _changedKeys(userSchema, session.changeset().bytes);
      session.delete();
      session = null;
      final changes = <_RowChange>[];
      try {
        final after = {
          for (final key in keys)
            key: userSchema.tables[key.table]!.read(key.key),
        };

        // 先在原写锁下撤销用户库原始操作，再走与崩溃恢复相同的重放路径。
        // 若变化集不可重放，媒体库决策尚未提交，两边都可完整回滚。
        user.execute('ROLLBACK TO konata_pair_prepare;');
        user.execute('RELEASE konata_pair_prepare;');

        for (final key in keys) {
          final before = userSchema.tables[key.table]!.read(key.key);
          final next = after[key];
          if (!_sameRow(before, next)) {
            changes.add(_RowChange(key: key, before: before, after: next));
          }
        }
        _apply(user, userSchema, changes);
      } finally {
        userSchema.closeStatements();
      }
      final token =
          library
                  .select('SELECT lower(hex(randomblob(16))) AS token;')
                  .single['token']
              as String;
      library.execute(
        'INSERT INTO $decisionTable(slot, token, user_version, user_schema, changeset) '
        'VALUES (1, ?, ?, ?, ?);',
        [token, userVersion, userSchema.signature, _encodeChanges(changes)],
      );

      // 只有两次 FULL 同步提交均成功后才能清理决策；标记保留一行供重复恢复核验。
      decisionAttempted = true;
      library.execute('COMMIT;');
      decisionCommitted = true;
      _writeMarker(user, token);
      user.execute('COMMIT;');
      _removeDecision(library, token);
      return result;
    } catch (_) {
      session?.delete();
      session = null;
      for (final db in [user, library]) {
        try {
          if (!db.autocommit) db.execute('ROLLBACK;');
        } catch (_) {
          unsafe = true;
        }
      }
      if (decisionAttempted && !decisionCommitted) {
        // 提交返回错误且事务已结束时，仍需核验实际持久决策，不能假定回滚。
        try {
          decisionCommitted = _readDecision(library) != null;
        } catch (_) {
          unsafe = true;
        }
      }
      if (unsafe || decisionCommitted) {
        onRecoveryRequired();
        throw StateError('双库提交状态需恢复，当前数据库已停止开放；请重新启动应用');
      }
      rethrow;
    } finally {
      session?.delete();
      // 同步操作以外保留连接原有策略，避免给高频播放记录写入增加损耗。
      for (final entry in [(library, librarySync), (user, userSync)]) {
        try {
          if (entry.$1.autocommit) {
            entry.$1.execute('PRAGMA synchronous=${entry.$2};');
          } else {
            onRecoveryRequired();
          }
        } catch (_) {
          onRecoveryRequired();
          throw StateError('双库连接状态无法恢复，必须重新启动应用');
        }
      }
    }
  }

  static void _configureRecovery(Database db) {
    db.execute('PRAGMA busy_timeout=5000;');
    db.execute('PRAGMA foreign_keys=ON;');
    db.execute('PRAGMA synchronous=FULL;');
  }

  static void _requireNoAttachedDatabases(Database db) {
    if (db
        .select('PRAGMA database_list;')
        .any((row) => row['name'] != 'main' && row['name'] != 'temp')) {
      throw StateError('双库事务禁止附加其他数据库');
    }
  }

  static void _requireReplaySafeTriggers(Database user) {
    if (user
            .select("SELECT name FROM main.sqlite_schema WHERE type='trigger';")
            .isNotEmpty ||
        user
            .select(
              "SELECT tbl_name FROM temp.sqlite_schema WHERE type='trigger';",
            )
            .any((row) => row['tbl_name'] != appliedTable)) {
      throw StateError('双库恢复暂不支持额外用户状态触发器');
    }
  }

  static int _pragmaInt(Database db, String name) =>
      db.select('PRAGMA $name;').single.columnAt(0) as int;

  /// 变化集依赖主键与列顺序；恢复前检查受支持的真实表结构而非只比较版本号。
  static _UserSchema _validatedUserSchema(
    Database user, {
    bool allowExistingTriggers = false,
  }) {
    final rows = user.select(
      "SELECT name, type, sql FROM sqlite_schema "
      "WHERE name NOT LIKE 'sqlite_%' AND type IN ('table','index','trigger') "
      'ORDER BY type,name;',
    );
    final names = <String>{
      for (final row in rows)
        if (row['type'] == 'table') row['name'] as String,
    };
    if (names.length != _knownUserTables.length ||
        !names.containsAll(_knownUserTables)) {
      throw StateError('用户状态库包含尚未支持的表');
    }
    if (!allowExistingTriggers) _requireReplaySafeTriggers(user);
    final tables = <String, _ReplayTable>{};
    for (final name in _knownUserTables.where((name) => name != appliedTable)) {
      final columns = user.select('PRAGMA table_xinfo("$name");');
      if (columns.any((row) => row['hidden'] != 0)) {
        throw StateError('双库恢复暂不支持隐藏列或生成列');
      }
      final primary = columns.where((row) => (row['pk'] as int) > 0).toList();
      if (primary.length != 1 ||
          primary.single['notnull'] != 1 ||
          primary.single['type'] != 'TEXT') {
        throw StateError('用户状态表缺少可靠的非空文本主键');
      }
      tables[name] = _ReplayTable(
        user: user,
        name: name,
        columns: columns
            .map((row) => row['name'] as String)
            .toList(growable: false),
        primaryIndex: primary.single['cid'] as int,
      );
    }
    return _UserSchema(
      signature: jsonEncode([
        for (final row in rows) [row['name'], row['type'], row['sql']],
      ]),
      tables: tables,
    );
  }

  /// Session 仅负责定位净变更的主键。重放使用实际行镜像，避免上游 applyTo 忽略原生失败码，
  /// 同时保留 SQL NULL 与未修改列的区别。
  static Set<_RowKey> _changedKeys(_UserSchema schema, Uint8List bytes) {
    final keys = <_RowKey>{};
    if (bytes.isEmpty) return keys;
    final iterator = Changeset.fromBytes(bytes, sqlite3).iterator;
    var exhausted = false;
    try {
      while (iterator.moveNext()) {
        final op = iterator.current;
        if (!_replayTables.contains(op.table)) {
          throw StateError('双库事务修改了不支持的用户状态表');
        }
        final table = schema.tables[op.table]!;
        final image = op.operation == SqliteUpdateKind.insert
            ? op.newValues
            : op.oldValues;
        final primary = image?[table.primaryIndex];
        if (primary is! String || !keys.add((table: op.table, key: primary))) {
          throw StateError('无法唯一定位用户状态变化集记录');
        }
      }
      exhausted = true;
    } finally {
      if (!exhausted) iterator.finalize();
    }
    return keys;
  }

  static bool _sameRow(List<Object?>? left, List<Object?>? right) {
    if (left == null || right == null) return left == right;
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      final a = left[i];
      final b = right[i];
      if (a is Uint8List && b is Uint8List) {
        if (a.length != b.length) return false;
        for (var j = 0; j < a.length; j++) {
          if (a[j] != b[j]) return false;
        }
      } else if (a.runtimeType != b.runtimeType || a != b) {
        return false;
      }
    }
    return true;
  }

  static Object? _encodeValue(Object? value) => switch (value) {
    null || int() || double() || String() => value,
    Uint8List() => {'blob': base64Encode(value)},
    _ => throw StateError('不支持的用户状态字段类型'),
  };

  static Object? _decodeValue(Object? value) {
    if (value == null || value is int || value is double || value is String) {
      return value;
    }
    if (value is Map && value.length == 1 && value['blob'] is String) {
      return base64Decode(value['blob'] as String);
    }
    throw const FormatException('无效的用户状态字段类型');
  }

  static Uint8List _encodeChanges(List<_RowChange> changes) =>
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'format': 1,
            'rows': [
              for (final change in changes)
                {
                  'table': change.key.table,
                  'key': change.key.key,
                  'before': change.before
                      ?.map(_encodeValue)
                      .toList(growable: false),
                  'after': change.after
                      ?.map(_encodeValue)
                      .toList(growable: false),
                },
            ],
          }),
        ),
      );

  static List<_RowChange> _decodeDecision(
    Database user,
    _UserSchema schema,
    _PendingPair pending,
  ) {
    if (_pragmaInt(user, 'user_version') != pending.userVersion ||
        schema.signature != pending.userSchema) {
      throw StateError('未决提交与用户状态库结构不匹配');
    }
    final decoded = jsonDecode(utf8.decode(pending.changes));
    if (decoded is! Map || decoded['format'] != 1 || decoded['rows'] is! List) {
      throw const FormatException('不支持的双库恢复记录格式');
    }
    final seen = <_RowKey>{};
    final changes = <_RowChange>[];
    for (final item in decoded['rows'] as List) {
      if (item is! Map || item['table'] is! String || item['key'] is! String) {
        throw const FormatException('无效的双库恢复记录');
      }
      final key = (table: item['table'] as String, key: item['key'] as String);
      final table = schema.tables[key.table];
      if (table == null ||
          !_replayTables.contains(key.table) ||
          !seen.add(key)) {
        throw const FormatException('恢复记录包含不支持或重复的主键');
      }
      List<Object?>? image(Object? value) {
        if (value == null) return null;
        if (value is! List || value.length != table.columns.length) {
          throw const FormatException('恢复行镜像与表结构不匹配');
        }
        final row = value.map(_decodeValue).toList(growable: false);
        if (row[table.primaryIndex] != key.key) {
          throw const FormatException('恢复行主键不匹配');
        }
        return row;
      }

      final before = image(item['before']);
      final after = image(item['after']);
      if (_sameRow(before, after)) {
        throw const FormatException('恢复记录不包含有效变更');
      }
      changes.add(_RowChange(key: key, before: before, after: after));
    }
    return changes;
  }

  static void _apply(
    Database user,
    _UserSchema schema,
    List<_RowChange> changes,
  ) {
    for (final change in changes) {
      final table = schema.tables[change.key.table]!;
      final key = change.key.key;
      final before = change.before;
      final after = change.after;
      if (table.name == 'scoped_prefs') {
        final policyIndex = table.columns.indexOf('sync_policy');
        if (policyIndex < 0 ||
            (before != null && before[policyIndex] != 'portable') ||
            (after != null && after[policyIndex] != 'portable')) {
          throw StateError('双库同步禁止修改设备本地配置');
        }
      }
      if (!_sameRow(table.read(key), before)) {
        throw StateError('用户状态记录已变化，拒绝覆盖冲突数据');
      }
      if (after == null) {
        table.delete.execute([key]);
      } else if (before == null) {
        table.insert.execute(after);
      } else {
        table.update.execute([for (final i in table.positions) after[i], key]);
      }
      if (!_sameRow(table.read(key), after)) {
        throw StateError('重放结果与持久决策不一致');
      }
    }
    if (user.select('PRAGMA foreign_key_check;').isNotEmpty) {
      throw StateError('用户状态变化集违反外键约束');
    }
  }

  static _PendingPair? _readDecision(Database library) {
    final rows = library.select(
      'SELECT token,user_version,user_schema,changeset FROM $decisionTable WHERE slot=1;',
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return _PendingPair(
      token: row['token'] as String,
      userVersion: row['user_version'] as int,
      userSchema: row['user_schema'] as String,
      changes: row['changeset'] as Uint8List,
    );
  }

  static void _writeMarker(Database user, String token) {
    user.execute(
      'INSERT INTO $appliedTable(slot,token) VALUES (1,?) '
      'ON CONFLICT(slot) DO UPDATE SET token=excluded.token;',
      [token],
    );
  }

  static void _removeDecision(Database library, String token) {
    library.execute('DELETE FROM $decisionTable WHERE slot=1 AND token=?;', [
      token,
    ]);
  }
}

final class _PendingPair {
  const _PendingPair({
    required this.token,
    required this.userVersion,
    required this.userSchema,
    required this.changes,
  });

  final String token;
  final int userVersion;
  final String userSchema;
  final Uint8List changes;
}

typedef _RowKey = ({String table, String key});

final class _RowChange {
  const _RowChange({
    required this.key,
    required this.before,
    required this.after,
  });
  final _RowKey key;
  final List<Object?>? before;
  final List<Object?>? after;
}

final class _UserSchema {
  const _UserSchema({required this.signature, required this.tables});
  final String signature;
  final Map<String, _ReplayTable> tables;

  void closeStatements() {
    for (final table in tables.values) {
      table.closeStatements();
    }
  }
}

final class _ReplayTable {
  _ReplayTable({
    required this.user,
    required this.name,
    required this.columns,
    required this.primaryIndex,
  });
  final String name;
  final List<String> columns;
  final int primaryIndex;
  final Database user;

  static String quote(String value) => '"${value.replaceAll('"', '""')}"';
  String get sqlName => quote(name);
  String get sqlPrimary => quote(columns[primaryIndex]);
  String get columnList => columns.map(quote).join(',');

  // 每次提交或恢复均重新验证实际表结构并创建本次专属的语句，避免跨连接复用。
  final _statements = <PreparedStatement>[];

  PreparedStatement _prepare(String sql) {
    final statement = user.prepare(sql, checkNoTail: true);
    _statements.add(statement);
    return statement;
  }

  void closeStatements() {
    for (final statement in _statements) {
      statement.close();
    }
  }

  late final _select = _prepare(
    'SELECT $columnList FROM $sqlName WHERE $sqlPrimary=?;',
  );

  List<Object?>? read(String key) {
    final rows = _select.select([key]).rows;
    return rows.isEmpty ? null : rows.single;
  }

  late final delete = _prepare('DELETE FROM $sqlName WHERE $sqlPrimary=?;');
  late final insert = _prepare(
    'INSERT INTO $sqlName ($columnList) '
    'VALUES (${List.filled(columns.length, '?').join(',')});',
  );
  late final positions = [
    for (var i = 0; i < columns.length; i++)
      if (i != primaryIndex) i,
  ];
  late final update = _prepare(
    'UPDATE $sqlName SET '
    '${positions.map((i) => '${quote(columns[i])}=?').join(',')} '
    'WHERE $sqlPrimary=?;',
  );
}
