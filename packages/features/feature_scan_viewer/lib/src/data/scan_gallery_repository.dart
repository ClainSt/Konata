import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 作品扫图画廊查询数据集（包含自身扫图、同系列共享扫图与关联媒体源）。
final class ScanWorkDataset {
  /// 创建扫图查询数据集。
  const ScanWorkDataset({
    required this.work,
    required this.scanVariants,
    required this.sourcesById,
    required this.sourceViewsById,
    required this.scanSummary,
    required this.showSeriesSharedBadge,
  });

  /// 空数据集常量。
  static const ScanWorkDataset empty = ScanWorkDataset(
    work: null,
    scanVariants: <MediaVariant>[],
    sourcesById: <String, MediaSourceRecord>{},
    sourceViewsById: <String, MediaSourceView>{},
    scanSummary: ScanVolumeGroupSummary(
      chips: <({String key, String label, int count})>[],
      byVariantId: <String, ScanVolumeGroupingResult>{},
      hasMultipleSubdirs: false,
    ),
    showSeriesSharedBadge: false,
  );

  /// 画廊只需要当前作品的标识与标题。未找到或已软删除时为空。
  final ({WorkId id, String title})? work;

  /// 按当前作品优先与相对路径排序的可用扫图变体列表。
  final List<MediaVariant> scanVariants;

  /// 全量有效媒体源持久化记录字典（键为 `sourceId`）。
  final Map<String, MediaSourceRecord> sourcesById;

  /// 全量有效媒体源只读视图字典（键为 `sourceId`）。
  final Map<String, MediaSourceView> sourceViewsById;

  /// 二级分卷与子目录分组汇总。
  final ScanVolumeGroupSummary scanSummary;

  /// 当前作品所在系列是否存在 2 个及以上成员（用于控制「系列共用」角标展示）。
  final bool showSeriesSharedBadge;
}

/// 基于 `KonataDatabaseBundle` 查询作品及其同系列 `seriesShared` 扫图资产的纯数据仓储。
abstract final class ScanGalleryRepository {
  /// 将存储层持久化记录投影为领域实体模型供分卷聚合与调度器复用。
  static MediaVariant toDomainVariant(MediaVariantRecord record) {
    return MediaVariant(
      id: record.id.value,
      workId: record.workId.value,
      episodeId: record.episodeId?.value,
      sourceId: record.sourceId.value,
      relativePath: record.relativePath,
      fileName: record.fileName,
      fileSize: record.fileSize,
      remoteFileId: record.remoteFileId,
      assetKind: record.assetKind,
      releaseGroup: record.releaseGroup,
      subtitleGroup: record.subtitleGroup,
      videoCodec: record.videoCodec,
      bitDepth: record.bitDepth,
      resolution: record.resolution,
      audioCodec: record.audioCodec,
      externalSubtitles: record.externalSubtitles,
      mappingLocked: record.mappingLocked,
      workLocked: record.workLocked,
      assetScope: record.assetScope,
      scopeLocked: record.scopeLocked,
    );
  }

  static MediaSourcePathKeys _pathKeys(Iterable<MediaSourceRecord> sources) =>
      MediaSourcePathKeys(sources.map((s) => (s.id.value, s.kind, s.location)));

  /// 快速统计作品下可见的扫图总张数（含同系列 `seriesShared` 扫图变体）。
  static int countScansForWork(KonataDatabaseBundle databases, WorkId workId) {
    final library = databases.library;
    final work = _findWork(library, workId);
    if (work == null) return 0;
    final members = _members(library, work);
    final paths = library.mediaVariants.scanPathsForWorks([
      work.id,
      ..._sharedOwners(work, members),
    ], includeExclusiveFor: work.id);
    final keys = _pathKeys(library.mediaSources.listAll());
    return {
      for (final path in paths)
        keys.key(path.sourceId.value, path.relativePath),
    }.length;
  }

  /// 仅判断标签可见性，不加载作品详情和整套系列的艺术图。
  static bool hasScansForWork(KonataDatabaseBundle databases, WorkId workId) {
    return databases.library.mediaVariants.hasVisibleScansForWork(workId);
  }

  /// 查询指定作品可见的全部扫图变体、同系列共享变体及所属媒体源映射。
  static ScanWorkDataset loadWorkDataset(
    KonataDatabaseBundle databases,
    WorkId workId, {
    PhotosStorage? photosStorage,
  }) {
    final library = databases.library;
    final work = _findWork(library, workId);
    if (work == null) return ScanWorkDataset.empty;

    photosStorage?.cacheWorkTitle(work.id.value, work.title);
    final members = _members(library, work);
    for (final member in members) {
      photosStorage?.cacheWorkTitle(member.id.value, member.title);
    }
    final owners = [work.id, ..._sharedOwners(work, members)];
    final grouped = library.mediaVariants.scansByWork(
      owners,
      includeExclusiveFor: work.id,
    );
    // 同源路径冲突时，优先当前作品，再按系列成员顺序和作品内的路径、主键取首条。
    final sources = library.mediaSources.listAll();
    final keys = _pathKeys(sources);
    final seen = <(String, String)>{};
    final scans = <({MediaVariantRecord record, String path})>[];
    for (final owner in owners) {
      final records = grouped[owner];
      if (records == null) continue;
      for (final record in records) {
        if (seen.add(keys.key(record.sourceId.value, record.relativePath))) {
          scans.add((record: record, path: record.relativePath.toLowerCase()));
        }
      }
    }
    scans.sort((a, b) {
      final aOwn = a.record.workId == work.id;
      final bOwn = b.record.workId == work.id;
      if (aOwn != bOwn) return aOwn ? -1 : 1;
      return a.path.compareTo(b.path);
    });

    final sourcesById = <String, MediaSourceRecord>{
      for (final src in sources) src.id.value: src,
    };
    final sourceViewsById = <String, MediaSourceView>{
      for (final src in sources) src.id.value: src.toReadView(),
    };

    final variants = [for (final scan in scans) toDomainVariant(scan.record)];
    final scanSummary = SupplementarySubclassifier.groupScanVariants(variants);

    return ScanWorkDataset(
      work: (id: work.id, title: work.title),
      scanVariants: List<MediaVariant>.unmodifiable(variants),
      sourcesById: Map<String, MediaSourceRecord>.unmodifiable(sourcesById),
      sourceViewsById: Map<String, MediaSourceView>.unmodifiable(
        sourceViewsById,
      ),
      scanSummary: scanSummary,
      showSeriesSharedBadge: members.length >= 2,
    );
  }

  // 只读取画廊需要的字段，避免解析每一季的艺术图，损坏的封面也不会影响扫图。
  static const _workFields =
      '${WorksSchema.colId}, ${WorksSchema.colTitle}, ${WorksSchema.colSeriesId}, '
      '${WorksSchema.colTmdbId}, ${WorksSchema.colTmdbMediaType}, ${WorksSchema.colMatchedSeason}';
  static final _mediaTypes = TmdbMediaType.values.asNameMap();

  static _ScanWork _decodeWork(Map<String, Object?> row) => (
    id: WorkId.trusted(row[WorksSchema.colId] as String),
    title: row[WorksSchema.colTitle] as String,
    seriesId: row[WorksSchema.colSeriesId] as String?,
    tmdbId: row[WorksSchema.colTmdbId] as int?,
    tmdbMediaType: _mediaTypes[row[WorksSchema.colTmdbMediaType]],
    matchedSeason: row[WorksSchema.colMatchedSeason] as int?,
  );

  static _ScanWork? _findWork(LibraryDatabase library, WorkId id) {
    final rows = library.engine.selectRepeated(
      'SELECT $_workFields FROM ${WorksSchema.table} '
      'WHERE ${WorksSchema.colId} = ? AND ${WorksSchema.colDeletedAtMs} IS NULL;',
      [id.value],
    );
    return rows.isEmpty ? null : _decodeWork(rows.first);
  }

  static List<_ScanWork> _members(LibraryDatabase library, _ScanWork work) {
    final series = work.seriesId;
    if (series == null || series.isEmpty) return const [];
    final rows = library.engine.selectRepeated(
      'SELECT $_workFields FROM ${WorksSchema.table} '
      'WHERE ${WorksSchema.colSeriesId} = ? AND ${WorksSchema.colDeletedAtMs} IS NULL '
      'ORDER BY ${WorksSchema.colSeriesOrder}, ${WorksSchema.colYear}, ${WorksSchema.colTitle};',
      [series],
    );
    return [for (final row in rows) _decodeWork(row)];
  }

  static Iterable<WorkId> _sharedOwners(
    _ScanWork work,
    List<_ScanWork> members,
  ) sync* {
    for (final member in members) {
      if (member.id != work.id && !_isSameInstallment(work, member)) {
        yield member.id;
      }
    }
  }

  static bool _isSameInstallment(_ScanWork current, _ScanWork candidate) {
    return current.tmdbId != null &&
        candidate.tmdbId == current.tmdbId &&
        candidate.tmdbMediaType == current.tmdbMediaType &&
        candidate.matchedSeason == current.matchedSeason;
  }
}

typedef _ScanWork = ({
  WorkId id,
  String title,
  String? seriesId,
  int? tmdbId,
  TmdbMediaType? tmdbMediaType,
  int? matchedSeason,
});
