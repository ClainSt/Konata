import 'package:konata_contracts/konata_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../engine/konata_sqlite_engine.dart';
import '../../engine/row_codec.dart';
import '../../engine/sql_id_batch.dart';
import '../schema/media_variants_schema.dart';
import '../schema/works_schema.dart';

/// `media_variants` 强类型持久化记录模型。
final class MediaVariantRecord {
  /// 创建物理版本记录。
  const MediaVariantRecord({
    required this.id,
    required this.workId,
    required this.sourceId,
    required this.relativePath,
    required this.fileName,
    required this.fileSize,
    this.canonicalKey,
    this.remoteFileId,
    this.episodeId,
    this.assetKind = AssetKind.video,
    this.releaseGroup,
    this.subtitleGroup,
    this.videoCodec,
    this.bitDepth,
    this.resolution,
    this.audioCodec,
    this.externalSubtitles = const <String>[],
    this.mappingLocked = false,
    this.workLocked = false,
    this.assetScope = SupplementaryAssetScope.workExclusive,
    this.scopeLocked = false,
    this.updatedAtMs = 0,
    this.sourceDeviceId = '',
    this.deletedAtMs,
  });

  /// 物理版本主键。
  final VariantId id;

  /// 跨设备稳定规范键。
  final String? canonicalKey;

  /// 所属作品主键。
  final WorkId workId;

  /// 关联逻辑剧集主键。
  final EpisodeId? episodeId;

  /// 所属媒体源主键。
  final SourceId sourceId;

  /// 相对媒体源根目录的路径。
  final String relativePath;

  /// 云盘稳定文件标识，仅用于只读定位。
  final String? remoteFileId;

  /// 文件名。
  final String fileName;

  /// 文件字节大小。
  final int fileSize;

  /// 资产分类。
  final AssetKind assetKind;

  /// 压制组名称。
  final String? releaseGroup;

  /// 字幕组名称。
  final String? subtitleGroup;

  /// 视频编码。
  final String? videoCodec;

  /// 色深。
  final String? bitDepth;

  /// 分辨率。
  final String? resolution;

  /// 音频编码。
  final String? audioCodec;

  /// 外挂字幕相对路径列表。
  final List<String> externalSubtitles;

  /// 剧集槽位映射人工锁。
  final bool mappingLocked;

  /// 作品归属人工锁。
  final bool workLocked;

  /// 附属资源在系列内的可见作用域。
  final SupplementaryAssetScope assetScope;

  /// 作用域人工锁。
  final bool scopeLocked;

  /// 最近更新时间（UTC 毫秒）。
  final int updatedAtMs;

  /// 最近修改设备标识。
  final String sourceDeviceId;

  /// 软删除墓碑时间戳（UTC 毫秒）。
  final int? deletedAtMs;

  /// 是否已软删除。
  bool get isDeleted => deletedAtMs != null;
}

enum _ScanProjection { exists, paths, records }

/// `media_variants` 标准 SQL 响应式 DAO。
final class MediaVariantDao {
  /// 创建物理版本 DAO。
  const MediaVariantDao(this._engine);

  final KonataSqliteEngine _engine;

  static const Set<String> _tables = <String>{MediaVariantsSchema.table};

  /// 新增或覆盖写入一条物理版本记录。
  void upsert(MediaVariantRecord record) {
    _engine.runTransaction((tx) => upsertInTx(tx, record));
  }

  /// 在事务内写入一条物理版本记录。
  void upsertInTx(SqliteTransaction tx, MediaVariantRecord record) {
    tx.execute(_upsertSql, _parameters(record), _tables);
  }

  /// 在已有事务内按顺序写入物理版本，相同主键沿用单条写入的覆盖规则。
  void upsertBatchInTx(
    SqliteTransaction tx,
    Iterable<MediaVariantRecord> records,
  ) {
    tx.executeBatch(_upsertSql, records.map(_parameters), _tables);
  }

  static const _upsertSql =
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
) VALUES (
  ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
)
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
  ${MediaVariantsSchema.colDeletedAtMs} = excluded.${MediaVariantsSchema.colDeletedAtMs};
''';

  static List<Object?> _parameters(MediaVariantRecord record) => <Object?>[
    record.id.value,
    record.canonicalKey,
    record.workId.value,
    record.episodeId?.value,
    record.sourceId.value,
    record.relativePath,
    record.remoteFileId,
    record.fileName,
    record.fileSize,
    record.assetKind.name,
    record.releaseGroup,
    record.subtitleGroup,
    record.videoCodec,
    record.bitDepth,
    record.resolution,
    record.audioCodec,
    SqliteRowCodec.encodeStringList(record.externalSubtitles),
    SqliteRowCodec.encodeBool(record.mappingLocked),
    SqliteRowCodec.encodeBool(record.workLocked),
    record.assetScope.name,
    SqliteRowCodec.encodeBool(record.scopeLocked),
    record.updatedAtMs,
    record.sourceDeviceId,
    record.deletedAtMs,
  ];

  /// 按主键查询单条物理版本记录。
  MediaVariantRecord? findById(VariantId id, {bool includeDeleted = false}) {
    final deletedClause = includeDeleted
        ? ''
        : ' AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL';
    final rs = _engine.select(
      'SELECT * FROM ${MediaVariantsSchema.table} '
      'WHERE ${MediaVariantsSchema.colId} = ?$deletedClause LIMIT 1;',
      <Object?>[id.value],
    );
    if (rs.isEmpty) return null;
    return _decodeRows(rs).first;
  }

  /// 按主键批量查询物理版本，默认跳过软删除记录。
  Map<VariantId, MediaVariantRecord> findByIds(
    Iterable<VariantId> ids, {
    bool includeDeleted = false,
  }) => SqlIdBatch.findByIds<VariantId, MediaVariantRecord>(
    _engine,
    ids.map((id) => id.value),
    table: MediaVariantsSchema.table,
    idColumn: MediaVariantsSchema.colId,
    deletedColumn: MediaVariantsSchema.colDeletedAtMs,
    includeDeleted: includeDeleted,
    decodeRows: _decodeRows,
    key: (record) => record.id,
  );

  /// 查询指定媒体源下的全部物理版本记录。
  List<MediaVariantRecord> listBySource(
    SourceId sourceId, {
    bool includeDeleted = false,
  }) {
    final deletedClause = includeDeleted
        ? ''
        : ' AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL';
    final rs = _engine.select(
      'SELECT * FROM ${MediaVariantsSchema.table} '
      'WHERE ${MediaVariantsSchema.colSourceId} = ?$deletedClause '
      'ORDER BY ${MediaVariantsSchema.colRelativePath} ASC, ${MediaVariantsSchema.colId} ASC;',
      <Object?>[sourceId.value],
    );
    return _decodeRows(rs).toList();
  }

  /// 查询全库全部有效物理版本记录。
  List<MediaVariantRecord> listAll({bool includeDeleted = false}) {
    final whereClause = includeDeleted
        ? ''
        : 'WHERE ${MediaVariantsSchema.colDeletedAtMs} IS NULL ';
    final rs = _engine.select(
      'SELECT * FROM ${MediaVariantsSchema.table} '
      '${whereClause}ORDER BY ${MediaVariantsSchema.colWorkId} ASC, '
      '${MediaVariantsSchema.colRelativePath} ASC;',
    );
    return _decodeRows(rs).toList();
  }

  /// 仅查询指定类别的标识与相对路径，不解析字幕和编码信息。
  Map<VariantId, String> listPathsByAssetKind(
    AssetKind kind, {
    bool includeDeleted = false,
  }) {
    final deletedClause = includeDeleted
        ? ''
        : ' AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL';
    final rows = _engine.select(
      'SELECT ${MediaVariantsSchema.colId}, ${MediaVariantsSchema.colRelativePath} '
      'FROM ${MediaVariantsSchema.table} '
      'WHERE ${MediaVariantsSchema.colAssetKind} = ?$deletedClause;',
      [kind.name],
    );
    return {
      for (final row in rows.rows)
        VariantId.trusted(row[0] as String): row[1] as String,
    };
  }

  /// 按需限定资产分类，保留路径和主键顺序以便稳定选择默认版本。
  List<MediaVariantRecord> listByWork(
    WorkId workId, {
    bool includeDeleted = false,
    AssetKind? assetKind,
  }) {
    return _queryByWork(
      _engine.selectRepeated,
      workId,
      includeDeleted: includeDeleted,
      assetKind: assetKind,
    );
  }

  /// 判定详情标签可见性。当前作品的有效扫图优先，其余只看其他季度的共享扫图。
  bool hasVisibleScansForWork(WorkId id) {
    final rows = _engine.selectRepeated(_visibleScansSql, [
      id.value,
      AssetKind.scanGallery.name,
      SupplementaryAssetScope.seriesShared.name,
      for (final type in TmdbMediaType.values) type.name,
    ]);
    return rows.isNotEmpty && rows.first.columnAt(0) == 1;
  }

  // 未知媒体类型与作品解码一样按空值比较。空季号可以相同，缺少条目编号不能判为同季。
  static final _knownTypes = [
    for (var i = 0; i < TmdbMediaType.values.length; i++) '?${i + 4}',
  ].join(',');

  // 共享分支单独按主键定位当前作品，避免将系列成员子查询与每个版本行关联。
  static final _visibleScansSql =
      '''
SELECT CASE
  WHEN EXISTS (
    SELECT 1 FROM ${MediaVariantsSchema.table} v
    WHERE v.${MediaVariantsSchema.colWorkId} = w.${WorksSchema.colId}
      AND v.${MediaVariantsSchema.colDeletedAtMs} IS NULL
      AND v.${MediaVariantsSchema.colAssetKind} = ?2
  ) THEN 1
  WHEN NULLIF(w.${WorksSchema.colSeriesId}, '') IS NULL THEN 0
  ELSE EXISTS (
    SELECT 1 FROM ${MediaVariantsSchema.table} v
    WHERE v.${MediaVariantsSchema.colWorkId} IN (
      SELECT s.${WorksSchema.colId} FROM ${WorksSchema.table} a
      JOIN ${WorksSchema.table} s ON s.${WorksSchema.colSeriesId} = a.${WorksSchema.colSeriesId}
      WHERE a.${WorksSchema.colId} = ?1
        AND s.${WorksSchema.colId} <> a.${WorksSchema.colId}
        AND s.${WorksSchema.colDeletedAtMs} IS NULL
        AND NOT (
          a.${WorksSchema.colTmdbId} IS NOT NULL
          AND s.${WorksSchema.colTmdbId} IS a.${WorksSchema.colTmdbId}
          AND s.${WorksSchema.colMatchedSeason} IS a.${WorksSchema.colMatchedSeason}
          AND CASE WHEN s.${WorksSchema.colTmdbMediaType} IN ($_knownTypes)
                THEN s.${WorksSchema.colTmdbMediaType} END
            IS CASE WHEN a.${WorksSchema.colTmdbMediaType} IN ($_knownTypes)
                THEN a.${WorksSchema.colTmdbMediaType} END
        )
    )
      AND v.${MediaVariantsSchema.colDeletedAtMs} IS NULL
      AND v.${MediaVariantsSchema.colAssetKind} = ?2
      AND v.${MediaVariantsSchema.colAssetScope} = ?3
  )
END FROM ${WorksSchema.table} w
WHERE w.${WorksSchema.colId} = ?1 AND w.${WorksSchema.colDeletedAtMs} IS NULL;
''';

  /// 默认只查共享扫图，指定作品在查询范围内时也纳入其独享扫图。
  bool hasScansForWorks(Iterable<WorkId> ids, {WorkId? includeExclusiveFor}) =>
      _scanBatches(ids, includeExclusiveFor, _ScanProjection.exists).isNotEmpty;

  /// 只读取扫图去重需要的来源和路径，不解析文件规格与外挂字幕。
  Iterable<({SourceId sourceId, String relativePath})> scanPathsForWorks(
    Iterable<WorkId> ids, {
    WorkId? includeExclusiveFor,
  }) sync* {
    for (final batch in _scanBatches(
      ids,
      includeExclusiveFor,
      _ScanProjection.paths,
    )) {
      for (final row in batch.rows) {
        yield (
          sourceId: SourceId.trusted(row[0] as String),
          relativePath: row[1] as String,
        );
      }
    }
  }

  /// 按归属分组，每组保留单作品查询的版本顺序，系列成员优先级由调用方决定。
  Map<WorkId, List<MediaVariantRecord>> scansByWork(
    Iterable<WorkId> ids, {
    WorkId? includeExclusiveFor,
  }) {
    final result = <WorkId, List<MediaVariantRecord>>{};
    for (final batch in _scanBatches(
      ids,
      includeExclusiveFor,
      _ScanProjection.records,
    )) {
      for (final record in _decodeRows(batch)) {
        (result[record.workId] ??= []).add(record);
      }
    }
    return result;
  }

  Iterable<ResultSet> _scanBatches(
    Iterable<WorkId> ids,
    WorkId? includeExclusiveFor,
    _ScanProjection projection,
  ) sync* {
    const owner = MediaVariantsSchema.colWorkId;
    const path = MediaVariantsSchema.colRelativePath;
    final columns = switch (projection) {
      _ScanProjection.exists => '1',
      _ScanProjection.paths => '${MediaVariantsSchema.colSourceId}, $path',
      _ScanProjection.records => '*',
    };
    final suffix = switch (projection) {
      _ScanProjection.exists => ' LIMIT 1',
      _ScanProjection.paths => '',
      _ScanProjection.records =>
        ' ORDER BY $owner, $path, ${MediaVariantsSchema.colId}',
    };
    for (final batch in SqlIdBatch.split(ids.map((id) => id.value))) {
      final own = includeExclusiveFor == null ? '' : ' OR $owner = ?';
      final result = _engine.select(
        'SELECT $columns FROM ${MediaVariantsSchema.table} '
        'WHERE $owner IN (${batch.placeholders}) '
        'AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL '
        'AND ${MediaVariantsSchema.colAssetKind} = ? '
        'AND (${MediaVariantsSchema.colAssetScope} = ?$own)$suffix;',
        [
          ...batch.values,
          AssetKind.scanGallery.name,
          SupplementaryAssetScope.seriesShared.name,
          if (includeExclusiveFor != null) includeExclusiveFor.value,
        ],
      );
      if (result.isNotEmpty) yield result;
    }
  }

  /// 响应式监听指定作品的物理版本列表变化。
  Stream<List<MediaVariantRecord>> watchByWork(
    WorkId workId, {
    bool includeDeleted = false,
  }) {
    return _engine.watchQuery<List<MediaVariantRecord>>(
      tables: _tables,
      query: (db) =>
          _queryByWork(db.select, workId, includeDeleted: includeDeleted),
    );
  }

  /// 软删除物理版本记录（绝不触碰用户物理媒体文件）。
  void softDelete(
    VariantId id, {
    required int deletedAtMs,
    String sourceDeviceId = '',
  }) {
    _engine.runTransaction((tx) {
      tx.execute(
        '''
UPDATE ${MediaVariantsSchema.table}
SET ${MediaVariantsSchema.colDeletedAtMs} = ?,
    ${MediaVariantsSchema.colUpdatedAtMs} = ?,
    ${MediaVariantsSchema.colSourceDeviceId} = ?
WHERE ${MediaVariantsSchema.colId} = ?;
''',
        <Object?>[deletedAtMs, deletedAtMs, sourceDeviceId, id.value],
        _tables,
      );
    });
  }

  List<MediaVariantRecord> _queryByWork(
    ResultSet Function(String, [List<Object?>]) selectFn,
    WorkId workId, {
    required bool includeDeleted,
    AssetKind? assetKind,
  }) {
    final deletedClause = includeDeleted
        ? ''
        : ' AND ${MediaVariantsSchema.colDeletedAtMs} IS NULL';
    // 未知枚举与完整记录解码保持一致，仍按视频处理。
    const kind = MediaVariantsSchema.colAssetKind;
    final kindClause = switch (assetKind) {
      null => '',
      AssetKind.video => ' AND $kind NOT IN (?, ?)',
      AssetKind.cdAlbum || AssetKind.scanGallery => ' AND $kind = ?',
    };
    final rs = selectFn(
      'SELECT * FROM ${MediaVariantsSchema.table} '
      'WHERE ${MediaVariantsSchema.colWorkId} = ?$deletedClause$kindClause '
      'ORDER BY ${MediaVariantsSchema.colRelativePath} ASC, ${MediaVariantsSchema.colId} ASC;',
      <Object?>[
        workId.value,
        if (assetKind == AssetKind.video) ...[
          AssetKind.cdAlbum.name,
          AssetKind.scanGallery.name,
        ] else if (assetKind != null)
          assetKind.name,
      ],
    );
    return _decodeRows(rs).toList();
  }

  // 每个结果集按实际列名确定一次位置，兼容迁移后列序不同的数据库。
  // 只读取原始值，不保留行数组，省去逐行复制与逐字段字典查找。
  static Iterable<MediaVariantRecord> _decodeRows(ResultSet rows) {
    if (rows.isEmpty) return const [];
    final columns = rows.columnNames;
    final episodeId = columns.indexOf(MediaVariantsSchema.colEpisodeId);
    final id = columns.indexOf(MediaVariantsSchema.colId);
    final canonicalKey = columns.indexOf(MediaVariantsSchema.colCanonicalKey);
    final workId = columns.indexOf(MediaVariantsSchema.colWorkId);
    final sourceId = columns.indexOf(MediaVariantsSchema.colSourceId);
    final relativePath = columns.indexOf(MediaVariantsSchema.colRelativePath);
    final remoteFileId = columns.indexOf(MediaVariantsSchema.colRemoteFileId);
    final fileName = columns.indexOf(MediaVariantsSchema.colFileName);
    final fileSize = columns.indexOf(MediaVariantsSchema.colFileSize);
    final assetKind = columns.indexOf(MediaVariantsSchema.colAssetKind);
    final releaseGroup = columns.indexOf(MediaVariantsSchema.colReleaseGroup);
    final subtitleGroup = columns.indexOf(MediaVariantsSchema.colSubtitleGroup);
    final videoCodec = columns.indexOf(MediaVariantsSchema.colVideoCodec);
    final bitDepth = columns.indexOf(MediaVariantsSchema.colBitDepth);
    final resolution = columns.indexOf(MediaVariantsSchema.colResolution);
    final audioCodec = columns.indexOf(MediaVariantsSchema.colAudioCodec);
    final externalSubtitlesJson = columns.indexOf(
      MediaVariantsSchema.colExternalSubtitlesJson,
    );
    final mappingLocked = columns.indexOf(MediaVariantsSchema.colMappingLocked);
    final workLocked = columns.indexOf(MediaVariantsSchema.colWorkLocked);
    final assetScope = columns.indexOf(MediaVariantsSchema.colAssetScope);
    final scopeLocked = columns.indexOf(MediaVariantsSchema.colScopeLocked);
    final updatedAtMs = columns.indexOf(MediaVariantsSchema.colUpdatedAtMs);
    final sourceDeviceId = columns.indexOf(
      MediaVariantsSchema.colSourceDeviceId,
    );
    final deletedAtMs = columns.indexOf(MediaVariantsSchema.colDeletedAtMs);
    return rows.rows.map((row) {
      final rawEpId = row[episodeId] as String?;
      return MediaVariantRecord(
        id: VariantId.trusted(row[id] as String),
        canonicalKey: row[canonicalKey] as String?,
        workId: WorkId.trusted(row[workId] as String),
        episodeId: rawEpId == null || rawEpId.isEmpty
            ? null
            : EpisodeId.trusted(rawEpId),
        sourceId: SourceId.trusted(row[sourceId] as String),
        relativePath: row[relativePath] as String,
        remoteFileId: row[remoteFileId] as String?,
        fileName: row[fileName] as String,
        fileSize: row[fileSize] as int? ?? 0,
        assetKind: SqliteRowCodec.decodeEnum(
          AssetKind.values,
          row[assetKind],
          AssetKind.video,
        ),
        releaseGroup: row[releaseGroup] as String?,
        subtitleGroup: row[subtitleGroup] as String?,
        videoCodec: row[videoCodec] as String?,
        bitDepth: row[bitDepth] as String?,
        resolution: row[resolution] as String?,
        audioCodec: row[audioCodec] as String?,
        externalSubtitles: SqliteRowCodec.decodeStringList(
          row[externalSubtitlesJson],
        ),
        mappingLocked: SqliteRowCodec.decodeBool(row[mappingLocked]),
        workLocked: SqliteRowCodec.decodeBool(row[workLocked]),
        assetScope: SqliteRowCodec.decodeEnum(
          SupplementaryAssetScope.values,
          row[assetScope],
          SupplementaryAssetScope.workExclusive,
        ),
        scopeLocked: SqliteRowCodec.decodeBool(row[scopeLocked]),
        updatedAtMs: row[updatedAtMs] as int? ?? 0,
        sourceDeviceId: row[sourceDeviceId] as String? ?? '',
        deletedAtMs: row[deletedAtMs] as int?,
      );
    });
  }
}
