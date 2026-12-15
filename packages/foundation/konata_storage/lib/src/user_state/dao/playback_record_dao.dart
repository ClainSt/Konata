import 'package:konata_contracts/konata_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../engine/konata_sqlite_engine.dart';
import '../../engine/row_codec.dart';
import '../../engine/sql_id_batch.dart';
import '../schema/playback_records_schema.dart';

/// `playback_records` 强类型持久化记录模型。
final class PlaybackRecordEntity {
  /// 创建播放历史记录。
  const PlaybackRecordEntity({
    required this.id,
    required this.workId,
    required this.episodeId,
    required this.variantId,
    required this.playedAtMs,
    this.canonicalKey,
    this.seasonNumber = 1,
    this.episodeNumber,
    this.episodeTitle = '',
    this.sourceKind = MediaSourceKind.local,
    this.positionSeconds = 0,
    this.durationSeconds = 0,
    this.isCompleted = false,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  /// 播放记录主键。
  final String id;

  /// 跨设备稳定规范键。
  final String? canonicalKey;

  /// 所属作品主键。
  final WorkId workId;

  /// 所属逻辑剧集主键。
  final EpisodeId episodeId;

  /// 物理版本主键。
  final VariantId variantId;

  /// 季号。
  final int seasonNumber;

  /// 集号。
  final int? episodeNumber;

  /// 单集标题快照。
  final String episodeTitle;

  /// 媒体源协议类型。
  final MediaSourceKind sourceKind;

  /// 播放时间戳（UTC 毫秒）。
  final int playedAtMs;

  /// 当前播放进度（秒）。
  final int positionSeconds;

  /// 视频总时长（秒）。
  final int durationSeconds;

  /// 是否已看完。
  final bool isCompleted;

  /// 最近更新时间（UTC 毫秒）。
  final int updatedAtMs;

  /// 最近修改设备标识。
  final String sourceDeviceId;

  /// 软删除墓碑时间戳（UTC 毫秒）。
  final int? deletedAtMs;

  /// 是否已软删除。
  bool get isDeleted => deletedAtMs != null;

  /// 投影为跨包只读续播摘要。
  PlaybackResumeView toResumeView() => PlaybackResumeView(
    workId: workId,
    episodeId: episodeId,
    variantId: variantId,
    positionSeconds: positionSeconds,
    durationSeconds: durationSeconds,
    completed: isCompleted,
    playedAtMs: playedAtMs,
  );
}

/// `playback_records` 标准 SQL 响应式 DAO。
final class PlaybackRecordDao {
  /// 创建播放记录 DAO。
  const PlaybackRecordDao(this._engine);

  final KonataSqliteEngine _engine;

  static const Set<String> _tables = <String>{PlaybackRecordsSchema.table};

  /// 新增或覆盖写入一条播放记录。
  void upsert(PlaybackRecordEntity record) {
    _engine.runTransaction((tx) => upsertInTx(tx, record));
  }

  /// 在事务内写入播放记录。
  void upsertInTx(SqliteTransaction tx, PlaybackRecordEntity record) {
    tx.execute(_upsertSql, _parameters(record), _tables);
  }

  /// 在已有事务内按顺序写入播放历史，相同主键沿用单条写入的覆盖规则。
  void upsertBatchInTx(
    SqliteTransaction tx,
    Iterable<PlaybackRecordEntity> records,
  ) {
    tx.executeBatch(_upsertSql, records.map(_parameters), _tables);
  }

  static const _upsertSql =
      '''
INSERT INTO ${PlaybackRecordsSchema.table} (
  ${PlaybackRecordsSchema.colId},
  ${PlaybackRecordsSchema.colCanonicalKey},
  ${PlaybackRecordsSchema.colWorkId},
  ${PlaybackRecordsSchema.colEpisodeId},
  ${PlaybackRecordsSchema.colVariantId},
  ${PlaybackRecordsSchema.colSeasonNumber},
  ${PlaybackRecordsSchema.colEpisodeNumber},
  ${PlaybackRecordsSchema.colEpisodeTitle},
  ${PlaybackRecordsSchema.colSourceKind},
  ${PlaybackRecordsSchema.colPlayedAtMs},
  ${PlaybackRecordsSchema.colPositionSeconds},
  ${PlaybackRecordsSchema.colDurationSeconds},
  ${PlaybackRecordsSchema.colIsCompleted},
  ${PlaybackRecordsSchema.colUpdatedAtMs},
  ${PlaybackRecordsSchema.colSourceDeviceId},
  ${PlaybackRecordsSchema.colDeletedAtMs}
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(${PlaybackRecordsSchema.colId}) DO UPDATE SET
  ${PlaybackRecordsSchema.colCanonicalKey} = excluded.${PlaybackRecordsSchema.colCanonicalKey},
  ${PlaybackRecordsSchema.colWorkId} = excluded.${PlaybackRecordsSchema.colWorkId},
  ${PlaybackRecordsSchema.colEpisodeId} = excluded.${PlaybackRecordsSchema.colEpisodeId},
  ${PlaybackRecordsSchema.colVariantId} = excluded.${PlaybackRecordsSchema.colVariantId},
  ${PlaybackRecordsSchema.colSeasonNumber} = excluded.${PlaybackRecordsSchema.colSeasonNumber},
  ${PlaybackRecordsSchema.colEpisodeNumber} = excluded.${PlaybackRecordsSchema.colEpisodeNumber},
  ${PlaybackRecordsSchema.colEpisodeTitle} = excluded.${PlaybackRecordsSchema.colEpisodeTitle},
  ${PlaybackRecordsSchema.colSourceKind} = excluded.${PlaybackRecordsSchema.colSourceKind},
  ${PlaybackRecordsSchema.colPlayedAtMs} = excluded.${PlaybackRecordsSchema.colPlayedAtMs},
  ${PlaybackRecordsSchema.colPositionSeconds} = excluded.${PlaybackRecordsSchema.colPositionSeconds},
  ${PlaybackRecordsSchema.colDurationSeconds} = excluded.${PlaybackRecordsSchema.colDurationSeconds},
  ${PlaybackRecordsSchema.colIsCompleted} = excluded.${PlaybackRecordsSchema.colIsCompleted},
  ${PlaybackRecordsSchema.colUpdatedAtMs} = excluded.${PlaybackRecordsSchema.colUpdatedAtMs},
  ${PlaybackRecordsSchema.colSourceDeviceId} = excluded.${PlaybackRecordsSchema.colSourceDeviceId},
  ${PlaybackRecordsSchema.colDeletedAtMs} = excluded.${PlaybackRecordsSchema.colDeletedAtMs};
''';

  static List<Object?> _parameters(PlaybackRecordEntity record) => <Object?>[
    record.id,
    record.canonicalKey,
    record.workId.value,
    record.episodeId.value,
    record.variantId.value,
    record.seasonNumber,
    record.episodeNumber,
    record.episodeTitle,
    record.sourceKind.name,
    record.playedAtMs,
    record.positionSeconds,
    record.durationSeconds,
    SqliteRowCodec.encodeBool(record.isCompleted),
    record.updatedAtMs,
    record.sourceDeviceId,
    record.deletedAtMs,
  ];

  /// 按选择时的稳定主键更新仍有效的记录，不受最近列表窗口影响。
  int markCompletedInTx(
    SqliteTransaction tx, {
    required Set<String> recordIds,
    required int updatedAtMs,
    required String sourceDeviceId,
  }) {
    var updatedCount = 0;
    for (final batch in SqlIdBatch.split(
      recordIds.where((id) => id.isNotEmpty),
    )) {
      tx.execute(
        '''
UPDATE ${PlaybackRecordsSchema.table}
SET ${PlaybackRecordsSchema.colIsCompleted} = ?,
    ${PlaybackRecordsSchema.colPositionSeconds} = CASE
      WHEN ${PlaybackRecordsSchema.colDurationSeconds} > 0
      THEN ${PlaybackRecordsSchema.colDurationSeconds}
      ELSE ${PlaybackRecordsSchema.colPositionSeconds}
    END,
    ${PlaybackRecordsSchema.colUpdatedAtMs} = ?,
    ${PlaybackRecordsSchema.colSourceDeviceId} = ?
WHERE ${PlaybackRecordsSchema.colId} IN (${batch.placeholders})
  AND ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL;
''',
        <Object?>[
          SqliteRowCodec.encodeBool(true),
          updatedAtMs,
          sourceDeviceId,
          ...batch.values,
        ],
      );
      updatedCount += tx.rawDatabase.updatedRows;
    }
    if (updatedCount > 0) tx.markTablesChanged(_tables);
    return updatedCount;
  }

  /// 查询指定作品最近一次有效播放记录。
  PlaybackRecordEntity? findLatestByWork(WorkId workId) {
    final rs = _engine.selectRepeated(
      'SELECT * FROM ${PlaybackRecordsSchema.table} '
      'WHERE ${PlaybackRecordsSchema.colWorkId} = ? '
      'AND ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL '
      'ORDER BY ${PlaybackRecordsSchema.colPlayedAtMs} DESC LIMIT 1;',
      <Object?>[workId.value],
    );
    if (rs.isEmpty) return null;
    return _mapRow(rs.first);
  }

  /// 在写入事务中为新记录选择主键，不得覆盖其他作品、剧集的记录或删除标记。
  String availableRecordId(
    String preferredId, {
    required WorkId workId,
    required EpisodeId episodeId,
  }) {
    const table = PlaybackRecordsSchema.table;
    const id = PlaybackRecordsSchema.colId;
    const work = PlaybackRecordsSchema.colWorkId;
    const episode = PlaybackRecordsSchema.colEpisodeId;
    var candidate = preferredId;
    var suffix = 0;
    while (true) {
      final rows = _engine.selectRepeated(
        'SELECT $work, $episode FROM $table WHERE $id = ?;',
        [candidate],
      );
      if (rows.isEmpty ||
          (rows.first[work] == workId.value &&
              rows.first[episode] == episodeId.value)) {
        return candidate;
      }
      candidate = '$preferredId~${++suffix}';
    }
  }

  /// 查询指定剧集最近一次有效播放记录。跨库同步的音轨可限定作品，防止串用主键。
  PlaybackRecordEntity? findLatestByEpisode(
    EpisodeId episodeId, {
    WorkId? workId,
  }) {
    final owner = workId == null
        ? ''
        : ' AND ${PlaybackRecordsSchema.colWorkId} = ?';
    final rs = _engine.select(
      'SELECT * FROM ${PlaybackRecordsSchema.table} '
      'WHERE ${PlaybackRecordsSchema.colEpisodeId} = ?$owner '
      'AND ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL '
      'ORDER BY ${PlaybackRecordsSchema.colPlayedAtMs} DESC LIMIT 1;',
      <Object?>[episodeId.value, if (workId != null) workId.value],
    );
    if (rs.isEmpty) return null;
    return _mapRow(rs.first);
  }

  /// 回写和追番限定作品归属，读取迁移前的断点时可跨作品查找。
  Map<EpisodeId, PlaybackRecordEntity> findLatestByEpisodes(
    Iterable<EpisodeId> ids, {
    WorkId? workId,
  }) {
    final result = <EpisodeId, PlaybackRecordEntity>{};
    for (final row in _latestEpisodeRows(
      ids,
      completionOnly: false,
      workId: workId,
    )) {
      final record = _mapRow(row);
      result[record.episodeId] = record;
    }
    return result;
  }

  /// 仅取最新有效记录已完播的剧集，避免追番统计解码整行断点。
  Set<EpisodeId> completedEpisodeIds(
    Iterable<EpisodeId> ids, {
    WorkId? workId,
  }) => {
    for (final row in _latestEpisodeRows(
      ids,
      completionOnly: true,
      workId: workId,
    ))
      if (SqliteRowCodec.decodeBool(row[PlaybackRecordsSchema.colIsCompleted]))
        EpisodeId.trusted(row[PlaybackRecordsSchema.colEpisodeId] as String),
  };

  Iterable<Row> _latestEpisodeRows(
    Iterable<EpisodeId> ids, {
    required bool completionOnly,
    required WorkId? workId,
  }) sync* {
    const table = PlaybackRecordsSchema.table;
    const episode = PlaybackRecordsSchema.colEpisodeId;
    final owner = workId == null
        ? ''
        : ' AND h.${PlaybackRecordsSchema.colWorkId} = ?';
    final columns = completionOnly
        ? 'p.$episode, p.${PlaybackRecordsSchema.colIsCompleted}'
        : 'p.*';
    // 每个候选只沿剧集索引取一行，并列时间与单集查询使用相同的排序。
    for (final batch in SqlIdBatch.split(ids.map((id) => id.value))) {
      final values = List.filled(batch.values.length, '(?)').join(',');
      yield* _engine.select(
        'WITH wanted(ep) AS (VALUES $values) '
        'SELECT $columns FROM wanted w JOIN $table p ON p.rowid = ('
        'SELECT h.rowid FROM $table h WHERE h.$episode = w.ep$owner '
        'AND h.${PlaybackRecordsSchema.colDeletedAtMs} IS NULL '
        'ORDER BY h.${PlaybackRecordsSchema.colPlayedAtMs} DESC LIMIT 1);',
        workId == null ? batch.values : [...batch.values, workId.value],
      );
    }
  }

  /// 按最近播放时间倒序查询播放历史时间轴。
  List<PlaybackRecordEntity> listRecent({
    int limit = 100,
    bool includeDeleted = false,
  }) {
    return _queryRecent(
      _engine.select,
      limit: limit,
      includeDeleted: includeDeleted,
    );
  }

  /// 首次订阅及播放记录表变更时发送通知，由调用方按当前窗口读取。
  Stream<void> watchChanges() =>
      _engine.watchQuery<void>(tables: _tables, query: (_) {});

  /// 响应式监听最近播放记录时间轴变化。
  Stream<List<PlaybackRecordEntity>> watchRecent({int limit = 100}) {
    return _engine.watchQuery<List<PlaybackRecordEntity>>(
      tables: _tables,
      query: (db) =>
          _queryRecent(db.select, limit: limit, includeDeleted: false),
    );
  }

  /// 查询含软删除墓碑在内的全部播放记录（供同步切片与备份导出）。
  List<PlaybackRecordEntity> listAllWithTombstones() {
    final rs = _engine.select(
      'SELECT * FROM ${PlaybackRecordsSchema.table} '
      'ORDER BY ${PlaybackRecordsSchema.colUpdatedAtMs} DESC, '
      '${PlaybackRecordsSchema.colId} ASC;',
    );
    return <PlaybackRecordEntity>[for (final row in rs) _mapRow(row)];
  }

  /// 软删除全部未删除播放记录并保留同步墓碑。
  void clearAll({required int deletedAtMs, String sourceDeviceId = ''}) {
    _engine.runTransaction((tx) {
      tx.execute(
        '''
UPDATE ${PlaybackRecordsSchema.table}
SET ${PlaybackRecordsSchema.colDeletedAtMs} = ?,
    ${PlaybackRecordsSchema.colUpdatedAtMs} = ?,
    ${PlaybackRecordsSchema.colSourceDeviceId} = ?
WHERE ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL;
''',
        <Object?>[deletedAtMs, deletedAtMs, sourceDeviceId],
        _tables,
      );
    });
  }

  /// 按选择时的主键批量软删除，保留其他设备已提交的墓碑且只在提交后通知一次。
  int softDeleteActiveIds(
    Set<String> recordIds, {
    required int deletedAtMs,
    String sourceDeviceId = '',
  }) {
    if (recordIds.isEmpty) return 0;
    return _engine.runTransaction((tx) {
      var count = 0;
      for (final batch in SqlIdBatch.split(recordIds)) {
        tx.execute(
          '''
UPDATE ${PlaybackRecordsSchema.table}
SET ${PlaybackRecordsSchema.colDeletedAtMs} = ?,
    ${PlaybackRecordsSchema.colUpdatedAtMs} = ?,
    ${PlaybackRecordsSchema.colSourceDeviceId} = ?
WHERE ${PlaybackRecordsSchema.colId} IN (${batch.placeholders})
  AND ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL;
''',
          <Object?>[deletedAtMs, deletedAtMs, sourceDeviceId, ...batch.values],
        );
        count += tx.rawDatabase.updatedRows;
      }
      if (count > 0) tx.markTablesChanged(_tables);
      return count;
    });
  }

  /// 软删除指定播放记录并保留同步墓碑。
  void softDelete(
    String id, {
    required int deletedAtMs,
    String sourceDeviceId = '',
  }) {
    _engine.runTransaction((tx) {
      tx.execute(
        '''
UPDATE ${PlaybackRecordsSchema.table}
SET ${PlaybackRecordsSchema.colDeletedAtMs} = ?,
    ${PlaybackRecordsSchema.colUpdatedAtMs} = ?,
    ${PlaybackRecordsSchema.colSourceDeviceId} = ?
WHERE ${PlaybackRecordsSchema.colId} = ?;
''',
        <Object?>[deletedAtMs, deletedAtMs, sourceDeviceId, id],
        _tables,
      );
    });
  }

  List<PlaybackRecordEntity> _queryRecent(
    ResultSet Function(String, [List<Object?>]) selectFn, {
    required int limit,
    required bool includeDeleted,
  }) {
    final whereClause = includeDeleted
        ? ''
        : 'WHERE ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL ';
    final rs = selectFn(
      'SELECT * FROM ${PlaybackRecordsSchema.table} '
      '${whereClause}ORDER BY ${PlaybackRecordsSchema.colPlayedAtMs} DESC LIMIT ?;',
      <Object?>[limit],
    );
    return <PlaybackRecordEntity>[for (final row in rs) _mapRow(row)];
  }

  PlaybackRecordEntity _mapRow(Row row) {
    return PlaybackRecordEntity(
      id: row[PlaybackRecordsSchema.colId] as String,
      canonicalKey: row[PlaybackRecordsSchema.colCanonicalKey] as String?,
      workId: WorkId.trusted(row[PlaybackRecordsSchema.colWorkId] as String),
      episodeId: EpisodeId.trusted(
        row[PlaybackRecordsSchema.colEpisodeId] as String,
      ),
      variantId: VariantId.trusted(
        row[PlaybackRecordsSchema.colVariantId] as String,
      ),
      seasonNumber: row[PlaybackRecordsSchema.colSeasonNumber] as int? ?? 1,
      episodeNumber: row[PlaybackRecordsSchema.colEpisodeNumber] as int?,
      episodeTitle: row[PlaybackRecordsSchema.colEpisodeTitle] as String? ?? '',
      sourceKind: SqliteRowCodec.decodeEnum(
        MediaSourceKind.values,
        row[PlaybackRecordsSchema.colSourceKind],
        MediaSourceKind.local,
      ),
      playedAtMs: row[PlaybackRecordsSchema.colPlayedAtMs] as int? ?? 0,
      positionSeconds:
          row[PlaybackRecordsSchema.colPositionSeconds] as int? ?? 0,
      durationSeconds:
          row[PlaybackRecordsSchema.colDurationSeconds] as int? ?? 0,
      isCompleted: SqliteRowCodec.decodeBool(
        row[PlaybackRecordsSchema.colIsCompleted],
      ),
      updatedAtMs: row[PlaybackRecordsSchema.colUpdatedAtMs] as int? ?? 0,
      sourceDeviceId:
          row[PlaybackRecordsSchema.colSourceDeviceId] as String? ?? '',
      deletedAtMs: row[PlaybackRecordsSchema.colDeletedAtMs] as int?,
    );
  }
}
