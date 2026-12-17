import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart';

import 'recoverable_pair_commit.dart';
import 'table_change_bus.dart';

/// 单步数据库结构迁移定义（每库维护独立 `PRAGMA user_version` 序列）。
final class SqliteMigration {
  /// 创建指定目标版本号的迁移步骤。
  const SqliteMigration({required this.targetVersion, required this.migrate});

  /// 执行完成后的目标 `PRAGMA user_version`（必须严格大于 0）。
  final int targetVersion;

  /// 在迁移事务内执行的 DDL / DML 逻辑。
  final void Function(Database db) migrate;
}

/// 事务作用域内的受控写入上下文（自动收集本次事务触达的表名，仅在提交成功后广播）。
final class SqliteTransaction {
  SqliteTransaction._(this._db, this._dirtyTables);

  final Database _db;
  final Set<String> _dirtyTables;

  /// 底层只读或自定义参数化查询所需连接句柄。
  Database get rawDatabase => _db;

  /// 执行 100% 参数化只读查询。
  ResultSet select(String sql, [List<Object?> parameters = const <Object?>[]]) {
    return _db.select(sql, parameters);
  }

  /// 执行 100% 参数化写语句，并登记受影响表名供提交后广播。
  void execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
    Set<String> affectedTables = const <String>{},
  ]) {
    _db.execute(sql, parameters);
    if (affectedTables.isNotEmpty) {
      _dirtyTables.addAll(affectedTables);
    }
  }

  /// 在当前事务内逐行绑定，按输入顺序执行同一条写语句。空批次不登记变更。
  void executeBatch(String sql, Iterable<List<Object?>> rows, Set<String> affectedTables) {
    final iterator = rows.iterator;
    if (!iterator.moveNext()) return;
    final statement = _db.prepare(sql, checkNoTail: true);
    try {
      statement.execute(iterator.current);
      // 调用方可能自行捕获后续某行的错误，第一行成功后就应记录已发生的写入。
      _dirtyTables.addAll(affectedTables);
      while (iterator.moveNext()) {
        statement.execute(iterator.current);
      }
    } finally {
      statement.close();
    }
  }

  /// 手动登记本次事务已改动的表名（用于批量多句写入统一声明）。
  void markTablesChanged(Iterable<String> tables) {
    _dirtyTables.addAll(tables);
  }
}

/// Konata v3 自研极薄纯 `sqlite3` 响应式存储引擎（零 `build_runner`、零 Flutter 依赖）。
///
/// 统一启用 `WAL`（文件库）、`foreign_keys=ON`、`busy_timeout=5000`、紧凑 `cache_size`
/// 与 `PRAGMA user_version` 迁移机制，并通过 [TableChangeBus] 提供 `watchQuery` 响应式查询。
final class KonataSqliteEngine {
  KonataSqliteEngine._({
    required Database database,
    required this.databaseName,
    required this.filePath,
    required this.cacheSizeKib,
    required this.busyTimeoutMs,
  }) : _db = database;

  /// 打开文件型数据库并自动执行 `PRAGMA` 配置、版本迁移与索引初始化。
  factory KonataSqliteEngine.openFile({
    required String filePath,
    required String databaseName,
    required List<SqliteMigration> migrations,
    List<String> postOpenStatements = const <String>[],
    int cacheSizeKib = 4096,
    int busyTimeoutMs = 5000,
  }) {
    final parent = File(filePath).parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    final db = sqlite3.open(filePath);
    try {
      _configurePragmas(db, isMemory: false, cacheSizeKib: cacheSizeKib, busyTimeoutMs: busyTimeoutMs);
      _applyMigrations(db, migrations, postOpenStatements);
      return KonataSqliteEngine._(
        database: db,
        databaseName: databaseName,
        filePath: filePath,
        cacheSizeKib: cacheSizeKib,
        busyTimeoutMs: busyTimeoutMs,
      );
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  /// 打开纯内存数据库（供 `:memory:` 单元测试极速秒跑）。
  factory KonataSqliteEngine.openInMemory({
    required String databaseName,
    required List<SqliteMigration> migrations,
    List<String> postOpenStatements = const <String>[],
    int cacheSizeKib = 2048,
    int busyTimeoutMs = 5000,
  }) {
    final db = sqlite3.openInMemory();
    try {
      _configurePragmas(db, isMemory: true, cacheSizeKib: cacheSizeKib, busyTimeoutMs: busyTimeoutMs);
      _applyMigrations(db, migrations, postOpenStatements);
      return KonataSqliteEngine._(
        database: db,
        databaseName: databaseName,
        filePath: null,
        cacheSizeKib: cacheSizeKib,
        busyTimeoutMs: busyTimeoutMs,
      );
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  /// 数据库逻辑标识（如 `library`、`user_state`、`cache`）。
  final String databaseName;

  /// 物理落盘路径；内存库时为 `null`。
  final String? filePath;

  /// 页缓存预算（KiB）。
  final int cacheSizeKib;

  /// 锁冲突等待超时（毫秒）。
  final int busyTimeoutMs;

  final Database _db;
  final TableChangeBus _changeBus = TableChangeBus();

  bool _closed = false;
  bool _recoveryRequired = false;
  bool _pairActive = false;
  int _pendingBackgroundWrites = 0;
  int _pendingBackgroundReads = 0;
  Completer<void>? _readersDrained;
  int _savepointSeq = 0;
  Set<String>? _activeTxDirtyTables;

  // 只在订阅恰好撞上未提交事务时分配。回滚不会广播表变更，也必须唤醒首次订阅。
  Completer<void>? _waitingForCommit;

  void _releaseSnapshotReaders() {
    final pending = _waitingForCommit;
    if (pending == null || (!_closed && !_db.autocommit)) return;
    _waitingForCommit = null;
    pending.complete();
  }

  /// 当前数据库是否已关闭。
  bool get isClosed => _closed;

  /// 后台双库任务出现持久提交中断时，原连接也必须停止提供旧快照。
  bool get recoveryRequired => _recoveryRequired;

  /// 保持原连接存活，阻止其他双库提交与后台任务交错。
  static Future<T> withBackgroundPair<T>(
    KonataSqliteEngine library,
    KonataSqliteEngine user,
    Future<T> Function() run,
  ) async {
    for (final engine in [library, user]) {
      engine._ensureOpen();
      if (!engine._db.autocommit || engine._pendingBackgroundWrites != 0) {
        throw StateError('数据库有活动写入，暂不能启动后台双库任务');
      }
    }
    library._pendingBackgroundWrites++;
    user._pendingBackgroundWrites++;
    try {
      return await run();
    } on BackgroundRecoveryRequired {
      library._recoveryRequired = true;
      user._recoveryRequired = true;
      rethrow;
    } finally {
      library._pendingBackgroundWrites--;
      user._pendingBackgroundWrites--;
    }
  }

  /// 底层 `TableChangeBus` 实例（仅承载低频表级提交通知）。
  TableChangeBus get changeBus => _changeBus;

  /// 用于核对两次读取间的库变更，仅在同一连接的自动提交状态下可比较。
  /// 事务内或后台写入中返回空值，此时既不能复用结果，也不能保存为后续快照。
  Object? get readSnapshotToken {
    _ensureOpen();
    if (!_db.autocommit || _pendingBackgroundWrites != 0) return null;
    return _snapshotCounters();
  }

  /// 取得写锁后核对事务外的只读快照，不能在事务中生成新的可复用凭据。
  bool matchesSnapshotBeforeWrite(Object token) {
    _ensureOpen();
    return !_db.autocommit && _pendingBackgroundWrites == 0 && token == _snapshotCounters();
  }

  Object _snapshotCounters() {
    // 当前连接的写入、其他连接的提交和表结构变化分别检查，不依赖调用方登记表名。
    return (
      this,
      _readCounter('SELECT total_changes();'),
      _readCounter('PRAGMA main.data_version;'),
      _readCounter('PRAGMA main.schema_version;'),
      _readCounter('PRAGMA temp.schema_version;'),
    );
  }

  int _readCounter(String sql) => _selectRepeated(sql, const []).single.columnAt(0) as int;

  /// 当前数据库 `PRAGMA user_version` 版本号。
  int get userVersion {
    _ensureOpen();
    final rs = _db.select('PRAGMA user_version;');
    return rs.first.columnAt(0) as int;
  }

  /// 执行参数化只读查询。
  ResultSet select(String sql, [List<Object?> parameters = const <Object?>[]]) {
    _ensureOpen();
    return _db.select(sql, parameters);
  }

  // 只复用固定的只读语句，每次从当前事务读取结果。
  static const _maxReadStatements = 16;
  final _readStatements = <String, PreparedStatement>{};

  /// 复用参数化的高频查询。底层语句会保留上次绑定值，只用于主键和枚举。
  ResultSet selectRepeated(String sql, [List<Object?> parameters = const []]) {
    _ensureOpen();
    if (!sql.startsWith('SELECT ')) {
      throw ArgumentError('仅允许复用只读查询');
    }
    return _selectRepeated(sql, parameters);
  }

  /// 耗时聚合查询在独立只读连接执行，只返回少量结果行。内存库和当前事务仍由原连接读取。
  Future<List<Map<String, Object?>>> selectInBackground(String sql, [List<Object?> parameters = const []]) =>
      selectMappedInBackground(sql, parameters, _copyRows);

  static List<Map<String, Object?>> _copyRows(Iterator<Map<String, Object?>> rows) {
    final result = <Map<String, Object?>>[];
    while (rows.moveNext()) {
      result.add(Map<String, Object?>.of(rows.current));
    }
    return result;
  }

  /// 与 [selectInBackground] 共享连接生命周期，先在读取端解码，再跨隔离区移交结果。
  /// [mapRows] 必须同步消费结果，使用不捕获数据库或界面对象的纯函数。
  Future<T> selectMappedInBackground<T>(
    String sql,
    List<Object?> parameters,
    T Function(Iterator<Map<String, Object?>> rows) mapRows,
  ) async {
    _ensureOpen();
    if (!sql.startsWith('SELECT ')) throw ArgumentError('仅允许后台只读查询');
    final path = filePath;
    if (path == null || !_db.autocommit) return mapRows(selectRepeated(sql, parameters).iterator);
    _pendingBackgroundReads++;
    try {
      return await _selectReadOnly(path, sql, parameters, cacheSizeKib, busyTimeoutMs, mapRows);
    } finally {
      if (--_pendingBackgroundReads == 0) _readersDrained?.complete();
    }
  }

  // 静态入口不捕获原连接、预编译语句或监听器。
  static Future<T> _selectReadOnly<T>(
    String path,
    String sql,
    List<Object?> parameters,
    int cacheKib,
    int timeoutMs,
    T Function(Iterator<Map<String, Object?>> rows) mapRows,
  ) => Isolate.run(() {
    final reader = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      reader.execute('PRAGMA query_only = ON;');
      reader.execute('PRAGMA busy_timeout = $timeoutMs;');
      reader.execute('PRAGMA temp_store = MEMORY;');
      reader.execute('PRAGMA cache_size = -$cacheKib;');
      final statement = reader.prepare(sql, checkNoTail: true);
      try {
        if (!statement.isReadOnly) throw ArgumentError('仅允许后台只读查询');
        // 游标逐行交给映射器，避免同时保留全量 SQL 行和几万个解码后的领域对象。
        return mapRows(statement.selectCursor(parameters));
      } finally {
        statement.close();
      }
    } finally {
      reader.close();
    }
  });

  ResultSet _selectRepeated(String sql, List<Object?> parameters) {
    // 执行中先移出，重入同一查询时不能重置尚在读取的游标。
    final stmt = _readStatements.remove(sql) ?? _db.prepare(sql, persistent: true, checkNoTail: true);
    try {
      if (!stmt.isReadOnly) throw ArgumentError('仅允许复用只读查询');
      final rows = stmt.select(parameters);
      stmt.reset();
      _readStatements.remove(sql)?.close();
      if (_readStatements.length >= _maxReadStatements) {
        _readStatements.remove(_readStatements.keys.first)!.close();
      }
      _readStatements[sql] = stmt;
      return rows;
    } catch (_) {
      stmt.close();
      rethrow;
    }
  }

  /// 执行单条参数化写操作；若处于事务外部则立即通知受影响表。
  void execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
    Set<String> affectedTables = const <String>{},
  ]) {
    _ensureOpen();
    try {
      _db.execute(sql, parameters);
    } finally {
      // 也涵盖仓储经由 execute 管理的异步事务和 SQLite 自动回滚。
      if (_waitingForCommit != null) _releaseSnapshotReaders();
    }
    if (affectedTables.isNotEmpty) {
      if (_activeTxDirtyTables != null) {
        _activeTxDirtyTables!.addAll(affectedTables);
      } else {
        _changeBus.notifyTables(affectedTables);
      }
    }
  }

  /// 在原子事务内执行一组读写操作（支持嵌套保存点）。
  ///
  /// 仅当最外层事务成功 `COMMIT` 后统一广播变动表名；任一异常触发 `ROLLBACK` 时绝不广播。
  T runTransaction<T>(T Function(SqliteTransaction tx) action) {
    _ensureOpen();
    final parentDirty = _activeTxDirtyTables;
    final isOuter = parentDirty == null;
    final savepointName = isOuter ? null : 'konata_sp_${++_savepointSeq}';
    final localDirty = <String>{};

    if (isOuter) {
      _db.execute('BEGIN IMMEDIATE;');
    } else {
      _db.execute('SAVEPOINT $savepointName;');
    }
    // 每层事务独立收集变更，保存点回滚时丢弃本层记录。
    _activeTxDirtyTables = localDirty;
    final tx = SqliteTransaction._(_db, localDirty);
    final T result;
    try {
      result = action(tx);
      if (isOuter) {
        _db.execute('COMMIT;');
      } else {
        _db.execute('RELEASE SAVEPOINT $savepointName;');
      }
    } catch (_) {
      if (isOuter) {
        _db.execute('ROLLBACK;');
      } else {
        _db.execute('ROLLBACK TO SAVEPOINT $savepointName;');
        _db.execute('RELEASE SAVEPOINT $savepointName;');
      }
      rethrow;
    } finally {
      // 提交或释放保存点失败也只恢复一次父事务状态。
      _activeTxDirtyTables = parentDirty;
      _releaseSnapshotReaders();
    }

    if (parentDirty != null) {
      parentDirty.addAll(localDirty);
    } else if (localDirty.isNotEmpty) {
      _changeBus.notifyTables(localDirty);
    }
    return result;
  }

  /// 双库提交协调器只由数据库组合调用，阻止嵌套进入或与本连接后台写入交错。
  static T runRecoverablePair<T>(
    KonataSqliteEngine library,
    KonataSqliteEngine user,
    T Function(SqliteTransaction libraryTx, SqliteTransaction userTx) action,
  ) {
    library._ensureOpen();
    user._ensureOpen();
    if (library.databaseName != 'library' ||
        user.databaseName != 'user_state' ||
        (library.filePath == null) != (user.filePath == null)) {
      throw ArgumentError('双库事务要求同一数据库组合');
    }
    for (final engine in [library, user]) {
      if (engine._activeTxDirtyTables != null || engine._pendingBackgroundWrites != 0) {
        throw StateError('数据库有活动写入，暂不能启动双库事务');
      }
    }
    final libraryDirty = <String>{};
    final userDirty = <String>{};
    library._activeTxDirtyTables = libraryDirty;
    user._activeTxDirtyTables = userDirty;
    library._pairActive = true;
    user._pairActive = true;
    final T result;
    try {
      result = RecoverablePairCommit.run(
        library: library._db,
        user: user._db,
        action: () => action(SqliteTransaction._(library._db, libraryDirty), SqliteTransaction._(user._db, userDirty)),
        onRecoveryRequired: () {
          library._recoveryRequired = true;
          user._recoveryRequired = true;
        },
      );
    } finally {
      library._activeTxDirtyTables = null;
      user._activeTxDirtyTables = null;
      library._pairActive = false;
      user._pairActive = false;
      library._releaseSnapshotReaders();
      user._releaseSnapshotReaders();
    }
    library._ensureOpen();
    user._ensureOpen();
    library._changeBus.notifyTables(libraryDirty);
    user._changeBus.notifyTables(userDirty);
    return result;
  }

  /// 在后台 `Isolate` 中针对文件型数据库执行批量重写入事务，提交完成后自动向主线程总线广播。
  ///
  /// 若当前为 `:memory:` 数据库（无法跨 Isolate 共享内存库指针），则安全回退至当前线程事务执行。
  Future<T> runWriteBatchInIsolate<T>({
    required Set<String> affectedTables,
    required T Function(Database db) action,
  }) async {
    _ensureOpen();
    if (_pairActive) throw StateError('双库事务期间禁止启动后台写入');
    final path = filePath;
    if (path == null) {
      return runTransaction((tx) {
        final result = action(tx.rawDatabase);
        tx.markTablesChanged(affectedTables);
        return result;
      });
    }

    final cacheKib = cacheSizeKib;
    final timeoutMs = busyTimeoutMs;
    _pendingBackgroundWrites++;
    final T result;
    try {
      result = await Isolate.run<T>(() {
        final bgDb = sqlite3.open(path);
        try {
          _configurePragmas(bgDb, isMemory: false, cacheSizeKib: cacheKib, busyTimeoutMs: timeoutMs);
          bgDb.execute('BEGIN IMMEDIATE;');
          try {
            final value = action(bgDb);
            bgDb.execute('COMMIT;');
            return value;
          } catch (_) {
            bgDb.execute('ROLLBACK;');
            rethrow;
          }
        } finally {
          bgDb.close();
        }
      });
    } finally {
      _pendingBackgroundWrites--;
    }

    if (!_closed && !_recoveryRequired && affectedTables.isNotEmpty) {
      _changeBus.notifyTables(affectedTables);
    }
    return result;
  }

  /// 给页面读取一次已提交的快照。连续事务切换时再次核对连接状态，
  /// 提交或回滚后再执行同步查询。写入方在自己的事务中应直接使用事务句柄。
  Future<T> readCommittedSnapshot<T>(T Function() read) async {
    _ensureOpen();
    while (!_db.autocommit) {
      await (_waitingForCommit ??= Completer<void>()).future;
      _ensureOpen();
    }
    return read();
  }

  /// 响应式查询订阅：订阅即刻发射当前快照，后续在 [tables] 任一表提交变更时自动重新查询发射。
  Stream<T> watchQuery<T>({required Set<String> tables, required T Function(Database db) query}) {
    _ensureOpen();
    final watchedTables = Set<String>.unmodifiable(tables);
    late final StreamController<T> controller;
    StreamSubscription<Set<String>>? subscription;

    void emitSnapshot() {
      if (_closed || controller.isClosed || !controller.hasListener) return;
      try {
        _ensureOpen();
        if (!_db.autocommit) {
          final pending = _waitingForCommit ??= Completer<void>();
          unawaited(pending.future.then((_) => emitSnapshot()));
          return;
        }
        controller.add(query(_db));
      } catch (error, stackTrace) {
        controller.addError(error, stackTrace);
      }
    }

    controller = StreamController<T>(
      onListen: () {
        emitSnapshot();
        subscription = _changeBus.stream.listen(
          (changedTables) {
            if (changedTables.any(watchedTables.contains)) {
              emitSnapshot();
            }
          },
          onDone: () {
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
          },
        );
      },
      onCancel: () async {
        await subscription?.cancel();
        subscription = null;
      },
    );

    return controller.stream;
  }

  /// 关闭数据库连接与表变更总线。
  Future<void> close() async {
    if (_closed) return;
    if (_pairActive) throw StateError('双库事务期间禁止关闭数据库');
    _closed = true;
    _releaseSnapshotReaders();
    for (final statement in _readStatements.values) {
      statement.close();
    }
    _readStatements.clear();
    await _changeBus.dispose();
    // 保留主连接直到只读任务释放文件，避免退出时 WAL 被过早清理。
    if (_pendingBackgroundReads > 0) await (_readersDrained ??= Completer<void>()).future;
    _db.close();
  }

  void _ensureOpen() {
    if (_recoveryRequired) {
      throw StateError('数据库存在未完成双库提交，请重新启动以恢复');
    }
    if (_closed) {
      throw StateError('数据库引擎 `$databaseName` 已关闭，无法继续执行操作');
    }
  }

  static void _configurePragmas(
    Database db, {
    required bool isMemory,
    required int cacheSizeKib,
    required int busyTimeoutMs,
  }) {
    if (!isMemory) {
      db.execute('PRAGMA journal_mode = WAL;');
    }
    db.execute('PRAGMA foreign_keys = ON;');
    db.execute('PRAGMA busy_timeout = $busyTimeoutMs;');
    db.execute('PRAGMA synchronous = NORMAL;');
    db.execute('PRAGMA temp_store = MEMORY;');
    db.execute('PRAGMA cache_size = -$cacheSizeKib;');
  }

  static void _applyMigrations(Database db, List<SqliteMigration> migrations, List<String> postOpenStatements) {
    final sorted = List<SqliteMigration>.of(migrations)..sort((a, b) => a.targetVersion.compareTo(b.targetVersion));
    var currentVersion = db.select('PRAGMA user_version;').first.columnAt(0) as int;

    for (final step in sorted) {
      if (step.targetVersion <= 0) {
        throw ArgumentError.value(step.targetVersion, 'targetVersion', '迁移版本号必须大于 0');
      }
      if (step.targetVersion <= currentVersion) {
        continue;
      }
      db.execute('BEGIN IMMEDIATE;');
      try {
        step.migrate(db);
        db.execute('PRAGMA user_version = ${step.targetVersion};');
        db.execute('COMMIT;');
        currentVersion = step.targetVersion;
      } catch (_) {
        db.execute('ROLLBACK;');
        rethrow;
      }
    }

    for (final stmt in postOpenStatements) {
      db.execute(stmt);
    }
  }
}

/// 后台持久提交未完成，禁止宿主继续使用原连接。
final class BackgroundRecoveryRequired extends StateError {
  BackgroundRecoveryRequired() : super('双库提交状态需恢复，请重新启动应用');
}
