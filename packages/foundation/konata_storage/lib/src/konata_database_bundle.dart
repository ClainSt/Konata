import 'dart:async';
import 'dart:isolate';

import 'package:konata_contracts/konata_contracts.dart';

import 'cache/cache_database.dart';
import 'engine/konata_sqlite_engine.dart';
import 'engine/recoverable_pair_commit.dart';
import 'library/library_database.dart';
import 'user_state/user_state_database.dart';

/// Konata v3 三库物理分治生命周期总管（`<Root>/userdata/db/`）。
///
/// - `library.db` 与 `user_state.db` 在初始化时立即就绪；
/// - `cache.db` 严格遵守**冷启动惰性打开**原则，仅在首次访问时才创建连接，并支持一键删库重建。
final class KonataDatabaseBundle {
  KonataDatabaseBundle._({
    required this.library,
    required this.userState,
    required this._cacheFilePath,
    required this._inMemory,
  });

  /// 基于统一 [StorageRootPort] 在 `<Root>/userdata/db/` 下打开三库组合。
  ///
  /// 注意：此方法不会在冷启动阶段打开 `cache.db`。
  static Future<KonataDatabaseBundle> openFromStorageRoot(
    StorageRootPort storageRoot, {
    int libraryCacheSizeKib = 8192,
    int userStateCacheSizeKib = 4096,
  }) async {
    await storageRoot.ensureDatabaseDirPath();
    final libraryPath = await storageRoot.resolveDatabaseFilePath(StoragePathNames.libraryDbFile);
    final userStatePath = await storageRoot.resolveDatabaseFilePath(StoragePathNames.userStateDbFile);
    final cachePath = await storageRoot.resolveDatabaseFilePath(StoragePathNames.cacheDbFile);

    RecoverablePairCommit.recoverExistingFiles(libraryPath, userStatePath);
    final libraryDb = LibraryDatabase.openFile(libraryPath, cacheSizeKib: libraryCacheSizeKib);
    try {
      final userStateDb = UserStateDatabase.openFile(userStatePath, cacheSizeKib: userStateCacheSizeKib);
      return KonataDatabaseBundle._(
        library: libraryDb,
        userState: userStateDb,
        cacheFilePath: cachePath,
        inMemory: false,
      );
    } catch (_) {
      await libraryDb.close();
      rethrow;
    }
  }

  /// 创建纯内存三库组合（用于单元测试，`cache.db` 同样保持惰性打开）。
  factory KonataDatabaseBundle.openInMemory() {
    return KonataDatabaseBundle._(
      library: LibraryDatabase.openInMemory(),
      userState: UserStateDatabase.openInMemory(),
      cacheFilePath: null,
      inMemory: true,
    );
  }

  /// 核心媒体资产库（`library.db`）。
  final LibraryDatabase library;

  /// 用户态与同步库（`user_state.db`）。
  final UserStateDatabase userState;

  final String? _cacheFilePath;
  final bool _inMemory;
  CacheDatabase? _cache;
  bool _closed = false;
  Future<void>? _workerDone;

  /// 连接私有的临时触发器无法由其他连接执行，不能在后台绕过它们。
  bool get supportsBackgroundPair =>
      !_inMemory &&
      [
        library.engine,
        userState.engine,
      ].every((engine) => engine.select("SELECT 1 FROM sqlite_temp_schema WHERE type='trigger' LIMIT 1").isEmpty);

  /// 同步低频双库写事务；两库完成持久提交后才发送表通知。
  /// 回调必须同步、仅使用事务句柄进行业务 DML，禁止自管事务、迁移、外部副作用。
  T runRecoverableWrite<T>(T Function(SqliteTransaction libraryTx, SqliteTransaction userTx) action) {
    if (_closed) throw StateError('三库组合已关闭');
    return KonataSqliteEngine.runRecoverablePair(library.engine, userState.engine, action);
  }

  /// 在独立连接中执行耗时的双库操作。任务参数不得持有宿主连接或界面对象。
  /// 只把结果和已提交的表名带回宿主，避免跨隔离区复制整个媒体库。
  Future<T> runInBackground<T>(Future<T> Function(KonataDatabaseBundle db) task, {bool readOnly = false}) async {
    if (_closed) throw StateError('三库组合已关闭');
    if (!supportsBackgroundPair) return task(this);
    if (_workerDone != null) throw StateError('后台双库任务正在执行');
    final done = Completer<void>();
    _workerDone = done.future;
    try {
      // 仅预览时不占用宿主写入标记，否则同时进行的刮削会把有效快照误判为冲突。
      Future<({T value, Set<String> libraryTables, Set<String> userTables})> run() =>
          _runWorker(library.engine.filePath!, userState.engine.filePath!, _cacheFilePath!, task, readOnly);
      final result = readOnly
          ? await run()
          : await KonataSqliteEngine.withBackgroundPair(library.engine, userState.engine, run);
      library.engine.changeBus.notifyTables(result.libraryTables);
      userState.engine.changeBus.notifyTables(result.userTables);
      return result.value;
    } finally {
      _workerDone = null;
      done.complete();
    }
  }

  static Future<({T value, Set<String> libraryTables, Set<String> userTables})> _runWorker<T>(
    String libraryPath,
    String userPath,
    String cachePath,
    Future<T> Function(KonataDatabaseBundle db) task,
    bool readOnly,
  ) => Isolate.run(() async {
    final library = LibraryDatabase.openFile(libraryPath);
    try {
      final user = UserStateDatabase.openFile(userPath);
      final db = KonataDatabaseBundle._(library: library, userState: user, cacheFilePath: cachePath, inMemory: false);
      final libraryTables = <String>{};
      final userTables = <String>{};
      library.engine.changeBus.stream.listen(libraryTables.addAll);
      user.engine.changeBus.stream.listen(userTables.addAll);
      try {
        if (readOnly) {
          library.engine.execute('PRAGMA query_only = ON');
          user.engine.execute('PRAGMA query_only = ON');
        }
        final value = await task(db);
        return (value: value, libraryTables: libraryTables, userTables: userTables);
      } catch (_) {
        if (library.engine.recoveryRequired || user.engine.recoveryRequired) throw BackgroundRecoveryRequired();
        rethrow;
      } finally {
        // 关闭广播流时等待已提交的表通知全部送达。
        await db.close();
      }
    } finally {
      if (!library.engine.isClosed) await library.close();
    }
  });

  /// `cache.db` 当前是否已被惰性打开。
  bool get isCacheOpen => _cache != null && !_cache!.engine.isClosed;

  /// 按需惰性打开并返回 `cache.db`。
  CacheDatabase get cache {
    if (_closed) {
      throw StateError('三库组合已关闭，禁止访问惰性缓存库');
    }
    final existing = _cache;
    if (existing != null && !existing.engine.isClosed) {
      return existing;
    }
    final opened = _inMemory ? CacheDatabase.openInMemory() : CacheDatabase.openFile(_cacheFilePath!);
    _cache = opened;
    return opened;
  }

  /// 一键清空并物理删库重建 `cache.db`（绝不影响 `library.db` 与 `user_state.db`）。
  ///
  /// 重建后保持惰性状态，直到下次业务实际访问 [cache] 时再按需打开；
  /// 若 [reopenImmediately] 为 `true`，则立即重建并返回全新空缓存库实例。
  Future<CacheDatabase?> resetCacheDatabase({bool reopenImmediately = false}) async {
    final existing = _cache;
    _cache = null;
    if (existing != null && !existing.engine.isClosed) {
      await existing.close();
    }
    final path = _cacheFilePath;
    if (!_inMemory && path != null) {
      await CacheDatabase.deletePhysicalFiles(path);
    }
    if (reopenImmediately && !_closed) {
      return cache;
    }
    return null;
  }

  /// 依次安全关闭三库连接。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final worker = _workerDone;
    if (worker != null) await worker;
    final openedCache = _cache;
    _cache = null;
    if (openedCache != null && !openedCache.engine.isClosed) {
      await openedCache.close();
    }
    await userState.close();
    await library.close();
  }
}
