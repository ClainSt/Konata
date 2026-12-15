import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../models/artwork_ref_codec.dart';
import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/playback_record.dart';
import '../models/series_group.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import 'ignored_source_paths.dart';
import 'library_repository.dart';
import 'manual_playback_transfer.dart';
import 'ongoing_work_auto_sync.dart';
import 'scrape_transfer.dart';
import 'watched_episode_writer.dart';

// 同一主库可以由不同页面分别创建仓储，串行队列和异步事务作用域按连接共享。
final _txQueues = Expando<_ConnectionTransactions>();

// 主库提交后，写入失败的缓存仍可能保留旧值。共用缓存连接的页面在下次成功写入前都忽略旧值。
final _cacheFailures = Expando<_CacheFailures>();

final class _CacheFailures {
  final candidates = <String>{};
  final logos = <String>{};
}

final class _ConnectionTransactions {
  _AsyncTxContext? writer;
  Completer<void>? _tail;
  bool get busy => _tail != null;

  Future<void Function()> acquire() async {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done;
    if (previous != null) await previous.future;
    return () {
      if (identical(_tail, done)) _tail = null;
      done.complete();
    };
  }
}

/// 待复核目录汇总所需的物理位置，顺序与作品完整版本查询一致。
typedef ReviewVariantPath = ({
  String sourceId,
  String relativePath,
  String fileName,
});

final class _AsyncTxContext {
  bool active = true;
  Completer<void>? waitingReaders;
  final pendingLogos = <String, ArtworkNegativeCacheRecord?>{};
  int savepointCounter = 0;
  final Set<String> dirtyLibraryTables = <String>{};
  final afterCommit = <void Function()>[];
}

typedef _SqlExec =
    void Function(String sql, List<Object?> params, Set<String> affectedTables);

/// 基于 `konata_storage` 三库合一实例（[KonataDatabaseBundle]）的 [LibraryRepository] 实现。
///
/// - `library.db`：存储 `media_sources`、`series_groups`、`works`、`episodes`、`media_variants`、`ignored_folders`；
/// - `user_state.db`：存储 `playback_records`；
/// - `cache.db`：存储 `scrape_candidates` 与 `artwork_negative_cache`（Logo 负缓存冷却）；
/// - 作品艺术图通过 [ArtworkRefCodec] 无损转换为 `ArtworkRef.remote(...)` / `ArtworkRef.localCustom(...)` 落盘。
final class StorageScrapeRepository
    implements
        LibraryRepository,
        LibraryCommitHooks,
        SeriesLibraryReader,
        ScrapeTransferStore {
  /// 使用三库合一门面构造持久化仓储；可选指定当前设备标识与时间源。
  StorageScrapeRepository(
    this._bundle, {
    this.sourceDeviceId = '',
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final KonataDatabaseBundle _bundle;

  /// 核对订阅方与仓储是否使用同一组数据库连接，避免混用不同实例的快照。
  bool usesDatabases(KonataDatabaseBundle databases) =>
      identical(databases, _bundle);

  /// 写入记录时附带的来源设备标识。
  final String sourceDeviceId;

  final int Function() _nowMs;
  late final _txQueue = _txQueues[_lib.engine] ??= _ConnectionTransactions();

  _AsyncTxContext? get _currentTx {
    final ctx = Zone.current[_txQueue] as _AsyncTxContext?;
    // 异步回调可以继承一个已经结束的事务，迟到的写入必须独立提交和通知。
    return ctx != null && ctx.active ? ctx : null;
  }

  /// 当前调用是否来自本连接尚未结束的写事务。事务内预览不能发布给外部订阅者。
  bool get inCurrentWriteTransaction => _currentTx != null;

  /// 在最近一次写事务确定结果后执行同步查询，事务内的调用仍能读取自己的修改。
  Future<T> readCommitted<T>(T Function() read) async {
    while (_currentTx == null) {
      final writer = _txQueue.writer;
      if (writer == null || !writer.active) break;
      await (writer.waitingReaders ??= Completer<void>()).future;
    }
    return read();
  }

  LibraryDatabase get _lib => _bundle.library;
  UserStateDatabase get _user => _bundle.userState;
  CacheDatabase get _cache => _bundle.cache;
  late final _CacheFailures _failed = _cacheFailures[_bundle] ??=
      _CacheFailures();

  // 只隔离主库已提交后的可重建缓存。显式清理、用户数据和普通提交回调仍向调用方报告错误。
  void _publishCache({
    required Set<String> invalid,
    required Iterable<String> ids,
    required String table,
    required void Function() write,
  }) {
    try {
      write();
      invalid.removeAll(ids);
    } on Exception catch (error) {
      invalid.addAll(ids);
      developer.log(
        '媒体库已保存，缓存 $table 更新失败（${error.runtimeType}）',
        name: 'konata.storage_scrape_repository',
      );
    }
  }

  void _publishCandidates(String id, void Function() write) => _publishCache(
    invalid: _failed.candidates,
    ids: [id],
    table: ScrapeCandidatesSchema.table,
    write: write,
  );

  void _writeCandidates(String id, void Function() write) {
    final ctx = _currentTx;
    if (ctx != null) {
      ctx.afterCommit.add(() => _publishCandidates(id, write));
    } else {
      write();
      _failed.candidates.remove(id);
    }
  }

  @override
  bool Function()? captureSnapshotGuard() {
    final libraryToken = _lib.engine.readSnapshotToken;
    if (libraryToken == null) return null;
    final cacheToken = _cache.engine.readSnapshotToken;
    if (cacheToken == null) return null;
    return () =>
        _lib.engine.matchesSnapshotBeforeWrite(libraryToken) &&
        _cache.engine.readSnapshotToken == cacheToken;
  }

  @override
  void afterCommit(void Function() publish) {
    final ctx = _currentTx;
    if (ctx == null) {
      publish();
    } else {
      ctx.afterCommit.add(publish);
    }
  }

  @override
  Future<T> runInTransaction<T>(Future<T> Function() action) async {
    final existingCtx = _currentTx;
    if (existingCtx != null) {
      final sp = 'konata_scrape_sp_${++existingCtx.savepointCounter}';
      _lib.engine.execute('SAVEPOINT $sp;');
      final pendingBefore = existingCtx.afterCommit.length;
      final dirtyBefore = existingCtx.dirtyLibraryTables.toSet();
      final logosBefore = Map.of(existingCtx.pendingLogos);
      try {
        final result = await action();
        _lib.engine.execute('RELEASE SAVEPOINT $sp;');
        return result;
      } catch (_) {
        existingCtx.afterCommit.length = pendingBefore;
        existingCtx.dirtyLibraryTables.retainAll(dirtyBefore);
        existingCtx.pendingLogos
          ..clear()
          ..addAll(logosBefore);
        _lib.engine.execute('ROLLBACK TO SAVEPOINT $sp;');
        _lib.engine.execute('RELEASE SAVEPOINT $sp;');
        rethrow;
      }
    }

    final release = await _txQueue.acquire();

    final ctx = _AsyncTxContext();
    var started = false;
    var committed = false;
    try {
      _lib.engine.execute('BEGIN IMMEDIATE;');
      started = true;
      _txQueue.writer = ctx;
      final result = await runZoned(
        action,
        zoneValues: <Object, Object?>{_txQueue: ctx},
      );
      _lib.engine.execute('COMMIT;');
      committed = true;
      ctx.active = false;
      try {
        if (ctx.pendingLogos.isNotEmpty) {
          _publishCache(
            invalid: _failed.logos,
            ids: ctx.pendingLogos.keys,
            table: ArtworkNegativeCacheSchema.table,
            write: () => _cache.engine.runTransaction((_) {
              ctx.pendingLogos.forEach(_persistLogoNegative);
            }),
          );
        }
        for (final publish in ctx.afterCommit) {
          publish();
        }
      } finally {
        // 即使内存订阅方异常，已提交的表变更仍须对查询监听者可见。
        if (ctx.dirtyLibraryTables.isNotEmpty) {
          _lib.engine.changeBus.notifyTables(ctx.dirtyLibraryTables);
        }
      }
      return result;
    } catch (_) {
      if (!started || committed) rethrow;
      try {
        _lib.engine.execute('ROLLBACK;');
      } catch (_) {
        // 事务已自动回滚时保留原始异常继续上抛。
      }
      rethrow;
    } finally {
      ctx.active = false;
      _txQueue.writer = null;
      ctx.waitingReaders?.complete();
      release();
    }
  }

  @override
  Future<void> applyManualEdit(
    String workId,
    Future<void> Function(ManualLibraryEdit edit) prepare,
  ) => commitScrapeTransfer(workId, (batch) async {
    final edit = ManualLibraryEdit();
    await prepare(edit);
    if (edit.work case final update?) batch.works.add(update);
    if (edit.removeOrphanEpisodes) batch.cleanupWorkIds.add(workId);
    if (edit.candidates case final list?) batch.candidates[workId] = list;
    final usedEpisodes = <String>{};
    for (final file in edit.files.values) {
      final (:original, :next) = file;
      batch.variants.add(next);
      if (next.episodeId case final id?) usedEpisodes.add(id);
      if (original.workId == next.workId &&
          original.episodeId == next.episodeId) {
        continue;
      }
      if (original.assetKind == AssetKind.video && original.episodeId != null) {
        (batch.retiredEpisodes[original.workId] ??= {}).add(
          original.episodeId!,
        );
      }
      if (original.assetKind != AssetKind.scanGallery) {
        batch.reassignments[original.id] = file;
      }
    }
    for (final ep in edit.episodes.values) {
      if (usedEpisodes.contains(ep.id)) batch.episodes.add(ep);
    }
  }, () {});

  // 跨作品转移先在写队列中读取并生成变更，随后同步提交到媒体库和用户库。
  // 准备阶段不持有数据库锁，提交时核对其他连接或本连接是否已修改快照。
  @override
  Future<void> commitScrapeTransfer(
    String firstWorkId,
    Future<void> Function(ScrapeTransfer transfer) prepare,
    void Function() checkCancelled,
  ) async {
    _requireSynchronousRelationEdit();
    final release = await _txQueue.acquire();
    try {
      final snapshot = _lib.engine.readSnapshotToken;
      if (snapshot == null) throw ScrapeWorkConflict(firstWorkId);
      final batch = ScrapeTransfer();
      await prepare(batch);
      final now = _nowMs();
      void writeLibrary(SqliteTransaction tx) {
        if (!_lib.engine.matchesSnapshotBeforeWrite(snapshot)) {
          throw ScrapeWorkConflict(firstWorkId);
        }
        for (final item in batch.works) {
          checkCancelled();
          _upsertWorkLibrary(
            item.work,
            now,
            expected: item.expected,
            transferTx: tx,
          );
        }
        _writeEpisodes(batch.episodes, now, transferTx: tx);
        _writeMediaVariants(batch.variants, now, transferTx: tx);
        // 同目录的新增、重映射与失效文件同批提交。只处理本次核过归属的旧记录。
        if (batch.removedVariants.isNotEmpty) {
          final present = {for (final v in batch.variants) v.id};
          for (final old in batch.removedVariants) {
            if (present.contains(old.id) ||
                !batch.cleanupWorkIds.contains(old.workId)) {
              throw ScrapeWorkConflict(old.workId);
            }
            tx.execute(
              'DELETE FROM ${MediaVariantsSchema.table} WHERE ${MediaVariantsSchema.colId}=? '
              'AND ${MediaVariantsSchema.colWorkId}=? AND ${MediaVariantsSchema.colSourceId}=? '
              'AND ${MediaVariantsSchema.colRelativePath}=? AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL;',
              [old.id, old.workId, old.sourceId, old.relativePath],
              const {MediaVariantsSchema.table},
            );
          }
        }
        for (final id in batch.cleanupWorkIds) {
          _deleteOrphanEpisodes(id, transferTx: tx);
        }
        for (final entry in batch.retiredEpisodes.entries) {
          _deleteOrphanEpisodes(
            entry.key,
            transferTx: tx,
            onlyIds: entry.value,
          );
        }
        checkCancelled();
      }

      if (batch.moves.isEmpty && batch.reassignments.isEmpty) {
        _lib.engine.runTransaction(writeLibrary);
      } else {
        _bundle.runRecoverableWrite((libraryTx, userTx) {
          writeLibrary(libraryTx);
          if (batch.reassignments.isNotEmpty) {
            ManualPlaybackTransfer.apply(
              userTx,
              files: batch.reassignments,
              library: _lib,
              user: _user,
              readHistory: _readPlaybacksByWork,
              entity: _playbackEntity,
              now: now,
              deviceId: sourceDeviceId,
            );
          }
          for (final entry in batch.moves.entries) {
            _migrateHistory(
              userTx,
              sourceWorkId: entry.key,
              movedVariantEpisodesByTarget: entry.value,
              sourceRetired: false,
            );
          }
          checkCancelled();
        });
      }
      for (final publish in batch.afterCommit) {
        publish();
      }
      for (final item in batch.works) {
        _updateLogoNegativeCache(item.work, now);
      }
      for (final entry in batch.candidates.entries) {
        final id = entry.key;
        _publishCandidates(id, () => _replaceCandidates(id, entry.value, now));
      }
    } finally {
      release();
    }
  }

  // 不同页面可能共用同一连接。单次修改也要排在已开始的扫描之后，避免提前发布或随扫描回滚。
  // 已在本事务中和空闲时均直接执行，排队时须等到持有连接才读取旧记录和校验版本。
  Future<void> _writeInOrder(void Function() write) async {
    if (_currentTx != null || !_txQueue.busy) {
      write();
      return;
    }
    final release = await _txQueue.acquire();
    try {
      write();
    } finally {
      release();
    }
  }

  void _writeLibrarySql(
    String sql,
    List<Object?> params,
    Set<String> affectedTables,
  ) {
    final ctx = _currentTx;
    if (ctx != null) {
      _lib.engine.execute(sql, params);
      ctx.dirtyLibraryTables.addAll(affectedTables);
    } else {
      _lib.engine.execute(sql, params, affectedTables);
    }
  }

  void _runAtomicLibraryWrite(
    void Function(_SqlExec exec) body, {
    SqliteTransaction? transferTx,
  }) {
    if (transferTx != null) {
      body(transferTx.execute);
      return;
    }
    final ctx = _currentTx;
    if (ctx != null) {
      final sp = 'konata_scrape_op_${++ctx.savepointCounter}';
      _lib.engine.execute('SAVEPOINT $sp;');
      try {
        final touched = <String>{};
        body((sql, params, tables) {
          _lib.engine.execute(sql, params);
          touched.addAll(tables);
        });
        _lib.engine.execute('RELEASE SAVEPOINT $sp;');
        ctx.dirtyLibraryTables.addAll(touched);
      } catch (_) {
        _lib.engine.execute('ROLLBACK TO SAVEPOINT $sp;');
        _lib.engine.execute('RELEASE SAVEPOINT $sp;');
        rethrow;
      }
      return;
    }
    _lib.engine.runTransaction(
      (tx) => body((sql, params, tables) => tx.execute(sql, params, tables)),
    );
  }

  // 媒体源管理接口实现。

  @override
  Future<void> upsertMediaSource(MediaSource source) => _writeInOrder(() {
    final existing = _lib.mediaSources.findById(
      SourceId.trusted(source.id),
      includeDeleted: true,
    );
    // 同一毫秒内连续更改连接或替换密码时，旧编辑窗口也必须识别出已发生一次提交。
    final clock = _nowMs();
    final now = existing != null && clock <= existing.updatedAtMs
        ? existing.updatedAtMs + 1
        : clock;
    final canonicalKey =
        existing?.canonicalKey ?? 'source:${source.kind.name}:${source.id}';
    final createdAtMs =
        source.createdAt?.millisecondsSinceEpoch ??
        existing?.createdAtMs ??
        now;
    _runAtomicLibraryWrite((exec) {
      exec(
        '''
INSERT INTO ${MediaSourcesSchema.table} (
  ${MediaSourcesSchema.colId},
  ${MediaSourcesSchema.colCanonicalKey},
  ${MediaSourcesSchema.colKind},
  ${MediaSourcesSchema.colLabel},
  ${MediaSourcesSchema.colLocation},
  ${MediaSourcesSchema.colUsername},
  ${MediaSourcesSchema.colCreatedAtMs},
  ${MediaSourcesSchema.colUpdatedAtMs},
  ${MediaSourcesSchema.colSourceDeviceId},
  ${MediaSourcesSchema.colDeletedAtMs}
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
ON CONFLICT(${MediaSourcesSchema.colId}) DO UPDATE SET
  ${MediaSourcesSchema.colCanonicalKey} = excluded.${MediaSourcesSchema.colCanonicalKey},
  ${MediaSourcesSchema.colKind} = excluded.${MediaSourcesSchema.colKind},
  ${MediaSourcesSchema.colLabel} = excluded.${MediaSourcesSchema.colLabel},
  ${MediaSourcesSchema.colLocation} = excluded.${MediaSourcesSchema.colLocation},
  ${MediaSourcesSchema.colUsername} = excluded.${MediaSourcesSchema.colUsername},
  ${MediaSourcesSchema.colCreatedAtMs} = excluded.${MediaSourcesSchema.colCreatedAtMs},
  ${MediaSourcesSchema.colUpdatedAtMs} = excluded.${MediaSourcesSchema.colUpdatedAtMs},
  ${MediaSourcesSchema.colSourceDeviceId} = excluded.${MediaSourcesSchema.colSourceDeviceId},
  ${MediaSourcesSchema.colDeletedAtMs} = NULL;
''',
        <Object?>[
          source.id,
          canonicalKey,
          source.kind.name,
          source.label,
          source.location,
          source.username,
          createdAtMs,
          now,
          sourceDeviceId,
        ],
        const <String>{MediaSourcesSchema.table},
      );
    });
  });

  @override
  Future<MediaSource?> findSourceById(String sourceId) => readCommitted(() {
    final rec = _lib.mediaSources.findById(SourceId.trusted(sourceId));
    return rec == null ? null : _mapMediaSource(rec);
  });

  @override
  Future<List<MediaSource>> getMediaSources() => readCommitted(() {
    return <MediaSource>[
      for (final rec in _lib.mediaSources.listAll()) _mapMediaSource(rec),
    ];
  });

  @override
  Future<void> deleteMediaSource(String sourceId) => _writeInOrder(() {
    _writeLibrarySql(
      'DELETE FROM ${MediaSourcesSchema.table} '
      'WHERE ${MediaSourcesSchema.colId} = ?;',
      <Object?>[sourceId],
      const <String>{
        MediaSourcesSchema.table,
        MediaVariantsSchema.table,
        IgnoredFoldersSchema.table,
      },
    );
  });

  /// 在同一同步事务内读取并提交作品归属关系；不在事务内等待网络或文件操作。
  @override
  WorkRelationMergePlan applyWorkMerge({
    required String sourceWorkId,
    required String targetWorkId,
    MediaSource? automaticSource,
    required WorkRelationMergePlan Function(WorkMergeSnapshot) plan,
  }) {
    if (sourceWorkId == targetWorkId) {
      throw ArgumentError('源作品与目标作品不能相同');
    }
    _requireSynchronousRelationEdit();
    return _lib.engine.runTransaction((tx) {
      final source = _readWork(sourceWorkId);
      final target = _readWork(targetWorkId);
      if (source == null || target == null) {
        if (automaticSource != null) throw ScrapeWorkConflict(sourceWorkId);
        throw StateError('待合并的作品或目标作品不存在');
      }
      final sourceEpisodes = _readEpisodes(sourceWorkId);
      final sourceVariants = _readVariants(sourceWorkId);
      final targetVariants = _readVariants(targetWorkId);
      if (automaticSource != null) {
        final mediaSource = _lib.mediaSources.findById(
          SourceId.trusted(automaticSource.id),
        );
        if (mediaSource == null ||
            !automaticSource.hasSameConnection(_mapMediaSource(mediaSource))) {
          throw ScrapeWorkConflict(sourceWorkId);
        }
        final ignored = IgnoredSourcePaths(
          automaticSource,
          _readIgnoredFolders(automaticSource.id),
        );
        bool excluded(MediaVariant v) =>
            v.sourceId != automaticSource.id ||
            ignored.contains(v.relativePath);
        if (sourceVariants.any(excluded) || targetVariants.any(excluded)) {
          throw ScrapeWorkConflict(sourceWorkId);
        }
      }
      final edit = plan((
        source: source,
        target: target,
        sourceEpisodes: sourceEpisodes,
        sourceVariants: sourceVariants,
        targetEpisodes: _readEpisodes(targetWorkId),
        targetVariants: targetVariants,
      ));
      if (edit.target.id != targetWorkId) {
        throw StateError('作品合并计划的目标不一致');
      }
      _applyRelationMove(sourceWorkId, sourceEpisodes, sourceVariants, edit);
      return edit;
    });
  }

  /// 拆出独立作品与迁移原关系在同一事务提交。
  @override
  WorkRelationMergePlan applyWorkSplit({
    required String sourceWorkId,
    required WorkRelationMergePlan Function(
      Work source,
      List<Episode> episodes,
      List<MediaVariant> variants,
    )
    plan,
  }) {
    _requireSynchronousRelationEdit();
    return _lib.engine.runTransaction((tx) {
      final source = _readWork(sourceWorkId);
      if (source == null) throw StateError('原作品不存在: $sourceWorkId');
      final episodes = _readEpisodes(sourceWorkId);
      final variants = _readVariants(sourceWorkId);
      final edit = plan(source, episodes, variants);
      if (_lib.works.findById(
            WorkId.trusted(edit.target.id),
            includeDeleted: true,
          ) !=
          null) {
        throw StateError('拆包目标作品标识已经存在');
      }
      if (edit.variants.isEmpty) {
        throw StateError('拆包必须选择有效文件');
      }
      _applyRelationMove(sourceWorkId, episodes, variants, edit);
      return edit;
    });
  }

  void _requireSynchronousRelationEdit() {
    if (_currentTx != null) {
      throw StateError('作品归属编辑不能嵌入异步事务');
    }
  }

  List<Episode> _readEpisodes(String workId) => List.unmodifiable(
    _lib.episodes.listByWork(WorkId.trusted(workId)).map(_mapEpisode),
  );

  List<MediaVariant> _readVariants(String workId) => List.unmodifiable(
    _lib.mediaVariants.listByWork(WorkId.trusted(workId)).map(_mapVariant),
  );

  void _applyRelationMove(
    String sourceWorkId,
    List<Episode> sourceEpisodes,
    List<MediaVariant> sourceVariants,
    WorkRelationMergePlan edit,
  ) {
    final targetWorkId = edit.target.id;
    final sourceById = {for (final v in sourceVariants) v.id: v};
    final sourceIds = sourceById.keys.toSet();
    final movedIds = edit.variants.map((v) => v.id).toSet();
    final remaining = sourceVariants.where((v) => !movedIds.contains(v.id));
    final keptEpisodeIds = remaining.map((v) => v.episodeId).toSet();
    final expectedRetired = sourceEpisodes
        .where((e) => !keptEpisodeIds.contains(e.id))
        .map((e) => e.id)
        .toSet();
    if (targetWorkId == sourceWorkId ||
        (edit.variants.isEmpty && sourceVariants.isNotEmpty) ||
        movedIds.length != edit.variants.length ||
        !sourceIds.containsAll(movedIds) ||
        edit.variants.any((v) => v.workId != targetWorkId) ||
        edit.episodes.any((e) => e.workId != targetWorkId) ||
        edit.retiredEpisodeIds.length != expectedRetired.length ||
        !edit.retiredEpisodeIds.toSet().containsAll(expectedRetired) ||
        edit.retireSource != (movedIds.length == sourceIds.length)) {
      throw StateError('作品迁移计划与当前归属不一致');
    }
    final plannedEpisodeIds = <String>{};
    final targetId = WorkId.trusted(targetWorkId);
    for (final episode in edit.episodes) {
      if (!plannedEpisodeIds.add(episode.id)) {
        throw StateError('作品迁移计划包含重复分集');
      }
      final existing = _lib.episodes.findById(
        EpisodeId.trusted(episode.id),
        includeDeleted: true,
      );
      // 分集主键即使已软删除也属于原作品，不能被其他作品覆盖。
      if (existing != null && existing.workId != targetId) {
        throw StateError('目标分集主键已被其他作品占用');
      }
      if (existing != null &&
          existing.deletedAtMs == null &&
          !episode.hasSameScrapeState(_mapEpisode(existing))) {
        throw StateError('作品迁移不能覆盖已有分集');
      }
    }
    final targetEpisodeIds = {
      ...plannedEpisodeIds,
      for (final episode in _lib.episodes.listByWork(targetId))
        episode.id.value,
    };
    for (final variant in edit.variants) {
      final original = sourceById[variant.id]!;
      // 归属迁移不能改变媒体来源及其物理文件身份。
      if (variant.sourceId != original.sourceId ||
          variant.assetKind != original.assetKind ||
          !variant.hasSameSubtitles(original) ||
          variant.relativePath != original.relativePath ||
          variant.remoteFileId != original.remoteFileId ||
          variant.fileName != original.fileName ||
          variant.fileSize != original.fileSize) {
        throw StateError('作品迁移计划改变了物理文件身份');
      }
      if (variant.episodeId != null &&
          !targetEpisodeIds.contains(variant.episodeId)) {
        throw StateError('作品迁移计划引用了非目标作品有效分集');
      }
    }
    final now = _nowMs();
    // 先写目标作品，支持拆包新建目标时的外键约束。
    _upsertWorkLibrary(edit.target, now);
    _writeEpisodes(edit.episodes, now);
    _writeMediaVariants(edit.variants, now);
    for (final id in edit.retiredEpisodeIds) {
      _lib.episodes.softDelete(
        EpisodeId.trusted(id),
        deletedAtMs: now,
        sourceDeviceId: sourceDeviceId,
      );
    }
    if (edit.retireSource) {
      _lib.works.softDelete(
        WorkId.trusted(sourceWorkId),
        deletedAtMs: now,
        sourceDeviceId: sourceDeviceId,
      );
    }
  }

  /// 忽略目录与作品及子关系墓碑必须一起提交，避免删除失败后仍被跳过扫描。
  @override
  Set<String>? deleteWorkRelations(
    String workId, {
    WorkRemovalTarget? expected,
    required bool ignoreFolderOnRescan,
  }) {
    _requireSynchronousRelationEdit();
    return _lib.engine.runTransaction((tx) {
      final current = _readWork(workId);
      if (current == null) return null;
      // 核对确认窗口打开时的条目和完整归属之后才能写入忽略路径或移除索引。
      final files = expected != null || ignoreFolderOnRescan
          ? _readVariants(workId)
          : const <MediaVariant>[];
      if (expected != null) {
        final previous = {
          for (final v in expected.variants)
            if (v.workId == workId) v.id: v,
        };
        if (!current.hasSameScrapeState(expected.work) ||
            previous.length != files.length ||
            files.any((file) => !file.hasSameScanIdentity(previous[file.id]))) {
          throw ScrapeWorkConflict(workId);
        }
        for (final id in files.map((v) => v.sourceId).toSet()) {
          final source = _lib.mediaSources.findById(SourceId.trusted(id));
          final before = expected.sources[id];
          if (source == null
              ? before != null
              : !_mapMediaSource(source).hasSameConnection(before)) {
            throw ScrapeWorkConflict(workId);
          }
        }
      }
      final now = _nowMs();
      final ignoredPairs = <(String, String)>{};
      if (ignoreFolderOnRescan) {
        final pathsBySource = <String, List<String>>{};
        for (final variant in files) {
          (pathsBySource[variant.sourceId] ??= []).add(variant.relativePath);
        }
        for (final entry in pathsBySource.entries) {
          final record = _lib.mediaSources.findById(
            SourceId.trusted(entry.key),
          );
          if (record == null) continue;
          final paths = IgnoredSourcePaths.forRemoval(
            _mapMediaSource(record),
            entry.value,
            _otherWorkPaths(entry.key, workId),
          );
          for (final path in paths) {
            ignoredPairs.add((entry.key, path));
          }
        }
        for (final pair in ignoredPairs) {
          _writeIgnoredFolder(pair.$1, pair.$2, now);
        }
      }
      _lib.works.softDelete(
        WorkId.trusted(workId),
        deletedAtMs: now,
        sourceDeviceId: sourceDeviceId,
      );
      return {for (final pair in ignoredPairs) pair.$1};
    });
  }

  /// 媒体源、忽略目录及受影响作品的归属墓碑在同一库内事务提交。
  List<String> deleteSourceRelations(
    String sourceId, {
    void Function(MediaSource? current)? validate,
  }) {
    _requireSynchronousRelationEdit();
    return _lib.engine.runTransaction((tx) {
      final now = _nowMs();
      final id = SourceId.trusted(sourceId);
      if (validate != null) {
        final record = _lib.mediaSources.findById(id);
        validate(record == null ? null : _mapMediaSource(record));
      }
      final variants = _lib.mediaVariants.listBySource(id);
      final affectedWorkIds = {for (final variant in variants) variant.workId};
      for (final variant in variants) {
        _lib.mediaVariants.softDelete(
          variant.id,
          deletedAtMs: now,
          sourceDeviceId: sourceDeviceId,
        );
      }
      for (final record in _lib.ignoredFolders.listBySource(id)) {
        _lib.ignoredFolders.softDelete(
          record.id,
          deletedAtMs: now,
          sourceDeviceId: sourceDeviceId,
        );
      }
      _lib.mediaSources.softDelete(
        id,
        deletedAtMs: now,
        sourceDeviceId: sourceDeviceId,
      );
      final deleted = <String>[];
      for (final workId in affectedWorkIds) {
        final remaining = _lib.mediaVariants.listByWork(workId);
        if (remaining.isEmpty) {
          _lib.works.softDelete(
            workId,
            deletedAtMs: now,
            sourceDeviceId: sourceDeviceId,
          );
          deleted.add(workId.value);
          continue;
        }
        final activeEpisodeIds = {for (final v in remaining) v.episodeId};
        for (final episode in _lib.episodes.listByWork(workId)) {
          if (!activeEpisodeIds.contains(episode.id)) {
            _lib.episodes.softDelete(
              episode.id,
              deletedAtMs: now,
              sourceDeviceId: sourceDeviceId,
            );
          }
        }
      }
      return List.unmodifiable(deleted);
    });
  }

  // 作品主表读写实现。

  @override
  Future<void> upsertWork(Work work, {Work? expected}) => _writeInOrder(() {
    final now = _nowMs();
    _upsertWorkLibrary(work, now, expected: expected);
    _updateLogoNegativeCache(work, now);
  });

  void _upsertWorkLibrary(
    Work work,
    int now, {
    Work? expected,
    SqliteTransaction? transferTx,
  }) {
    final existing = _lib.works.findById(
      WorkId.trusted(work.id),
      includeDeleted: true,
    );
    final previousKey = existing?.canonicalKey;
    final canonicalKey =
        previousKey == null ||
            previousKey.startsWith('tmdb:') ||
            previousKey.startsWith('bgm:')
        ? _deriveWorkCanonicalKey(work)
        : previousKey;
    final posterRef = ArtworkRefCodec.fromPath(
      work.posterPath,
      locked: work.posterLocked,
    );
    final backdropRef = ArtworkRefCodec.fromPath(
      work.backdropPath,
      locked: work.backdropLocked,
    );
    final portraitBackdropRef = ArtworkRefCodec.fromPath(
      work.portraitBackdropPath,
      locked: work.portraitBackdropLocked,
    );
    final logoRef = ArtworkRefCodec.fromPath(
      work.logoPath,
      locked: work.logoLocked,
    );
    _runAtomicLibraryWrite((exec) {
      if (expected != null) {
        final current = _readWork(work.id);
        if (current == null || !current.hasSameScrapeState(expected)) {
          throw ScrapeWorkConflict(work.id);
        }
      }
      exec(
        '''
INSERT INTO ${WorksSchema.table} (
  ${WorksSchema.colId},
  ${WorksSchema.colCanonicalKey},
  ${WorksSchema.colTmdbId},
  ${WorksSchema.colTmdbMediaType},
  ${WorksSchema.colBangumiId},
  ${WorksSchema.colTvdbId},
  ${WorksSchema.colMatchedSeason},
  ${WorksSchema.colTitle},
  ${WorksSchema.colOriginalTitle},
  ${WorksSchema.colYear},
  ${WorksSchema.colOverview},
  ${WorksSchema.colPosterRefJson},
  ${WorksSchema.colPosterFallback},
  ${WorksSchema.colBangumiPosterPath},
  ${WorksSchema.colBackdropRefJson},
  ${WorksSchema.colPortraitBackdropRefJson},
  ${WorksSchema.colLogoRefJson},
  ${WorksSchema.colVoteAverage},
  ${WorksSchema.colBangumiScore},
  ${WorksSchema.colFolderTmdbHint},
  ${WorksSchema.colIsManualLocked},
  ${WorksSchema.colMetadataLocked},
  ${WorksSchema.colScrapeStatus},
  ${WorksSchema.colReviewReason},
  ${WorksSchema.colSeriesId},
  ${WorksSchema.colSeriesOrder},
  ${WorksSchema.colSeriesLabel},
  ${WorksSchema.colSeriesLocked},
  ${WorksSchema.colUpdatedAtMs},
  ${WorksSchema.colSourceDeviceId},
  ${WorksSchema.colDeletedAtMs}
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
ON CONFLICT(${WorksSchema.colId}) DO UPDATE SET
  ${WorksSchema.colCanonicalKey} = excluded.${WorksSchema.colCanonicalKey},
  ${WorksSchema.colTmdbId} = excluded.${WorksSchema.colTmdbId},
  ${WorksSchema.colTmdbMediaType} = excluded.${WorksSchema.colTmdbMediaType},
  ${WorksSchema.colBangumiId} = excluded.${WorksSchema.colBangumiId},
  ${WorksSchema.colTvdbId} = excluded.${WorksSchema.colTvdbId},
  ${WorksSchema.colMatchedSeason} = excluded.${WorksSchema.colMatchedSeason},
  ${WorksSchema.colTitle} = excluded.${WorksSchema.colTitle},
  ${WorksSchema.colOriginalTitle} = excluded.${WorksSchema.colOriginalTitle},
  ${WorksSchema.colYear} = excluded.${WorksSchema.colYear},
  ${WorksSchema.colOverview} = excluded.${WorksSchema.colOverview},
  ${WorksSchema.colPosterRefJson} = excluded.${WorksSchema.colPosterRefJson},
  ${WorksSchema.colPosterFallback} = excluded.${WorksSchema.colPosterFallback},
  ${WorksSchema.colBangumiPosterPath} = excluded.${WorksSchema.colBangumiPosterPath},
  ${WorksSchema.colBackdropRefJson} = excluded.${WorksSchema.colBackdropRefJson},
  ${WorksSchema.colPortraitBackdropRefJson} = excluded.${WorksSchema.colPortraitBackdropRefJson},
  ${WorksSchema.colLogoRefJson} = excluded.${WorksSchema.colLogoRefJson},
  ${WorksSchema.colVoteAverage} = excluded.${WorksSchema.colVoteAverage},
  ${WorksSchema.colBangumiScore} = excluded.${WorksSchema.colBangumiScore},
  ${WorksSchema.colFolderTmdbHint} = excluded.${WorksSchema.colFolderTmdbHint},
  ${WorksSchema.colIsManualLocked} = excluded.${WorksSchema.colIsManualLocked},
  ${WorksSchema.colMetadataLocked} = excluded.${WorksSchema.colMetadataLocked},
  ${WorksSchema.colScrapeStatus} = excluded.${WorksSchema.colScrapeStatus},
  ${WorksSchema.colReviewReason} = excluded.${WorksSchema.colReviewReason},
  ${WorksSchema.colSeriesId} = excluded.${WorksSchema.colSeriesId},
  ${WorksSchema.colSeriesOrder} = excluded.${WorksSchema.colSeriesOrder},
  ${WorksSchema.colSeriesLabel} = excluded.${WorksSchema.colSeriesLabel},
  ${WorksSchema.colSeriesLocked} = excluded.${WorksSchema.colSeriesLocked},
  ${WorksSchema.colUpdatedAtMs} = excluded.${WorksSchema.colUpdatedAtMs},
  ${WorksSchema.colSourceDeviceId} = excluded.${WorksSchema.colSourceDeviceId},
  ${WorksSchema.colDeletedAtMs} = NULL;
''',
        <Object?>[
          work.id,
          canonicalKey,
          work.tmdbId,
          work.tmdbMediaType?.name,
          work.bangumiId,
          work.tvdbId,
          work.matchedSeason,
          work.title,
          work.originalTitle,
          work.year,
          work.overview,
          posterRef == null ? null : jsonEncode(posterRef.toLocalJson()),
          work.posterFallback,
          work.bangumiPosterPath,
          backdropRef == null ? null : jsonEncode(backdropRef.toLocalJson()),
          portraitBackdropRef == null
              ? null
              : jsonEncode(portraitBackdropRef.toLocalJson()),
          logoRef == null ? null : jsonEncode(logoRef.toLocalJson()),
          work.voteAverage,
          work.bangumiScore,
          work.folderTmdbHint,
          work.isManualLocked ? 1 : 0,
          work.metadataLocked ? 1 : 0,
          work.scrapeStatus.name,
          work.reviewReason,
          work.seriesId,
          work.seriesOrder,
          work.seriesLabel,
          work.seriesLocked ? 1 : 0,
          now,
          sourceDeviceId,
        ],
        const <String>{WorksSchema.table},
      );
    }, transferTx: transferTx);
  }

  void _updateLogoNegativeCache(Work work, int now) {
    final record = work.logoNegativeUntil != null || work.logoNegativeMask != 0
        ? ArtworkNegativeCacheRecord(
            workId: WorkId.trusted(work.id),
            slot: ArtworkSlot.logo,
            negativeUntilMs:
                work.logoNegativeUntil?.toUtc().millisecondsSinceEpoch ?? 0,
            probedSourceMask: work.logoNegativeMask,
            updatedAtMs: now,
          )
        : null;
    final ctx = _currentTx;
    if (ctx != null) {
      ctx.pendingLogos[work.id] = record;
    } else {
      _publishCache(
        invalid: _failed.logos,
        ids: [work.id],
        table: ArtworkNegativeCacheSchema.table,
        write: () => _persistLogoNegative(work.id, record),
      );
    }
  }

  void _persistLogoNegative(String workId, ArtworkNegativeCacheRecord? record) {
    if (record != null) {
      _cache.artworkNegativeCache.upsert(record);
    } else {
      _cache.engine.execute(
        'DELETE FROM ${ArtworkNegativeCacheSchema.table} '
        'WHERE ${ArtworkNegativeCacheSchema.colWorkId} = ? '
        'AND ${ArtworkNegativeCacheSchema.colSlot} = ?;',
        <Object?>[workId, ArtworkSlot.logo.name],
        const <String>{ArtworkNegativeCacheSchema.table},
      );
    }
  }

  @override
  Future<Work?> findWorkById(String workId) => readCommitted(() {
    return _readWork(workId);
  });

  Work? _readWork(String workId) {
    final rec = _lib.works.findById(WorkId.trusted(workId));
    if (rec == null) return null;
    final pending = _currentTx?.pendingLogos;
    if (pending != null && pending.containsKey(workId)) {
      return _mapWork(rec, pending[workId]);
    }
    if (_failed.logos.contains(workId)) return _mapWork(rec, null);
    final neg = _cache.artworkNegativeCache.find(
      WorkId.trusted(workId),
      ArtworkSlot.logo,
    );
    return _mapWork(rec, neg);
  }

  /// 近期播放可包含电影。先核对最近窗口内的作品是否仍有效，名额不足时再统计剧集。
  Future<List<String>> selectOngoingWorkIds({required DateTime now}) async {
    final recent = await getPlaybackHistory(limit: 40);
    return readCommitted(() {
      final ids = recent.map((rec) => rec.workId).toSet();
      final active = <String>{};
      if (ids.isNotEmpty) {
        final rows = _lib.engine.select(
          'SELECT ${WorksSchema.colId} FROM ${WorksSchema.table} '
          'WHERE ${WorksSchema.colDeletedAtMs} IS NULL '
          'AND ${WorksSchema.colId} IN (${List.filled(ids.length, '?').join(',')});',
          ids.toList(growable: false),
        );
        for (final row in rows) {
          active.add(row[WorksSchema.colId] as String);
        }
      }
      return OngoingWorkAutoSyncPlanner.selectCandidateWorkIds(
        activeRecentWorkIds: active,
        recentPlaybacks: recent,
        series: _ongoingSeries(),
        now: now,
      );
    });
  }

  // 与版本解码规则一致，未知类别按视频处理。同一集的多版本只计一次，未关联的作品保留空计数。
  Iterable<OngoingSeriesCandidate> _ongoingSeries() sync* {
    const work = WorksSchema.colId;
    const type = WorksSchema.colTmdbMediaType;
    const owner = MediaVariantsSchema.colWorkId;
    const episode = MediaVariantsSchema.colEpisodeId;
    final rows = _lib.engine.select(
      '''
SELECT w.$work, w.${WorksSchema.colYear}, v.total
FROM ${WorksSchema.table} w
LEFT JOIN (
  SELECT $owner, COUNT(DISTINCT $episode) AS total
  FROM ${MediaVariantsSchema.table}
  WHERE ${MediaVariantsSchema.colDeletedAtMs} IS NULL
    AND $episode IS NOT NULL AND $episode <> ''
    AND ${MediaVariantsSchema.colAssetKind} NOT IN (?, ?)
  GROUP BY $owner
) v ON v.$owner = w.$work
WHERE w.${WorksSchema.colDeletedAtMs} IS NULL AND (w.$type IS NULL OR w.$type <> ?);
''',
      [
        AssetKind.cdAlbum.name,
        AssetKind.scanGallery.name,
        TmdbMediaType.movie.name,
      ],
    );
    for (final row in rows) {
      yield (
        id: row[work] as String,
        year: row[WorksSchema.colYear] as int?,
        episodeCount: row['total'] as int?,
      );
    }
  }

  @override
  Future<List<Work>> getAllWorks() => readCommitted(() {
    final negByWork = _loadLogoNegatives();
    final records = _lib.works.listByUpdatedAt();
    return <Work>[
      for (final rec in records) _mapWork(rec, negByWork[rec.id.value]),
    ];
  });

  /// 主库未变化时，只返回徽标负缓存与现有快照不一致的作品。
  Map<String, Work> changedLogoNegatives(Iterable<Work> works) {
    final negatives = _loadLogoNegatives();
    final changes = <String, Work>{};
    for (final work in works) {
      final entry = negatives[work.id];
      final untilMs = entry?.negativeUntilMs ?? 0;
      final mask = entry?.probedSourceMask ?? 0;
      if (work.logoNegativeUntil?.millisecondsSinceEpoch ==
              (untilMs > 0 ? untilMs : null) &&
          work.logoNegativeMask == mask) {
        continue;
      }
      // 无到期时间也可以保留已探测来源。先清除旧时间再应用新掩码。
      final base = untilMs <= 0 && work.logoNegativeUntil != null
          ? work.copyWith(clearLogoNegative: true)
          : work;
      changes[work.id] = base.copyWith(
        logoNegativeUntil: untilMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(untilMs)
            : null,
        logoNegativeMask: mask,
      );
    }
    return changes;
  }

  @override
  Future<List<Work>> getWorksBySeries(String seriesId) => readCommitted(() {
    final rs = _lib.engine.selectRepeated(
      'SELECT * FROM ${WorksSchema.table} '
      'WHERE ${WorksSchema.colSeriesId} = ? '
      'AND ${WorksSchema.colDeletedAtMs} IS NULL;',
      <Object?>[seriesId],
    );
    final negByWork = _loadLogoNegatives([
      for (final row in rs) row[WorksSchema.colId] as String,
    ]);
    return <Work>[
      for (final row in rs)
        _mapWorkRow(row, negByWork[row[WorksSchema.colId] as String]),
    ];
  });

  @override
  Future<void> deleteWork(String workId) => _writeInOrder(() {
    _runAtomicLibraryWrite((exec) {
      exec(
        'DELETE FROM ${MediaVariantsSchema.table} '
        'WHERE ${MediaVariantsSchema.colWorkId} = ?;',
        <Object?>[workId],
        const <String>{MediaVariantsSchema.table},
      );
      exec(
        'DELETE FROM ${EpisodesSchema.table} '
        'WHERE ${EpisodesSchema.colWorkId} = ?;',
        <Object?>[workId],
        const <String>{EpisodesSchema.table},
      );
      exec(
        'DELETE FROM ${WorksSchema.table} WHERE ${WorksSchema.colId} = ?;',
        <Object?>[workId],
        const <String>{WorksSchema.table},
      );
    });
    // 播放进度和缓存属于不同数据库，只有主库完成删除后才允许清理。
    _currentTx?.pendingLogos.remove(workId);
    afterCommit(() => _clearDeletedWorkData(workId));
  });

  void _clearDeletedWorkData(String workId) {
    _cache.scrapeCandidates.clearForWork(WorkId.trusted(workId));
    _cache.engine.execute(
      'DELETE FROM ${ArtworkNegativeCacheSchema.table} '
      'WHERE ${ArtworkNegativeCacheSchema.colWorkId} = ?;',
      <Object?>[workId],
      const <String>{ArtworkNegativeCacheSchema.table},
    );
    _user.engine.execute(
      'DELETE FROM ${PlaybackRecordsSchema.table} '
      'WHERE ${PlaybackRecordsSchema.colWorkId} = ?;',
      <Object?>[workId],
      const <String>{PlaybackRecordsSchema.table},
    );
  }

  // 逻辑剧集管理实现。

  @override
  Future<void> upsertEpisode(Episode episode) =>
      upsertEpisodesBatch(<Episode>[episode]);

  @override
  Future<void> upsertEpisodesBatch(List<Episode> episodes) => _writeInOrder(() {
    if (episodes.isEmpty) return;
    _writeEpisodes(episodes, _nowMs());
  });

  void _writeEpisodes(
    List<Episode> episodes,
    int now, {
    SqliteTransaction? transferTx,
  }) {
    if (episodes.isEmpty) return;
    _runAtomicLibraryWrite((exec) {
      for (final ep in episodes) {
        exec(
          '''
INSERT INTO ${EpisodesSchema.table} (
  ${EpisodesSchema.colId},
  ${EpisodesSchema.colCanonicalKey},
  ${EpisodesSchema.colWorkId},
  ${EpisodesSchema.colSeasonNumber},
  ${EpisodesSchema.colEpisodeNumber},
  ${EpisodesSchema.colEpisodeNumberEnd},
  ${EpisodesSchema.colCategory},
  ${EpisodesSchema.colExtraType},
  ${EpisodesSchema.colTitle},
  ${EpisodesSchema.colOverview},
  ${EpisodesSchema.colStillPath},
  ${EpisodesSchema.colUpdatedAtMs},
  ${EpisodesSchema.colSourceDeviceId},
  ${EpisodesSchema.colDeletedAtMs}
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
ON CONFLICT(${EpisodesSchema.colId}) DO UPDATE SET
  ${EpisodesSchema.colCanonicalKey} = excluded.${EpisodesSchema.colCanonicalKey},
  ${EpisodesSchema.colWorkId} = excluded.${EpisodesSchema.colWorkId},
  ${EpisodesSchema.colSeasonNumber} = excluded.${EpisodesSchema.colSeasonNumber},
  ${EpisodesSchema.colEpisodeNumber} = excluded.${EpisodesSchema.colEpisodeNumber},
  ${EpisodesSchema.colEpisodeNumberEnd} = excluded.${EpisodesSchema.colEpisodeNumberEnd},
  ${EpisodesSchema.colCategory} = excluded.${EpisodesSchema.colCategory},
  ${EpisodesSchema.colExtraType} = excluded.${EpisodesSchema.colExtraType},
  ${EpisodesSchema.colTitle} = excluded.${EpisodesSchema.colTitle},
  ${EpisodesSchema.colOverview} = excluded.${EpisodesSchema.colOverview},
  ${EpisodesSchema.colStillPath} = excluded.${EpisodesSchema.colStillPath},
  ${EpisodesSchema.colUpdatedAtMs} = excluded.${EpisodesSchema.colUpdatedAtMs},
  ${EpisodesSchema.colSourceDeviceId} = excluded.${EpisodesSchema.colSourceDeviceId},
  ${EpisodesSchema.colDeletedAtMs} = NULL;
''',
          <Object?>[
            ep.id,
            '${ep.workId}:${ep.category.name}:s${ep.seasonNumber}:e${ep.episodeNumber ?? ep.id}',
            ep.workId,
            ep.seasonNumber,
            ep.episodeNumber,
            ep.episodeNumberEnd,
            ep.category.name,
            ep.extraType?.name,
            ep.title,
            ep.overview,
            ep.stillPath,
            now,
            sourceDeviceId,
          ],
          const <String>{EpisodesSchema.table},
        );
      }
    }, transferTx: transferTx);
  }

  @override
  Future<List<Episode>> getEpisodesByWork(String workId) => readCommitted(() {
    return <Episode>[
      for (final rec in _lib.episodes.listByWork(WorkId.trusted(workId)))
        _mapEpisode(rec),
    ];
  });

  /// 海报墙只需正片归属和标识，不读取简介、剧照及集名，也不需要按季集排序。
  Future<Map<String, Set<String>>>
  getMainEpisodeIdsByWork() => readCommitted(() {
    final rows = _lib.engine.selectRepeated(
      'SELECT ${EpisodesSchema.colWorkId}, ${EpisodesSchema.colId}, ${EpisodesSchema.colCategory} '
      'FROM ${EpisodesSchema.table} WHERE ${EpisodesSchema.colDeletedAtMs} IS NULL;',
    );
    final ids = <String, Set<String>>{};
    for (final row in rows) {
      if (_parseEpisodeCategory(row.columnAt(2) as String?) ==
          EpisodeCategory.main) {
        (ids[row.columnAt(0) as String] ??= <String>{}).add(
          row.columnAt(1) as String,
        );
      }
    }
    return ids;
  });

  @override
  Future<List<Episode>> getAllEpisodes() => readCommitted(() {
    final rs = _lib.engine.select(
      'SELECT * FROM ${EpisodesSchema.table} '
      'WHERE ${EpisodesSchema.colDeletedAtMs} IS NULL '
      'ORDER BY ${EpisodesSchema.colWorkId} ASC, '
      '${EpisodesSchema.colSeasonNumber} ASC, '
      '${EpisodesSchema.colEpisodeNumber} ASC, ${EpisodesSchema.colId} ASC;',
    );
    return <Episode>[for (final row in rs) _mapEpisodeRow(row)];
  });

  @override
  Future<List<Episode>> getEpisodesByIds(List<String> ids) => readCommitted(() {
    final rows = _lib.episodes.findByIds(ids.map(EpisodeId.trusted));
    return [for (final row in rows.values) _mapEpisode(row)];
  });

  @override
  Future<List<MediaVariant>> getVariantsByIds(List<String> ids) =>
      readCommitted(() {
        final rows = _lib.mediaVariants.findByIds(ids.map(VariantId.trusted));
        return [for (final row in rows.values) _mapVariant(row)];
      });

  @override
  Future<List<Episode>> getEpisodesByWorkIds(List<String> workIds) =>
      readCommitted(() {
        if (workIds.isEmpty) return const <Episode>[];
        final out = <Episode>[];
        const chunkSize = 400;
        for (var i = 0; i < workIds.length; i += chunkSize) {
          final end = (i + chunkSize) > workIds.length
              ? workIds.length
              : i + chunkSize;
          final chunk = workIds.sublist(i, end);
          final placeholders = List<String>.filled(
            chunk.length,
            '?',
          ).join(', ');
          final rs = _lib.engine.select(
            'SELECT * FROM ${EpisodesSchema.table} '
            'WHERE ${EpisodesSchema.colWorkId} IN ($placeholders) '
            'AND ${EpisodesSchema.colDeletedAtMs} IS NULL;',
            chunk,
          );
          for (final row in rs) {
            out.add(_mapEpisodeRow(row));
          }
        }
        return out;
      });

  @override
  Future<void> deleteOrphanEpisodes(String workId) =>
      _writeInOrder(() => _deleteOrphanEpisodes(workId));

  void _deleteOrphanEpisodes(
    String workId, {
    SqliteTransaction? transferTx,
    Set<String>? onlyIds,
  }) {
    final rs = _lib.engine.select(
      'SELECT DISTINCT ${MediaVariantsSchema.colEpisodeId} '
      'FROM ${MediaVariantsSchema.table} '
      'WHERE ${MediaVariantsSchema.colWorkId} = ? '
      'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL '
      'AND ${MediaVariantsSchema.colEpisodeId} IS NOT NULL;',
      <Object?>[workId],
    );
    final referencedIds = <String>{
      for (final row in rs) row[MediaVariantsSchema.colEpisodeId] as String,
    };
    final epRows = _lib.engine.select(
      'SELECT ${EpisodesSchema.colId} FROM ${EpisodesSchema.table} '
      'WHERE ${EpisodesSchema.colWorkId} = ?;',
      <Object?>[workId],
    );
    final orphanIds = <String>[
      for (final row in epRows)
        if ((onlyIds == null ||
                onlyIds.contains(row[EpisodesSchema.colId] as String)) &&
            !referencedIds.contains(row[EpisodesSchema.colId] as String))
          row[EpisodesSchema.colId] as String,
    ];
    if (orphanIds.isEmpty) return;
    const chunkSize = 400;
    _runAtomicLibraryWrite((exec) {
      for (var i = 0; i < orphanIds.length; i += chunkSize) {
        final end = (i + chunkSize) > orphanIds.length
            ? orphanIds.length
            : i + chunkSize;
        final chunk = orphanIds.sublist(i, end);
        final placeholders = List<String>.filled(chunk.length, '?').join(', ');
        exec(
          'DELETE FROM ${EpisodesSchema.table} '
          'WHERE ${EpisodesSchema.colId} IN ($placeholders);',
          chunk,
          const <String>{EpisodesSchema.table},
        );
      }
    }, transferTx: transferTx);
  }

  // 物理文件版本读写实现。

  @override
  Future<void> upsertMediaVariant(MediaVariant variant) =>
      upsertMediaVariantsBatch(<MediaVariant>[variant]);

  @override
  Future<void> upsertMediaVariantsBatch(List<MediaVariant> variants) =>
      _writeInOrder(() {
        if (variants.isEmpty) return;
        _writeMediaVariants(variants, _nowMs());
      });

  void _writeMediaVariants(
    List<MediaVariant> variants,
    int now, {
    SqliteTransaction? transferTx,
  }) {
    if (variants.isEmpty) return;
    _runAtomicLibraryWrite((exec) {
      for (final v in variants) {
        exec(
          '''
INSERT INTO ${MediaVariantsSchema.table} (
  ${MediaVariantsSchema.colId},
  ${MediaVariantsSchema.colCanonicalKey},
  ${MediaVariantsSchema.colWorkId},
  ${MediaVariantsSchema.colEpisodeId},
  ${MediaVariantsSchema.colSourceId},
  ${MediaVariantsSchema.colRelativePath},
  ${MediaVariantsSchema.colRemoteFileId},
  ${MediaVariantsSchema.colFileName},
  ${MediaVariantsSchema.colFileSize},
  ${MediaVariantsSchema.colAssetKind},
  ${MediaVariantsSchema.colReleaseGroup},
  ${MediaVariantsSchema.colSubtitleGroup},
  ${MediaVariantsSchema.colVideoCodec},
  ${MediaVariantsSchema.colBitDepth},
  ${MediaVariantsSchema.colResolution},
  ${MediaVariantsSchema.colAudioCodec},
  ${MediaVariantsSchema.colExternalSubtitlesJson},
  ${MediaVariantsSchema.colMappingLocked},
  ${MediaVariantsSchema.colWorkLocked},
  ${MediaVariantsSchema.colAssetScope},
  ${MediaVariantsSchema.colScopeLocked},
  ${MediaVariantsSchema.colUpdatedAtMs},
  ${MediaVariantsSchema.colSourceDeviceId},
  ${MediaVariantsSchema.colDeletedAtMs}
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
ON CONFLICT(${MediaVariantsSchema.colId}) DO UPDATE SET
  ${MediaVariantsSchema.colCanonicalKey} = excluded.${MediaVariantsSchema.colCanonicalKey},
  ${MediaVariantsSchema.colWorkId} = excluded.${MediaVariantsSchema.colWorkId},
  ${MediaVariantsSchema.colEpisodeId} = excluded.${MediaVariantsSchema.colEpisodeId},
  ${MediaVariantsSchema.colSourceId} = excluded.${MediaVariantsSchema.colSourceId},
  ${MediaVariantsSchema.colRelativePath} = excluded.${MediaVariantsSchema.colRelativePath},
  ${MediaVariantsSchema.colRemoteFileId} = excluded.${MediaVariantsSchema.colRemoteFileId},
  ${MediaVariantsSchema.colFileName} = excluded.${MediaVariantsSchema.colFileName},
  ${MediaVariantsSchema.colFileSize} = excluded.${MediaVariantsSchema.colFileSize},
  ${MediaVariantsSchema.colAssetKind} = excluded.${MediaVariantsSchema.colAssetKind},
  ${MediaVariantsSchema.colReleaseGroup} = excluded.${MediaVariantsSchema.colReleaseGroup},
  ${MediaVariantsSchema.colSubtitleGroup} = excluded.${MediaVariantsSchema.colSubtitleGroup},
  ${MediaVariantsSchema.colVideoCodec} = excluded.${MediaVariantsSchema.colVideoCodec},
  ${MediaVariantsSchema.colBitDepth} = excluded.${MediaVariantsSchema.colBitDepth},
  ${MediaVariantsSchema.colResolution} = excluded.${MediaVariantsSchema.colResolution},
  ${MediaVariantsSchema.colAudioCodec} = excluded.${MediaVariantsSchema.colAudioCodec},
  ${MediaVariantsSchema.colExternalSubtitlesJson} = excluded.${MediaVariantsSchema.colExternalSubtitlesJson},
  ${MediaVariantsSchema.colMappingLocked} = excluded.${MediaVariantsSchema.colMappingLocked},
  ${MediaVariantsSchema.colWorkLocked} = excluded.${MediaVariantsSchema.colWorkLocked},
  ${MediaVariantsSchema.colAssetScope} = excluded.${MediaVariantsSchema.colAssetScope},
  ${MediaVariantsSchema.colScopeLocked} = excluded.${MediaVariantsSchema.colScopeLocked},
  ${MediaVariantsSchema.colUpdatedAtMs} = excluded.${MediaVariantsSchema.colUpdatedAtMs},
  ${MediaVariantsSchema.colSourceDeviceId} = excluded.${MediaVariantsSchema.colSourceDeviceId},
  ${MediaVariantsSchema.colDeletedAtMs} = NULL;
''',
          <Object?>[
            v.id,
            '${v.sourceId}::${v.relativePath}',
            v.workId,
            v.episodeId,
            v.sourceId,
            v.relativePath,
            v.remoteFileId,
            v.fileName,
            v.fileSize,
            v.assetKind.name,
            v.releaseGroup,
            v.subtitleGroup,
            v.videoCodec,
            v.bitDepth,
            v.resolution,
            v.audioCodec,
            jsonEncode(v.externalSubtitles),
            v.mappingLocked ? 1 : 0,
            v.workLocked ? 1 : 0,
            v.assetScope.name,
            v.scopeLocked ? 1 : 0,
            now,
            sourceDeviceId,
          ],
          const <String>{MediaVariantsSchema.table},
        );
      }
    }, transferTx: transferTx);
  }

  @override
  Future<void> deleteMediaVariantsBatch(List<String> variantIds) =>
      _writeInOrder(() {
        if (variantIds.isEmpty) return;
        const chunkSize = 200;
        _runAtomicLibraryWrite((exec) {
          for (var i = 0; i < variantIds.length; i += chunkSize) {
            final end = (i + chunkSize) > variantIds.length
                ? variantIds.length
                : i + chunkSize;
            final chunk = variantIds.sublist(i, end);
            final placeholders = List<String>.filled(
              chunk.length,
              '?',
            ).join(', ');
            exec(
              'DELETE FROM ${MediaVariantsSchema.table} '
              'WHERE ${MediaVariantsSchema.colId} IN ($placeholders);',
              chunk,
              const <String>{MediaVariantsSchema.table},
            );
          }
        });
      });

  @override
  Future<MediaVariant?> findVariantById(String id) => readCommitted(() {
    final row = _lib.mediaVariants.findById(VariantId.trusted(id));
    return row == null ? null : _mapVariant(row);
  });

  @override
  Future<Set<String>> mergeCandidateIds(
    Set<String>? focus,
  ) => readCommitted(() {
    if (focus != null && focus.isEmpty) return {};
    // 只读身份列。季号、媒体类型、锁定与跨源冲突仍由归并器最终判定。
    final rows = _lib.engine.selectRepeated(
      'SELECT ${WorksSchema.colId}, ${WorksSchema.colTmdbId}, ${WorksSchema.colBangumiId} '
      'FROM ${WorksSchema.table} WHERE ${WorksSchema.colDeletedAtMs} IS NULL '
      'AND (${WorksSchema.colTmdbId} > 0 OR ${WorksSchema.colBangumiId} > 0);',
      [],
    );
    final groups = <(String, int), List<String>>{};
    for (final row in rows) {
      for (final column in [WorksSchema.colTmdbId, WorksSchema.colBangumiId]) {
        final value = row[column] as int?;
        if (value != null && value > 0) {
          (groups[(column, value)] ??= []).add(
            row[WorksSchema.colId] as String,
          );
        }
      }
    }
    final links = <String, List<List<String>>>{};
    for (final group in groups.values) {
      if (group.length < 2) continue;
      for (final id in group) {
        (links[id] ??= []).add(group);
      }
    }
    if (focus == null) return links.keys.toSet();
    // 同一作品可能串联两种身份，需保留整个连通分量以维持原有选主顺序。
    final pending = focus.where(links.containsKey).toList();
    final result = <String>{};
    final visited = <List<String>>{};
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      if (!result.add(id)) continue;
      for (final group in links[id]!) {
        if (visited.add(group)) pending.addAll(group);
      }
    }
    return result;
  });

  @override
  Future<List<MediaVariant>> getVariantsByWork(String workId) => readCommitted(
    () {
      return <MediaVariant>[
        for (final rec in _lib.mediaVariants.listByWork(WorkId.trusted(workId)))
          _mapVariant(rec),
      ];
    },
  );

  /// 按本源有效文件聚合待复核作品，保留完整作品信息和原有更新时间排序。
  List<({Work work, int variantCount, String sampleRelativePath})>
  getPendingReviewForSource(String sourceId, {bool includeUnmatched = false}) {
    // 同一来源的有效记录按行号遍历。先按作品选出首行，再回表取路径，
    // 避免把字典序最小的文件误当首个文件，也无需读取所有版本的编码和字幕。
    final rows = _lib.engine.selectRepeated(
      '''
SELECT w.*, summary.variant_count, v.${MediaVariantsSchema.colRelativePath} AS sample_path
FROM (
  SELECT ${MediaVariantsSchema.colWorkId} AS owner,
         MAX(${MediaVariantsSchema.colAssetKind}=?) AS has_video,
         COUNT(*) AS variant_count, MIN(rowid) AS first_id
  FROM ${MediaVariantsSchema.table}
  WHERE ${MediaVariantsSchema.colSourceId} = ?
    AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL
    AND ${MediaVariantsSchema.colWorkId} IN (
      SELECT ${WorksSchema.colId} FROM ${WorksSchema.table}
      WHERE ${WorksSchema.colDeletedAtMs} IS NULL
        AND (${WorksSchema.colScrapeStatus} = ?
          OR (${WorksSchema.colScrapeStatus} = ? AND ${WorksSchema.colIsManualLocked}=0))
    )
  GROUP BY ${MediaVariantsSchema.colWorkId}
) summary
JOIN ${WorksSchema.table} w ON w.${WorksSchema.colId} = summary.owner
JOIN ${MediaVariantsSchema.table} v ON v.rowid = summary.first_id
WHERE w.${WorksSchema.colScrapeStatus}=? OR summary.has_video=1
ORDER BY w.${WorksSchema.colUpdatedAtMs} DESC, w.${WorksSchema.colId} ASC;
''',
      [
        AssetKind.video.name,
        sourceId,
        ScrapeStatus.needsReview.name,
        includeUnmatched ? ScrapeStatus.unmatched.name : null,
        ScrapeStatus.needsReview.name,
      ],
    );
    final negatives = _loadLogoNegatives([
      for (final row in rows) row[WorksSchema.colId] as String,
    ]);
    return [
      for (final row in rows)
        (
          work: _mapWorkRow(row, negatives[row[WorksSchema.colId]]),
          variantCount: row['variant_count'] as int,
          sampleRelativePath: row['sample_path'] as String,
        ),
    ];
  }

  /// 分批读取未删除的版本路径，避免为目录和数量解码完整媒体信息。
  Map<String, List<ReviewVariantPath>> getReviewPathsByWorkIds(
    List<String> ids,
  ) {
    final paths = <String, List<ReviewVariantPath>>{};
    const owner = MediaVariantsSchema.colWorkId;
    const path = MediaVariantsSchema.colRelativePath;
    for (final chunk in _idBatches(ids)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = _lib.engine.selectRepeated(
        'SELECT $owner, ${MediaVariantsSchema.colSourceId}, $path, ${MediaVariantsSchema.colFileName} '
        'FROM ${MediaVariantsSchema.table} WHERE $owner IN ($placeholders) '
        'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL '
        'ORDER BY $owner, $path, ${MediaVariantsSchema.colId};',
        chunk,
      );
      for (final row in rows) {
        (paths[row.columnAt(0) as String] ??= []).add((
          sourceId: row.columnAt(1) as String,
          relativePath: row.columnAt(2) as String,
          fileName: row.columnAt(3) as String,
        ));
      }
    }
    return paths;
  }

  @override
  Future<Map<String, List<SupplementaryVariant>>> getSupplementaryByWorkIds(
    List<String> workIds,
  ) => readCommitted(() {
    final out = <String, List<SupplementaryVariant>>{};
    const owner = MediaVariantsSchema.colWorkId;
    for (final chunk in _idBatches(workIds)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      // 先选出本批有效特典，按归属和分集一起匹配，避免为每个正片版本单独查询。
      // 音乐和扫图没有有效分集时仍可编辑。每批最多绑定两组各四百个作品标识。
      final rows = _lib.engine.selectRepeated(
        '''
SELECT v.* FROM ${MediaVariantsSchema.table} v
WHERE v.$owner IN ($placeholders)
  AND v.${MediaVariantsSchema.colDeletedAtMs} IS NULL
  AND (v.${MediaVariantsSchema.colAssetKind} IN (?, ?) OR
    (v.$owner, v.${MediaVariantsSchema.colEpisodeId}) IN (
    SELECT e.${EpisodesSchema.colWorkId}, e.${EpisodesSchema.colId}
    FROM ${EpisodesSchema.table} e
    WHERE e.${EpisodesSchema.colWorkId} IN ($placeholders)
      AND e.${EpisodesSchema.colDeletedAtMs} IS NULL
      AND e.${EpisodesSchema.colCategory} = ?
  ))
ORDER BY v.$owner, v.rowid;
''',
        [
          ...chunk,
          AssetKind.cdAlbum.name,
          AssetKind.scanGallery.name,
          ...chunk,
          EpisodeCategory.extra.name,
        ],
      );
      final variants = [for (final row in rows) _mapVariantRow(row)];
      final episodes = _lib.episodes.findByIds([
        for (final v in variants)
          if (v.episodeId case final id?) EpisodeId.trusted(id),
      ]);
      final byId = {
        for (final ep in episodes.values) ep.id.value: _mapEpisode(ep),
      };
      for (final variant in variants) {
        final episode = byId[variant.episodeId];
        final owned = episode?.workId == variant.workId ? episode : null;
        if (variant.assetKind == AssetKind.video &&
            owned?.category != EpisodeCategory.extra) {
          continue;
        }
        (out[variant.workId] ??= []).add((variant: variant, episode: owned));
      }
    }
    return out;
  });

  @override
  Future<List<String>> getOtherWorkPaths(
    String sourceId,
    String workId, {
    String? containing,
  }) => readCommitted(
    () => _otherWorkPaths(sourceId, workId, containing: containing),
  );

  List<String> _otherWorkPaths(
    String sourceId,
    String workId, {
    String? containing,
  }) {
    final filter = containing == null
        ? ''
        : ' AND instr(${MediaVariantsSchema.colRelativePath}, ?) > 0';
    final rows = _lib.engine.select(
      'SELECT ${MediaVariantsSchema.colRelativePath} FROM ${MediaVariantsSchema.table} '
      'WHERE ${MediaVariantsSchema.colSourceId} = ? '
      'AND ${MediaVariantsSchema.colWorkId} <> ? '
      'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL$filter;',
      [sourceId, workId, ?containing],
    );
    return [
      for (final row in rows)
        row[MediaVariantsSchema.colRelativePath] as String,
    ];
  }

  @override
  Future<List<MediaVariant>> getVariantsBySource(String sourceId) =>
      readCommitted(() {
        final rs = _lib.engine.select(
          'SELECT * FROM ${MediaVariantsSchema.table} '
          'WHERE ${MediaVariantsSchema.colSourceId} = ? '
          'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL;',
          <Object?>[sourceId],
        );
        return <MediaVariant>[for (final row in rs) _mapVariantRow(row)];
      });

  @override
  Future<Set<String>> getUnmappedVideoIds(String sourceId) => readCommitted(() {
    final rows = _lib.engine.selectRepeated(
      '''
SELECT v.${MediaVariantsSchema.colId}
FROM ${MediaVariantsSchema.table} v
WHERE v.${MediaVariantsSchema.colSourceId}=?
  AND v.${MediaVariantsSchema.colAssetKind}=?
  AND v.${MediaVariantsSchema.colMappingLocked}=0
  AND v.${MediaVariantsSchema.colWorkLocked}=0
  AND v.${MediaVariantsSchema.colScopeLocked}=0
  AND v.${MediaVariantsSchema.colDeletedAtMs} IS NULL
  AND NOT EXISTS (
    SELECT 1 FROM ${EpisodesSchema.table} e
    WHERE e.${EpisodesSchema.colId}=v.${MediaVariantsSchema.colEpisodeId}
      AND e.${EpisodesSchema.colWorkId}=v.${MediaVariantsSchema.colWorkId}
      AND e.${EpisodesSchema.colDeletedAtMs} IS NULL
  );
''',
      [sourceId, AssetKind.video.name],
    );
    return {for (final row in rows) row[MediaVariantsSchema.colId] as String};
  });

  @override
  Future<List<SeriesVideoPath>> getSeriesVideoPaths() => readCommitted(() {
    final rows = _lib.engine.selectRepeated(
      '''
SELECT ${MediaVariantsSchema.colId}, ${MediaVariantsSchema.colWorkId},
       ${MediaVariantsSchema.colSourceId}, ${MediaVariantsSchema.colRelativePath}
FROM ${MediaVariantsSchema.table}
WHERE ${MediaVariantsSchema.colDeletedAtMs} IS NULL
  AND ${MediaVariantsSchema.colAssetKind} NOT IN (?, ?);
''',
      [AssetKind.cdAlbum.name, AssetKind.scanGallery.name],
    );
    return [
      for (final row in rows)
        (
          id: row.columnAt(0) as String,
          workId: row.columnAt(1) as String,
          sourceId: row.columnAt(2) as String,
          relativePath: row.columnAt(3) as String,
        ),
    ];
  });

  @override
  Future<List<MediaVariant>> getAllVariants() => readCommitted(() {
    // 只读取领域对象需要的列。默认值由 _mapVariantRow 还原，避免为每条
    // 普通视频跨 SQLite 边界重复分配枚举名、解析空字幕数组。
    final rs = _lib.engine.select(
      '''
SELECT ${MediaVariantsSchema.colId}, ${MediaVariantsSchema.colWorkId},
       ${MediaVariantsSchema.colEpisodeId}, ${MediaVariantsSchema.colSourceId},
       ${MediaVariantsSchema.colRelativePath}, ${MediaVariantsSchema.colRemoteFileId},
       ${MediaVariantsSchema.colFileName}, ${MediaVariantsSchema.colFileSize},
       NULLIF(${MediaVariantsSchema.colAssetKind}, ?) AS ${MediaVariantsSchema.colAssetKind},
       ${MediaVariantsSchema.colReleaseGroup}, ${MediaVariantsSchema.colSubtitleGroup},
       ${MediaVariantsSchema.colVideoCodec}, ${MediaVariantsSchema.colBitDepth},
       ${MediaVariantsSchema.colResolution}, ${MediaVariantsSchema.colAudioCodec},
       NULLIF(${MediaVariantsSchema.colExternalSubtitlesJson}, '[]') AS ${MediaVariantsSchema.colExternalSubtitlesJson},
       ${MediaVariantsSchema.colMappingLocked}, ${MediaVariantsSchema.colWorkLocked},
       NULLIF(${MediaVariantsSchema.colAssetScope}, ?) AS ${MediaVariantsSchema.colAssetScope},
       ${MediaVariantsSchema.colScopeLocked}
FROM ${MediaVariantsSchema.table}
WHERE ${MediaVariantsSchema.colDeletedAtMs} IS NULL;
''',
      [AssetKind.video.name, SupplementaryAssetScope.workExclusive.name],
    );
    return <MediaVariant>[for (final row in rs) _mapVariantRow(row)];
  });

  // 待复核候选与源条目修剪实现。

  @override
  Future<void> saveScrapeCandidates(
    String workId,
    List<ScrapeCandidateSummary> candidates,
  ) => _writeInOrder(() {
    final snapshot = List<ScrapeCandidateSummary>.of(candidates);
    _writeCandidates(
      workId,
      () => _replaceCandidates(workId, snapshot, _nowMs()),
    );
  });

  void _replaceCandidates(
    String workId,
    List<ScrapeCandidateSummary> candidates,
    int now,
  ) {
    final typedWorkId = WorkId.trusted(workId);
    if (candidates.isEmpty) {
      _cache.scrapeCandidates.clearForWork(typedWorkId);
      return;
    }
    final records = <ScrapeCandidateRecord>[
      for (final c in candidates)
        ScrapeCandidateRecord(
          workId: typedWorkId,
          rank: c.rank,
          tmdbId: c.tmdbId,
          mediaType: c.mediaType,
          title: c.title,
          originalTitle: c.originalTitle,
          year: c.year,
          posterPath: c.posterPath,
          score: c.score,
          reasons: c.reasons,
          episodeCount: c.episodeCount,
          cachedAtMs: now,
        ),
    ];
    _cache.scrapeCandidates.replaceForWork(typedWorkId, records);
  }

  /// 折叠状态只显示候选数量。按作品和排名的覆盖索引分批统计，展开时再解码详情。
  Future<Map<String, int>> getReviewCandidateCounts(
    List<String> workIds,
  ) => readCommitted(() {
    final counts = <String, int>{};
    const owner = ScrapeCandidatesSchema.colWorkId;
    for (final batch in _idBatches(workIds)) {
      final placeholders = List.filled(batch.length, '?').join(',');
      final rows = _cache.engine.selectRepeated(
        'SELECT $owner, COUNT(*) AS total FROM ${ScrapeCandidatesSchema.table} '
        'WHERE $owner IN ($placeholders) GROUP BY $owner;',
        batch,
      );
      for (final row in rows) {
        final id = row[owner] as String;
        if (!_failed.candidates.contains(id)) {
          counts[id] = row['total'] as int;
        }
      }
    }
    return counts;
  });

  @override
  Future<List<ScrapeCandidateSummary>> getScrapeCandidates(String workId) =>
      readCommitted(() {
        if (_failed.candidates.contains(workId)) {
          return const <ScrapeCandidateSummary>[];
        }
        final records = _cache.scrapeCandidates.listByWork(
          WorkId.trusted(workId),
        );
        return <ScrapeCandidateSummary>[
          for (final r in records)
            ScrapeCandidateSummary(
              workId: r.workId.value,
              tmdbId: r.tmdbId,
              mediaType: r.mediaType,
              title: r.title,
              originalTitle: r.originalTitle,
              year: r.year,
              episodeCount: r.episodeCount,
              posterPath: r.posterPath,
              score: r.score,
              rank: r.rank,
              reasons: r.reasons,
            ),
        ];
      });

  @override
  Future<void> clearScrapeCandidates(String workId) => _writeInOrder(() {
    _writeCandidates(
      workId,
      () => _cache.scrapeCandidates.clearForWork(WorkId.trusted(workId)),
    );
  });

  @override
  Future<void> pruneStaleSourceEntries({
    required MediaSource source,
    required List<MediaVariant> variantsBeforeScan,
    required Set<String> activeWorkIds,
    required Set<String> activeVariantIds,
    List<String> scopedRoots = const [],
    bool Function()? isCancelled,
  }) async {
    final normalizedRoots = scopedRoots
        .map(
          (r) =>
              r.trim().replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), ''),
        )
        .where((r) => r.isNotEmpty)
        .toList(growable: false);

    bool inScope(String relativePath) {
      if (normalizedRoots.isEmpty) return true;
      final norm = relativePath
          .trim()
          .replaceAll('\\', '/')
          .replaceAll(RegExp(r'^/+|/+$'), '');
      return normalizedRoots.any(
        (root) => norm == root || norm.startsWith('$root/'),
      );
    }

    final candidates = <String, MediaVariant>{
      for (final v in variantsBeforeScan)
        if (v.sourceId == source.id && inScope(v.relativePath)) v.id: v,
    };
    if (candidates.isEmpty || (isCancelled?.call() ?? false)) return;

    await runInTransaction(() async {
      if (!source.hasSameConnection(await findSourceById(source.id))) return;
      // 扫描中的忽略变更同样受保护，主动移出的作品由移除事务单独处理。
      final ignored = IgnoredSourcePaths(
        source,
        await getIgnoredFolders(source.id),
      );
      final staleVariantIds = <String>[];
      final affectedWorks = <String>{};
      final orphanCandidates = <(String, String)>{};
      final ids = candidates.keys.toList(growable: false);
      const chunkSize = 400;
      for (var i = 0; i < ids.length; i += chunkSize) {
        final end = i + chunkSize < ids.length ? i + chunkSize : ids.length;
        final chunk = ids.sublist(i, end);
        final placeholders = List<String>.filled(chunk.length, '?').join(', ');
        final rows = _lib.engine.select(
          'SELECT * FROM ${MediaVariantsSchema.table} '
          'WHERE ${MediaVariantsSchema.colId} IN ($placeholders) '
          'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL;',
          chunk,
        );
        for (final row in rows) {
          final current = _mapVariantRow(row);
          final before = candidates[current.id]!;
          if (ignored.contains(current.relativePath)) continue;
          if (activeVariantIds.contains(current.id)) {
            // 重新归组可能已把同一文件移交给新卡，只核查原卡失去的关联。
            if (current.sourceId != before.sourceId ||
                current.relativePath != before.relativePath ||
                !activeWorkIds.contains(current.workId) ||
                (current.workId == before.workId &&
                    current.episodeId == before.episodeId)) {
              continue;
            }
          } else {
            if (!before.hasSameScanIdentity(current)) continue;
            staleVariantIds.add(current.id);
          }
          affectedWorks.add(before.workId);
          if (before.episodeId != null) {
            orphanCandidates.add((before.workId, before.episodeId!));
          }
        }
      }
      if (affectedWorks.isEmpty || (isCancelled?.call() ?? false)) return;
      if (staleVariantIds.isNotEmpty) {
        await deleteMediaVariantsBatch(staleVariantIds);
      }

      // 跨目录、跨源共用的分集仍有其他实体文件时保留。无关作品及其空分集不参与清理。
      final episodeIds = orphanCandidates.toList(growable: false);
      for (var i = 0; i < episodeIds.length; i += chunkSize) {
        final end = i + chunkSize < episodeIds.length
            ? i + chunkSize
            : episodeIds.length;
        final chunk = episodeIds.sublist(i, end);
        final placeholders = List<String>.filled(
          chunk.length,
          '(?,?)',
        ).join(', ');
        _writeLibrarySql(
          'DELETE FROM ${EpisodesSchema.table} '
          'WHERE (${EpisodesSchema.colWorkId}, ${EpisodesSchema.colId}) IN (VALUES $placeholders) '
          'AND ${EpisodesSchema.colDeletedAtMs} IS NULL '
          'AND NOT EXISTS (SELECT 1 FROM ${MediaVariantsSchema.table} '
          'WHERE ${MediaVariantsSchema.colEpisodeId} = ${EpisodesSchema.table}.${EpisodesSchema.colId} '
          'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL);',
          [
            for (final (owner, episode) in chunk) ...[owner, episode],
          ],
          const <String>{EpisodesSchema.table},
        );
      }
      final workIds = affectedWorks
          .difference(activeWorkIds)
          .toList(growable: false);
      for (var i = 0; i < workIds.length; i += chunkSize) {
        final end = i + chunkSize < workIds.length
            ? i + chunkSize
            : workIds.length;
        final chunk = workIds.sublist(i, end);
        final placeholders = List<String>.filled(chunk.length, '?').join(', ');
        _writeLibrarySql(
          'DELETE FROM ${WorksSchema.table} '
          'WHERE ${WorksSchema.colId} IN ($placeholders) '
          'AND ${WorksSchema.colDeletedAtMs} IS NULL '
          'AND NOT EXISTS (SELECT 1 FROM ${MediaVariantsSchema.table} '
          'WHERE ${MediaVariantsSchema.colWorkId} = ${WorksSchema.table}.${WorksSchema.colId} '
          'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL);',
          chunk,
          const <String>{
            WorksSchema.table,
            EpisodesSchema.table,
            MediaVariantsSchema.table,
          },
        );
      }
    });
  }

  // 播放记录、忽略目录与系列分组实现。

  @override
  Future<List<EpisodeWatchResult>> markEpisodesWatched(
    String workId, {
    String? episodeId,
    EpisodeWatchTarget? expected,
  }) async {
    _requireSynchronousRelationEdit();
    late final List<EpisodeWatchResult> result;
    await _writeInOrder(() {
      final work = _lib.works.findById(WorkId.trusted(workId));
      if (work == null || work.isDeleted) throw StateError('作品已不存在');
      final now = _nowMs();
      final records = _user.playbackRecords;
      final episodes = _readEpisodes(workId);
      final variants = _readVariants(workId);
      final sources = {
        for (final source in _lib.mediaSources.listAll())
          if (!source.isDeleted) source.id.value: _mapMediaSource(source),
      };
      result = _user.engine.runTransaction((tx) {
        final plan = prepareWatchedEpisodes(
          work: work,
          episodes: episodes,
          variants: variants,
          sources: sources,
          history: _readPlaybacksByWork(workId),
          records: records,
          nowMs: now,
          episodeId: episodeId,
          expected: expected,
        );
        records.upsertBatchInTx(
          tx,
          plan
              .where((entry) => entry.changed)
              .map((entry) => _playbackEntity(entry.record, now)),
        );
        return plan;
      });
    });
    return result;
  }

  @override
  Future<void> recordPlayback(PlaybackRecord record) async {
    _user.playbackRecords.upsert(_playbackEntity(record, _nowMs()));
  }

  PlaybackRecordEntity _playbackEntity(PlaybackRecord record, int now) =>
      PlaybackRecordEntity(
        id: record.id,
        canonicalKey:
            '${record.workId}:${record.episodeId}:${record.variantId}',
        workId: WorkId.trusted(record.workId),
        episodeId: EpisodeId.trusted(record.episodeId),
        variantId: VariantId.trusted(record.variantId),
        seasonNumber: record.seasonNumber,
        episodeNumber: record.episodeNumber,
        episodeTitle: record.episodeTitle,
        sourceKind: record.sourceType,
        playedAtMs: record.playedAt.toUtc().millisecondsSinceEpoch,
        positionSeconds: record.positionSeconds,
        durationSeconds: record.durationSeconds,
        isCompleted: record.isCompleted,
        updatedAtMs: now,
        sourceDeviceId: sourceDeviceId,
      );

  @override
  bool migrateWorkPlaybackHistory({
    required String sourceWorkId,
    required Map<String, Map<String, Episode?>> movedVariantEpisodesByTarget,
    required bool sourceRetired,
  }) => _user.engine.runTransaction(
    (tx) => _migrateHistory(
      tx,
      sourceWorkId: sourceWorkId,
      movedVariantEpisodesByTarget: movedVariantEpisodesByTarget,
      sourceRetired: sourceRetired,
    ),
  );

  bool _migrateHistory(
    SqliteTransaction tx, {
    required String sourceWorkId,
    required Map<String, Map<String, Episode?>> movedVariantEpisodesByTarget,
    required bool sourceRetired,
  }) {
    final targetByVariant = <String, ({String workId, Episode? episode})>{};
    for (final target in movedVariantEpisodesByTarget.entries) {
      if (sourceWorkId == target.key) {
        throw ArgumentError('播放记录迁移的源作品与目标作品不能相同');
      }
      for (final variant in target.value.entries) {
        if (targetByVariant.containsKey(variant.key) ||
            (variant.value != null && variant.value!.workId != target.key)) {
          throw ArgumentError('播放记录迁移的目标归属不一致');
        }
        targetByVariant[variant.key] = (
          workId: target.key,
          episode: variant.value,
        );
      }
    }

    final targetsByWork = <String, Map<String, PlaybackRecord>>{};
    for (final targetWorkId in movedVariantEpisodesByTarget.keys) {
      final targets = <String, PlaybackRecord>{};
      for (final record in _readPlaybacksByWork(targetWorkId)) {
        targets.putIfAbsent(record.episodeId, () => record);
      }
      targetsByWork[targetWorkId] = targets;
    }
    var complete = true;
    final now = _nowMs();
    for (final record in _readPlaybacksByWork(sourceWorkId)) {
      final destination = targetByVariant[record.variantId];
      if (destination == null) {
        if (sourceRetired) complete = false;
        continue;
      }
      final targetWorkId = destination.workId;
      final targets = targetsByWork[targetWorkId]!;
      final episode = destination.episode;
      final audio =
          episode == null &&
          record.episodeId.startsWith(PlaybackRecord.audioEpisodePrefix);
      if (episode == null && !audio) {
        complete = false;
        continue;
      }
      final episodeId = episode?.id ?? record.episodeId;
      final existing = targets[episodeId];
      // 延续播放器按分集/音轨记录最新进度的规则，不创建额外的进度主键。
      if (existing == null || record.playedAt.isAfter(existing.playedAt)) {
        final moved = PlaybackRecord(
          id:
              existing?.id ??
              _user.playbackRecords.availableRecordId(
                audio
                    ? 'cd::$targetWorkId::${episodeId.substring(PlaybackRecord.audioEpisodePrefix.length)}'
                    : '$targetWorkId::$episodeId',
                workId: WorkId.trusted(targetWorkId),
                episodeId: EpisodeId.trusted(episodeId),
              ),
          workId: targetWorkId,
          episodeId: episodeId,
          variantId: record.variantId,
          seasonNumber: episode?.seasonNumber ?? record.seasonNumber,
          episodeNumber: episode == null
              ? record.episodeNumber
              : episode.episodeNumber,
          episodeTitle: episode?.title ?? record.episodeTitle,
          sourceType: record.sourceType,
          playedAt: record.playedAt,
          positionSeconds: record.positionSeconds,
          durationSeconds: record.durationSeconds,
          isCompleted: record.isCompleted,
        );
        _user.playbackRecords.upsertInTx(tx, _playbackEntity(moved, now));
        targets[episodeId] = moved;
      }
      // 仅在目标记录可靠写入（或已有较新记录）后保留源记录墓碑。
      _user.playbackRecords.softDelete(
        record.id,
        deletedAtMs: now,
        sourceDeviceId: sourceDeviceId,
      );
    }
    return complete;
  }

  @override
  Future<List<PlaybackRecord>> getPlaybackHistory({int limit = 100}) async {
    return <PlaybackRecord>[
      for (final e in _user.playbackRecords.listRecent(limit: limit))
        _mapPlayback(e),
    ];
  }

  @override
  Future<List<PlaybackRecord>> getPlaybacksByWork(String workId) async =>
      _readPlaybacksByWork(workId);

  @override
  Future<Map<String, PlaybackRecord>> getSharedVideoPlaybacks(
    Map<String, String> episodeOwners,
  ) async {
    const table = PlaybackRecordsSchema.table;
    const audio = PlaybackRecord.audioEpisodePrefix;
    final result = <String, PlaybackRecord>{};
    final ids = episodeOwners.keys
        .where((id) => !id.startsWith(audio))
        .toList();
    // 旧音频记录可能只有主键带音频前缀，在选取最新一行之前排除。
    for (final batch in _idBatches(ids)) {
      final values = List.filled(batch.length, '(?, ?)').join(',');
      final rows = _user.engine.selectRepeated(
        '''
SELECT p.* FROM (
  WITH wanted(ep, owner) AS (VALUES $values)
  SELECT ep, owner FROM wanted
) w JOIN $table p ON p.rowid = (
  SELECT h.rowid FROM $table h
  WHERE h.${PlaybackRecordsSchema.colEpisodeId} = w.ep
    AND h.${PlaybackRecordsSchema.colWorkId} = w.owner
    AND h.${PlaybackRecordsSchema.colDeletedAtMs} IS NULL
    AND substr(h.${PlaybackRecordsSchema.colId}, 1, ?) <> ?
  ORDER BY h.${PlaybackRecordsSchema.colPlayedAtMs} DESC, h.rowid ASC LIMIT 1
);
''',
        [
          for (final id in batch) ...[id, episodeOwners[id]!],
          audio.length,
          audio,
        ],
      );
      for (final row in rows) {
        final record = _mapPlaybackRow(row);
        result[record.episodeId] = record;
      }
    }
    return result;
  }

  List<PlaybackRecord> _readPlaybacksByWork(String workId) {
    final rs = _user.engine.selectRepeated(
      'SELECT * FROM ${PlaybackRecordsSchema.table} '
      'WHERE ${PlaybackRecordsSchema.colWorkId} = ? '
      'AND ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL '
      'ORDER BY ${PlaybackRecordsSchema.colPlayedAtMs} DESC;',
      <Object?>[workId],
    );
    return <PlaybackRecord>[for (final row in rs) _mapPlaybackRow(row)];
  }

  @override
  Future<PlaybackRecord?> getLatestPlaybackForWork(String workId) async {
    final entity = _user.playbackRecords.findLatestByWork(
      WorkId.trusted(workId),
    );
    return entity == null ? null : _mapPlayback(entity);
  }

  @override
  Future<void> deletePlaybackRecord(String recordId) async {
    _user.playbackRecords.softDeleteActiveIds(
      {recordId},
      deletedAtMs: _nowMs(),
      sourceDeviceId: sourceDeviceId,
    );
  }

  @override
  Future<void> clearPlaybackHistory({String? workId}) async {
    if (workId == null) {
      _user.playbackRecords.clearAll(
        deletedAtMs: _nowMs(),
        sourceDeviceId: sourceDeviceId,
      );
      return;
    }
    _requireSynchronousRelationEdit();
    await _writeInOrder(() {
      final ids = _user.engine.selectRepeated(
        'SELECT ${PlaybackRecordsSchema.colId} FROM ${PlaybackRecordsSchema.table} '
        'WHERE ${PlaybackRecordsSchema.colWorkId} = ? AND ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL;',
        [workId],
      );
      _user.playbackRecords.softDeleteActiveIds(
        {for (final row in ids) row[PlaybackRecordsSchema.colId] as String},
        deletedAtMs: _nowMs(),
        sourceDeviceId: sourceDeviceId,
      );
    });
  }

  @override
  Future<void> addIgnoredFolder(String sourceId, String relativePath) =>
      _writeInOrder(() {
        _writeIgnoredFolder(sourceId, relativePath, _nowMs());
      });

  void _writeIgnoredFolder(String sourceId, String relativePath, int now) {
    final normalized = relativePath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty) return;
    final id = '$sourceId::$normalized';
    _runAtomicLibraryWrite((exec) {
      exec(
        '''
INSERT INTO ${IgnoredFoldersSchema.table} (
  ${IgnoredFoldersSchema.colId},
  ${IgnoredFoldersSchema.colCanonicalKey},
  ${IgnoredFoldersSchema.colSourceId},
  ${IgnoredFoldersSchema.colRelativePath},
  ${IgnoredFoldersSchema.colCreatedAtMs},
  ${IgnoredFoldersSchema.colUpdatedAtMs},
  ${IgnoredFoldersSchema.colSourceDeviceId},
  ${IgnoredFoldersSchema.colDeletedAtMs}
) VALUES (?, ?, ?, ?, ?, ?, ?, NULL)
ON CONFLICT(${IgnoredFoldersSchema.colId}) DO UPDATE SET
  ${IgnoredFoldersSchema.colCanonicalKey} = excluded.${IgnoredFoldersSchema.colCanonicalKey},
  ${IgnoredFoldersSchema.colSourceId} = excluded.${IgnoredFoldersSchema.colSourceId},
  ${IgnoredFoldersSchema.colRelativePath} = excluded.${IgnoredFoldersSchema.colRelativePath},
  ${IgnoredFoldersSchema.colUpdatedAtMs} = excluded.${IgnoredFoldersSchema.colUpdatedAtMs},
  ${IgnoredFoldersSchema.colSourceDeviceId} = excluded.${IgnoredFoldersSchema.colSourceDeviceId},
  ${IgnoredFoldersSchema.colDeletedAtMs} = NULL;
''',
        <Object?>[id, id, sourceId, normalized, now, now, sourceDeviceId],
        const <String>{IgnoredFoldersSchema.table},
      );
    });
  }

  @override
  Future<List<String>> getIgnoredFolders(String sourceId) =>
      readCommitted(() => _readIgnoredFolders(sourceId));

  List<String> _readIgnoredFolders(String sourceId) {
    final rows = _lib.engine.selectRepeated(
      'SELECT ${IgnoredFoldersSchema.colRelativePath} FROM ${IgnoredFoldersSchema.table} '
      'WHERE ${IgnoredFoldersSchema.colSourceId} = ? AND ${IgnoredFoldersSchema.colDeletedAtMs} IS NULL '
      'ORDER BY ${IgnoredFoldersSchema.colRelativePath};',
      [sourceId],
    );
    return [
      for (final row in rows)
        row[IgnoredFoldersSchema.colRelativePath] as String,
    ];
  }

  @override
  Future<void> removeIgnoredFolder(String sourceId, String relativePath) =>
      _writeInOrder(() {
        final normalized = relativePath.trim().replaceAll('\\', '/');
        if (normalized.isEmpty) return;
        final now = _nowMs();
        _writeLibrarySql(
          '''
UPDATE ${IgnoredFoldersSchema.table}
SET ${IgnoredFoldersSchema.colDeletedAtMs} = ?,
    ${IgnoredFoldersSchema.colUpdatedAtMs} = ?,
    ${IgnoredFoldersSchema.colSourceDeviceId} = ?
WHERE ${IgnoredFoldersSchema.colSourceId} = ?
  AND ${IgnoredFoldersSchema.colRelativePath} = ?
  AND ${IgnoredFoldersSchema.colDeletedAtMs} IS NULL;
''',
          <Object?>[now, now, sourceDeviceId, sourceId, normalized],
          const <String>{IgnoredFoldersSchema.table},
        );
      });

  @override
  Future<void> upsertSeriesGroup(SeriesGroup group) => _writeInOrder(() {
    final existing = _lib.seriesGroups.findById(
      SeriesGroupId.trusted(group.id),
      includeDeleted: true,
    );
    final canonicalKey =
        existing?.canonicalKey ??
        (group.tmdbCollectionId != null
            ? 'tmdb_col:${group.tmdbCollectionId}'
            : 'series:${group.id}');
    _runAtomicLibraryWrite((exec) {
      exec(
        '''
INSERT INTO ${SeriesGroupsSchema.table} (
  ${SeriesGroupsSchema.colId},
  ${SeriesGroupsSchema.colCanonicalKey},
  ${SeriesGroupsSchema.colTitle},
  ${SeriesGroupsSchema.colTmdbCollectionId},
  ${SeriesGroupsSchema.colRootFolderHint},
  ${SeriesGroupsSchema.colCreatedAtMs},
  ${SeriesGroupsSchema.colUpdatedAtMs},
  ${SeriesGroupsSchema.colSourceDeviceId},
  ${SeriesGroupsSchema.colDeletedAtMs}
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)
ON CONFLICT(${SeriesGroupsSchema.colId}) DO UPDATE SET
  ${SeriesGroupsSchema.colCanonicalKey} = excluded.${SeriesGroupsSchema.colCanonicalKey},
  ${SeriesGroupsSchema.colTitle} = excluded.${SeriesGroupsSchema.colTitle},
  ${SeriesGroupsSchema.colTmdbCollectionId} = excluded.${SeriesGroupsSchema.colTmdbCollectionId},
  ${SeriesGroupsSchema.colRootFolderHint} = excluded.${SeriesGroupsSchema.colRootFolderHint},
  ${SeriesGroupsSchema.colCreatedAtMs} = excluded.${SeriesGroupsSchema.colCreatedAtMs},
  ${SeriesGroupsSchema.colUpdatedAtMs} = excluded.${SeriesGroupsSchema.colUpdatedAtMs},
  ${SeriesGroupsSchema.colSourceDeviceId} = excluded.${SeriesGroupsSchema.colSourceDeviceId},
  ${SeriesGroupsSchema.colDeletedAtMs} = NULL;
''',
        <Object?>[
          group.id,
          canonicalKey,
          group.title,
          group.tmdbCollectionId,
          group.rootFolderHint,
          group.createdAt.toUtc().millisecondsSinceEpoch,
          group.updatedAt.toUtc().millisecondsSinceEpoch,
          sourceDeviceId,
        ],
        const <String>{SeriesGroupsSchema.table},
      );
    });
  });

  @override
  Future<SeriesGroup?> findSeriesGroupById(String seriesId) =>
      readCommitted(() {
        final rec = _lib.seriesGroups.findById(SeriesGroupId.trusted(seriesId));
        return rec == null ? null : _mapSeriesGroup(rec);
      });

  @override
  Future<List<SeriesGroup>> getAllSeriesGroups() => readCommitted(() {
    return <SeriesGroup>[
      for (final rec in _lib.seriesGroups.listAll()) _mapSeriesGroup(rec),
    ];
  });

  @override
  Future<void> deleteSeriesGroup(String seriesId) => _writeInOrder(() {
    _runAtomicLibraryWrite((exec) {
      exec(
        'UPDATE ${WorksSchema.table} '
        'SET ${WorksSchema.colSeriesId} = NULL, '
        '${WorksSchema.colSeriesOrder} = NULL, '
        '${WorksSchema.colSeriesLabel} = NULL, '
        '${WorksSchema.colSeriesLocked} = 0 '
        'WHERE ${WorksSchema.colSeriesId} = ?;',
        <Object?>[seriesId],
        const <String>{WorksSchema.table},
      );
      exec(
        'DELETE FROM ${SeriesGroupsSchema.table} '
        'WHERE ${SeriesGroupsSchema.colId} = ?;',
        <Object?>[seriesId],
        const <String>{SeriesGroupsSchema.table},
      );
    });
  });

  // 数据模型映射辅助工具。

  static Iterable<List<String>> _idBatches(List<String> ids) sync* {
    const size = 400;
    final unique = ids.toSet().toList(growable: false);
    for (var i = 0; i < unique.length; i += size) {
      yield unique.sublist(i, (i + size).clamp(0, unique.length));
    }
  }

  Map<String, ArtworkNegativeCacheRecord> _loadLogoNegatives([
    List<String>? ids,
  ]) {
    final out = <String, ArtworkNegativeCacheRecord>{};
    final batches = ids == null ? const [<String>[]] : _idBatches(ids);
    for (final batch in batches) {
      final where = batch.isEmpty
          ? ''
          : ' AND ${ArtworkNegativeCacheSchema.colWorkId} IN (${List.filled(batch.length, '?').join(',')})';
      final rs = _cache.engine.selectRepeated(
        'SELECT * FROM ${ArtworkNegativeCacheSchema.table} '
        'WHERE ${ArtworkNegativeCacheSchema.colSlot} = ?$where;',
        [ArtworkSlot.logo.name, ...batch],
      );
      for (final row in rs) {
        final workId = row[ArtworkNegativeCacheSchema.colWorkId] as String;
        if (_failed.logos.contains(workId)) continue;
        out[workId] = ArtworkNegativeCacheRecord(
          workId: WorkId.trusted(workId),
          slot: ArtworkSlot.logo,
          negativeUntilMs:
              row[ArtworkNegativeCacheSchema.colNegativeUntilMs] as int? ?? 0,
          probedSourceMask:
              row[ArtworkNegativeCacheSchema.colProbedSourceMask] as int? ?? 0,
          updatedAtMs:
              row[ArtworkNegativeCacheSchema.colUpdatedAtMs] as int? ?? 0,
        );
      }
    }
    final pending = _currentTx?.pendingLogos;
    if (pending != null && pending.isNotEmpty) {
      for (final id in ids ?? pending.keys) {
        if (!pending.containsKey(id)) continue;
        final record = pending[id];
        if (record == null) {
          out.remove(id);
        } else {
          out[id] = record;
        }
      }
    }
    return out;
  }

  static String? _deriveWorkCanonicalKey(Work work) {
    if (work.tmdbId != null && work.tmdbMediaType != null) {
      final season = work.tmdbMediaType == TmdbMediaType.movie
          ? 0
          : (work.matchedSeason ?? 1);
      return 'tmdb:${work.tmdbMediaType!.name}:${work.tmdbId}:s$season';
    }
    if (work.bangumiId != null) {
      return 'bgm:${work.bangumiId}';
    }
    return null;
  }

  static MediaSource _mapMediaSource(MediaSourceRecord rec) {
    return MediaSource(
      id: rec.id.value,
      kind: rec.kind,
      label: rec.label,
      location: rec.location,
      username: rec.username,
      updatedAtMs: rec.updatedAtMs,
      createdAt: rec.createdAtMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(rec.createdAtMs)
          : null,
    );
  }

  static Work _mapWork(WorkRecord rec, ArtworkNegativeCacheRecord? logoNeg) {
    final artworks = ArtworkRefCodec.unpackWorkArtworks(
      posterRef: rec.posterRef,
      backdropRef: rec.backdropRef,
      portraitBackdropRef: rec.portraitBackdropRef,
      logoRef: rec.logoRef,
    );
    return Work(
      id: rec.id.value,
      tmdbId: rec.tmdbId,
      tmdbMediaType: rec.tmdbMediaType,
      bangumiId: rec.bangumiId,
      tvdbId: rec.tvdbId,
      matchedSeason: rec.matchedSeason,
      title: rec.title,
      originalTitle: rec.originalTitle,
      year: rec.year,
      overview: rec.overview,
      posterPath: artworks.posterPath,
      posterFallback: rec.posterFallback,
      bangumiPosterPath: rec.bangumiPosterPath,
      backdropPath: artworks.backdropPath,
      portraitBackdropPath: artworks.portraitBackdropPath,
      logoPath: artworks.logoPath,
      voteAverage: rec.voteAverage,
      bangumiScore: rec.bangumiScore,
      folderTmdbHint: rec.folderTmdbHint,
      isManualLocked: rec.isManualLocked,
      metadataLocked: rec.metadataLocked,
      posterLocked: artworks.posterLocked,
      backdropLocked: artworks.backdropLocked,
      portraitBackdropLocked: artworks.portraitBackdropLocked,
      logoLocked: artworks.logoLocked,
      logoNegativeUntil: logoNeg != null && logoNeg.negativeUntilMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(logoNeg.negativeUntilMs)
          : null,
      logoNegativeMask: logoNeg?.probedSourceMask ?? 0,
      scrapeStatus: rec.scrapeStatus,
      reviewReason: rec.reviewReason,
      seriesId: rec.seriesId?.value,
      seriesOrder: rec.seriesOrder,
      seriesLabel: rec.seriesLabel,
      seriesLocked: rec.seriesLocked,
    );
  }

  static Work _mapWorkRow(
    Map<String, Object?> row,
    ArtworkNegativeCacheRecord? logoNeg,
  ) {
    final posterRef = _decodeArtworkRef(row[WorksSchema.colPosterRefJson]);
    final backdropRef = _decodeArtworkRef(row[WorksSchema.colBackdropRefJson]);
    final portraitBackdropRef = _decodeArtworkRef(
      row[WorksSchema.colPortraitBackdropRefJson],
    );
    final logoRef = _decodeArtworkRef(row[WorksSchema.colLogoRefJson]);
    final artworks = ArtworkRefCodec.unpackWorkArtworks(
      posterRef: posterRef,
      backdropRef: backdropRef,
      portraitBackdropRef: portraitBackdropRef,
      logoRef: logoRef,
    );
    return Work(
      id: row[WorksSchema.colId] as String,
      tmdbId: row[WorksSchema.colTmdbId] as int?,
      tmdbMediaType: _parseOptionalMediaType(
        row[WorksSchema.colTmdbMediaType] as String?,
      ),
      bangumiId: row[WorksSchema.colBangumiId] as int?,
      tvdbId: row[WorksSchema.colTvdbId] as int?,
      matchedSeason: row[WorksSchema.colMatchedSeason] as int?,
      title: row[WorksSchema.colTitle] as String,
      originalTitle: row[WorksSchema.colOriginalTitle] as String?,
      year: row[WorksSchema.colYear] as int?,
      overview: row[WorksSchema.colOverview] as String?,
      posterPath: artworks.posterPath,
      posterFallback: row[WorksSchema.colPosterFallback] as String?,
      bangumiPosterPath: row[WorksSchema.colBangumiPosterPath] as String?,
      backdropPath: artworks.backdropPath,
      portraitBackdropPath: artworks.portraitBackdropPath,
      logoPath: artworks.logoPath,
      voteAverage: (row[WorksSchema.colVoteAverage] as num?)?.toDouble(),
      bangumiScore: (row[WorksSchema.colBangumiScore] as num?)?.toDouble(),
      folderTmdbHint: row[WorksSchema.colFolderTmdbHint] as int?,
      isManualLocked: (row[WorksSchema.colIsManualLocked] as int? ?? 0) != 0,
      metadataLocked: (row[WorksSchema.colMetadataLocked] as int? ?? 0) != 0,
      posterLocked: artworks.posterLocked,
      backdropLocked: artworks.backdropLocked,
      portraitBackdropLocked: artworks.portraitBackdropLocked,
      logoLocked: artworks.logoLocked,
      logoNegativeUntil: logoNeg != null && logoNeg.negativeUntilMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(logoNeg.negativeUntilMs)
          : null,
      logoNegativeMask: logoNeg?.probedSourceMask ?? 0,
      scrapeStatus: _parseScrapeStatus(
        row[WorksSchema.colScrapeStatus] as String?,
      ),
      reviewReason: row[WorksSchema.colReviewReason] as String?,
      seriesId: row[WorksSchema.colSeriesId] as String?,
      seriesOrder: row[WorksSchema.colSeriesOrder] as int?,
      seriesLabel: row[WorksSchema.colSeriesLabel] as String?,
      seriesLocked: (row[WorksSchema.colSeriesLocked] as int? ?? 0) != 0,
    );
  }

  static Episode _mapEpisode(EpisodeRecord rec) {
    return Episode(
      id: rec.id.value,
      workId: rec.workId.value,
      seasonNumber: rec.seasonNumber,
      episodeNumber: rec.episodeNumber,
      episodeNumberEnd: rec.episodeNumberEnd,
      category: rec.category,
      extraType: rec.extraType,
      title: rec.title,
      overview: rec.overview,
      stillPath: rec.stillPath,
    );
  }

  static Episode _mapEpisodeRow(Map<String, Object?> row) {
    return Episode(
      id: row[EpisodesSchema.colId] as String,
      workId: row[EpisodesSchema.colWorkId] as String,
      seasonNumber: row[EpisodesSchema.colSeasonNumber] as int,
      episodeNumber: row[EpisodesSchema.colEpisodeNumber] as int?,
      episodeNumberEnd: row[EpisodesSchema.colEpisodeNumberEnd] as int?,
      category: _parseEpisodeCategory(
        row[EpisodesSchema.colCategory] as String?,
      ),
      extraType: _parseOptionalExtraKind(
        row[EpisodesSchema.colExtraType] as String?,
      ),
      title: row[EpisodesSchema.colTitle] as String?,
      overview: row[EpisodesSchema.colOverview] as String?,
      stillPath: row[EpisodesSchema.colStillPath] as String?,
    );
  }

  static MediaVariant _mapVariant(MediaVariantRecord rec) {
    return MediaVariant(
      id: rec.id.value,
      workId: rec.workId.value,
      episodeId: rec.episodeId?.value,
      sourceId: rec.sourceId.value,
      relativePath: rec.relativePath,
      remoteFileId: rec.remoteFileId,
      fileName: rec.fileName,
      fileSize: rec.fileSize,
      assetKind: rec.assetKind,
      releaseGroup: rec.releaseGroup,
      subtitleGroup: rec.subtitleGroup,
      videoCodec: rec.videoCodec,
      bitDepth: rec.bitDepth,
      resolution: rec.resolution,
      audioCodec: rec.audioCodec,
      externalSubtitles: rec.externalSubtitles,
      mappingLocked: rec.mappingLocked,
      workLocked: rec.workLocked,
      assetScope: rec.assetScope,
      scopeLocked: rec.scopeLocked,
    );
  }

  static MediaVariant _mapVariantRow(Map<String, Object?> row) {
    return MediaVariant(
      id: row[MediaVariantsSchema.colId] as String,
      workId: row[MediaVariantsSchema.colWorkId] as String,
      episodeId: row[MediaVariantsSchema.colEpisodeId] as String?,
      sourceId: row[MediaVariantsSchema.colSourceId] as String,
      relativePath: row[MediaVariantsSchema.colRelativePath] as String,
      remoteFileId: row[MediaVariantsSchema.colRemoteFileId] as String?,
      fileName: row[MediaVariantsSchema.colFileName] as String,
      fileSize: row[MediaVariantsSchema.colFileSize] as int? ?? 0,
      assetKind: _parseAssetKind(
        row[MediaVariantsSchema.colAssetKind] as String?,
      ),
      releaseGroup: row[MediaVariantsSchema.colReleaseGroup] as String?,
      subtitleGroup: row[MediaVariantsSchema.colSubtitleGroup] as String?,
      videoCodec: row[MediaVariantsSchema.colVideoCodec] as String?,
      bitDepth: row[MediaVariantsSchema.colBitDepth] as String?,
      resolution: row[MediaVariantsSchema.colResolution] as String?,
      audioCodec: row[MediaVariantsSchema.colAudioCodec] as String?,
      externalSubtitles: _decodeStringList(
        row[MediaVariantsSchema.colExternalSubtitlesJson],
      ),
      mappingLocked:
          (row[MediaVariantsSchema.colMappingLocked] as int? ?? 0) != 0,
      workLocked: (row[MediaVariantsSchema.colWorkLocked] as int? ?? 0) != 0,
      assetScope: _parseScope(
        row[MediaVariantsSchema.colAssetScope] as String?,
      ),
      scopeLocked: (row[MediaVariantsSchema.colScopeLocked] as int? ?? 0) != 0,
    );
  }

  static SeriesGroup _mapSeriesGroup(SeriesGroupRecord rec) {
    return SeriesGroup(
      id: rec.id.value,
      title: rec.title,
      tmdbCollectionId: rec.tmdbCollectionId,
      rootFolderHint: rec.rootFolderHint,
      createdAt: DateTime.fromMillisecondsSinceEpoch(rec.createdAtMs),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(rec.updatedAtMs),
    );
  }

  static PlaybackRecord _mapPlayback(PlaybackRecordEntity e) {
    return PlaybackRecord(
      id: e.id,
      workId: e.workId.value,
      episodeId: e.episodeId.value,
      variantId: e.variantId.value,
      seasonNumber: e.seasonNumber,
      episodeNumber: e.episodeNumber,
      episodeTitle: e.episodeTitle,
      sourceType: e.sourceKind,
      playedAt: DateTime.fromMillisecondsSinceEpoch(e.playedAtMs),
      positionSeconds: e.positionSeconds,
      durationSeconds: e.durationSeconds,
      isCompleted: e.isCompleted,
    );
  }

  static PlaybackRecord _mapPlaybackRow(Map<String, Object?> row) {
    return PlaybackRecord(
      id: row[PlaybackRecordsSchema.colId] as String,
      workId: row[PlaybackRecordsSchema.colWorkId] as String,
      episodeId: row[PlaybackRecordsSchema.colEpisodeId] as String,
      variantId: row[PlaybackRecordsSchema.colVariantId] as String,
      seasonNumber: row[PlaybackRecordsSchema.colSeasonNumber] as int? ?? 1,
      episodeNumber: row[PlaybackRecordsSchema.colEpisodeNumber] as int?,
      episodeTitle: row[PlaybackRecordsSchema.colEpisodeTitle] as String? ?? '',
      sourceType: _parseMediaSourceKind(
        row[PlaybackRecordsSchema.colSourceKind] as String?,
      ),
      playedAt: DateTime.fromMillisecondsSinceEpoch(
        row[PlaybackRecordsSchema.colPlayedAtMs] as int? ?? 0,
      ),
      positionSeconds:
          row[PlaybackRecordsSchema.colPositionSeconds] as int? ?? 0,
      durationSeconds:
          row[PlaybackRecordsSchema.colDurationSeconds] as int? ?? 0,
      isCompleted:
          (row[PlaybackRecordsSchema.colIsCompleted] as int? ?? 0) != 0,
    );
  }

  static ArtworkRef? _decodeArtworkRef(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<Object?, Object?>) {
        final typed = <String, Object?>{
          for (final e in decoded.entries)
            if (e.key is String) e.key! as String: e.value,
        };
        return ArtworkRef.tryFromJson(typed);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  static List<String> _decodeStringList(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return const <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return List<String>.unmodifiable([
          for (final item in decoded)
            if (item is String && item.isNotEmpty) item,
        ]);
      }
    } catch (_) {
      return const <String>[];
    }
    return const <String>[];
  }

  static TmdbMediaType? _parseOptionalMediaType(String? raw) {
    for (final v in TmdbMediaType.values) {
      if (v.name == raw) return v;
    }
    return null;
  }

  static ScrapeStatus _parseScrapeStatus(String? raw) {
    for (final v in ScrapeStatus.values) {
      if (v.name == raw) return v;
    }
    return ScrapeStatus.unmatched;
  }

  static EpisodeCategory _parseEpisodeCategory(String? raw) {
    for (final v in EpisodeCategory.values) {
      if (v.name == raw) return v;
    }
    return EpisodeCategory.main;
  }

  static ExtraKind? _parseOptionalExtraKind(String? raw) {
    for (final v in ExtraKind.values) {
      if (v.name == raw) return v;
    }
    return null;
  }

  static AssetKind _parseAssetKind(String? raw) {
    for (final v in AssetKind.values) {
      if (v.name == raw) return v;
    }
    return AssetKind.video;
  }

  static SupplementaryAssetScope _parseScope(String? raw) {
    for (final v in SupplementaryAssetScope.values) {
      if (v.name == raw) return v;
    }
    return SupplementaryAssetScope.workExclusive;
  }

  static MediaSourceKind _parseMediaSourceKind(String? raw) {
    for (final v in MediaSourceKind.values) {
      if (v.name == raw) return v;
    }
    return MediaSourceKind.local;
  }
}
