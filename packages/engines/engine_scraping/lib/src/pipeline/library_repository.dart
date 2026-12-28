import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/playback_record.dart';
import '../models/series_group.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';

/// 用户打开移除窗口时看到的作品、所属文件与来源。按作品自身归属排除跨季共享素材。
typedef WorkRemovalTarget = ({Work work, List<MediaVariant> variants, Map<String, MediaSource> sources});

/// 用户操作分集时看到的归属和文件快照，标题、图片等资料更新不影响观看操作。
typedef EpisodeWatchTarget = ({
  Episode episode,
  Work? work,
  List<MediaVariant>? variants,
  Map<String, MediaSource>? sources,
});

/// 标记已看的实际历史记录。已看分集再次操作不重复触发完播事件。
typedef EpisodeWatchResult = ({PlaybackRecord record, bool changed});

/// 在写入前保留每个文件的初始位置，并将多个编辑分区的变更合为最终位置。
typedef FileReassignment = ({MediaVariant original, MediaVariant next});

/// 一次手工保存的资料库变更，准备阶段仅读取资料，实际写入时统一复核快照。
final class ManualLibraryEdit {
  /// 需要新增的分集。最终无文件指向的中间分集不会写入。
  final episodes = <String, Episode>{};

  /// 全量重新绑定后清理不再有任何版本的旧分集。
  bool removeOrphanEpisodes = false;

  /// 提交后发布的待复核候选。空列表清理旧候选，未指定时保持不变。
  List<ScrapeCandidateSummary>? candidates;

  /// 文字编辑和文件锁共同生成的作品快照。
  ({Work work, Work expected})? work;

  /// 每个文件仅写一次，互换编号时仍能区分原文件与目标文件。
  final files = <String, FileReassignment>{};

  /// 先改号再移动归属时，始终从最初的版本定位原进度。
  void assign(MediaVariant from, MediaVariant to) {
    final previous = files[from.id];
    if (from.id != to.id ||
        from.assetKind != to.assetKind ||
        (previous != null && !previous.next.hasSameScanIdentity(from))) {
      throw StateError('文件身份在保存过程中发生了变化');
    }
    files[from.id] = (original: previous?.original ?? from, next: to);
  }
}

/// 跨作品附属资源及其同作品有效分集，保留独享资源供手动调整归属。
typedef SupplementaryVariant = ({MediaVariant variant, Episode? episode});

/// 同一资料库事务内读取的原作品与目标作品快照。
typedef WorkMergeSnapshot = ({
  Work source,
  Work target,
  List<Episode> sourceEpisodes,
  List<MediaVariant> sourceVariants,
  List<Episode> targetEpisodes,
  List<MediaVariant> targetVariants,
});

/// 迁移计划仅描述资料库关系，不包含跨库或文件操作。
typedef WorkRelationMergePlan = ({
  Work target,
  List<Episode> episodes,
  List<MediaVariant> variants,
  List<String> retiredEpisodeIds,
  bool retireSource,
});

/// 支持嵌套事务的仓储在最外层成功提交后才发布内存状态。
abstract interface class LibraryCommitHooks {
  /// 没有待提交的事务时立即执行，所属事务或保存点回滚时丢弃回调。
  void afterCommit(void Function() publish);
}

/// 系列归组仅需核对视频所属作品、媒体源和相对路径。
typedef SeriesVideoPath = ({String id, String workId, String sourceId, String relativePath});

/// 大库归组时避免加载每个视频的编码、字幕与附属信息。
abstract interface class SeriesLibraryReader {
  /// 读取库内尚未删除的视频物理位置。
  Future<List<SeriesVideoPath>> getSeriesVideoPaths();

  /// 返回在写事务开始时执行的核对函数，无法可靠核实时由调用方逐项比较。
  bool Function()? captureSnapshotGuard();
}

/// 网络请求期间原作品已变更或删除，旧结果不能覆盖当前版本。
final class ScrapeWorkConflict extends StateError {
  /// 冲突不会触发网络重试，也不应标记为匹配失败。
  ScrapeWorkConflict(this.workId) : super('作品已修改或移除，本次未应用旧的匹配结果');

  /// 拆分前就已存在的手动锁不会因重新抓取而释放。
  ScrapeWorkConflict.protectedFile(this.workId) : super('部分文件已锁定归属、映射或素材范围，已保留原作品和文件');

  /// 扫描收尾时跳过本次遇到冲突的作品。
  final String workId;

  @override
  String toString() => message;
}

/// 媒体库核心持久化仓储抽象接口（纯 Dart 领域端口，隔离具体 SQLite DAO 实现）。
abstract interface class LibraryRepository {
  /// 新增或更新媒体源元数据。
  Future<void> upsertMediaSource(MediaSource source);

  /// 根据主键 ID 查询媒体源。
  Future<MediaSource?> findSourceById(String sourceId);

  /// 获取全部已配置的媒体源列表。
  Future<List<MediaSource>> getMediaSources();

  /// 提供原快照时在同一事务内核对后写入，若内容有变或原记录消失则拒绝提交。
  Future<void> upsertWork(Work work, {Work? expected});

  /// 根据主键 ID 查询单个作品。
  Future<Work?> findWorkById(String workId);

  /// 查询全部作品列表。
  Future<List<Work>> getAllWorks();

  /// 按系列 ID 索引查询所属系列全部作品。
  Future<List<Work>> getWorksBySeries(String seriesId);

  /// 新增或更新逻辑剧集条目。
  Future<void> upsertEpisode(Episode episode);

  /// 在单个批量事务中写入或更新多条逻辑剧集条目。
  Future<void> upsertEpisodesBatch(List<Episode> episodes);

  /// 查询指定作品下的全部剧集与特典。
  Future<List<Episode>> getEpisodesByWork(String workId);

  /// 一次性批量查询库内全部逻辑剧集。
  Future<List<Episode>> getAllEpisodes();

  /// 批量查询多个作品关联的全部逻辑剧集。
  Future<List<Episode>> getEpisodesByWorkIds(List<String> workIds);

  /// 按分集主键检查新映射是否与已有分集冲突，包含其他作品的有效分集。
  Future<List<Episode>> getEpisodesByIds(List<String> ids);

  /// 新增或更新物理文件版本记录。
  Future<void> upsertMediaVariant(MediaVariant variant);

  /// 在单个批量事务中写入或更新多条物理文件版本记录。
  Future<void> upsertMediaVariantsBatch(List<MediaVariant> variants);

  /// 按 ID 批量删除源目录中已移除的失效物理文件版本记录。
  Future<void> deleteMediaVariantsBatch(List<String> variantIds);

  /// 查询指定作品关联的全部物理文件版本。
  Future<List<MediaVariant>> getVariantsByWork(String workId);

  /// 仅查找有效的指定媒体文件。
  Future<MediaVariant?> findVariantById(String id);

  /// 按文件主键批量核对编辑前的版本和实际归属，跳过软删除记录。
  Future<List<MediaVariant>> getVariantsByIds(List<String> ids);

  /// 按强身份筛选可能重复的作品，保留跨身份关联的候选。
  Future<Set<String>> mergeCandidateIds(Set<String>? focus);

  /// 按作品批量读取特典、音乐和扫图，保留每个作品的版本顺序。
  Future<Map<String, List<SupplementaryVariant>>> getSupplementaryByWorkIds(List<String> workIds);

  /// 查询指定媒体源下全部已入库的物理文件版本。
  Future<List<MediaVariant>> getVariantsBySource(String sourceId);

  /// 一次查出当前来源未关联有效同作分集的自动映射视频，供增量重扫复核。
  Future<Set<String>> getUnmappedVideoIds(String sourceId);

  /// 读取同源其他作品已占用的有效相对路径。非空时只取包含任一指定片段的路径。
  Future<List<String>> getOtherWorkPaths(String sourceId, String workId, {Set<String> containingAny = const {}});

  /// 查询库内全部物理文件版本。
  Future<List<MediaVariant>> getAllVariants();

  /// 在单一数据库事务中原子执行一组读写操作。
  Future<T> runInTransaction<T>(Future<T> Function() action);

  /// 资料库编辑与受到影响的播放记录一次提交，准备期间只允许读取。
  Future<void> applyManualEdit(String workId, Future<void> Function(ManualLibraryEdit edit) prepare);

  /// 保存作品的 Top-5 待复核候选摘要（覆盖旧候选）。
  Future<void> saveScrapeCandidates(String workId, List<ScrapeCandidateSummary> candidates);

  /// 查询指定作品的待复核候选摘要列表（按排名升序）。
  Future<List<ScrapeCandidateSummary>> getScrapeCandidates(String workId);

  /// 清空指定作品的待复核候选摘要。
  Future<void> clearScrapeCandidates(String workId);

  /// 删除指定媒体源。
  Future<void> deleteMediaSource(String sourceId);

  /// 仅清理扫描开始时已在范围内、写入时仍属原源和原作品的失效版本及其孤立记录。
  Future<void> pruneStaleSourceEntries({
    required MediaSource source,
    required List<MediaVariant> variantsBeforeScan,
    required Set<String> activeWorkIds,
    required Set<String> activeVariantIds,
    List<String> scopedRoots = const [],
    bool Function()? isCancelled,
  });

  /// 在同一资料库事务内提交忽略目录和作品及子关系墓碑。
  /// 作品不存在或已经移除时返回 null，否则返回新增忽略目录的媒体源集合。
  Set<String>? deleteWorkRelations(String workId, {WorkRemovalTarget? expected, required bool ignoreFolderOnRescan});

  /// 在同一同步事务内生成并提交作品关系迁移计划。
  /// 自动归并同时校验扫描用的媒体源连接和当前忽略规则。手动迁移允许跨源。
  WorkRelationMergePlan applyWorkMerge({
    required String sourceWorkId,
    required String targetWorkId,
    MediaSource? automaticSource,
    required WorkRelationMergePlan Function(WorkMergeSnapshot) plan,
  });

  /// 在同一同步资料库事务内创建独立目标、迁移归属并收敛源墓碑。
  WorkRelationMergePlan applyWorkSplit({
    required String sourceWorkId,
    required WorkRelationMergePlan Function(Work source, List<Episode> episodes, List<MediaVariant> variants) plan,
  });

  /// 资料库归属提交后，在同一独立用户库事务内迁移至各实际归属作品。
  /// 返回 false 表示仍有无法映射的历史保留在原作品，不能静默删除。
  bool migrateWorkPlaybackHistory({
    required String sourceWorkId,
    required Map<String, Map<String, Episode?>> movedVariantEpisodesByTarget,
    required bool sourceRetired,
  });

  /// 核对目标后在同一事务保存观看记录，未选单集时只处理有可用视频的正片。
  Future<List<EpisodeWatchResult>> markEpisodesWatched(
    String workId, {
    String? episodeId,
    EpisodeWatchTarget? expected,
  });

  /// 写入或刷新单集播放历史与精确到秒的观看进度。
  Future<void> recordPlayback(PlaybackRecord record);

  /// 按播放时间倒序查询全局播放历史。
  Future<List<PlaybackRecord>> getPlaybackHistory({int limit = 100});

  /// 查询指定作品下全部已记录剧集的播放进度。
  Future<List<PlaybackRecord>> getPlaybacksByWork(String workId);

  /// 仅按指定的剧集与原归属作品读取最新有效视频进度，忽略音频与旧的错误归属。
  Future<Map<String, PlaybackRecord>> getSharedVideoPlaybacks(Map<String, String> episodeOwners);

  /// 查询指定作品最近一次播放记录。
  Future<PlaybackRecord?> getLatestPlaybackForWork(String workId);

  /// 删除单条播放历史记录。
  Future<void> deletePlaybackRecord(String recordId);

  /// 清空指定作品或全部播放历史，保留删除标记。
  Future<void> clearPlaybackHistory({String? workId});

  /// 仅从媒体库数据库移除指定作品及其衍生记录（不触碰任何物理源文件）。
  Future<void> deleteWork(String workId);

  /// 删除作品下已没有任何物理文件关联的空剧集条目。
  Future<void> deleteOrphanEpisodes(String workId);

  /// 将目录路径加入指定媒体源的忽略名单。
  Future<void> addIgnoredFolder(String sourceId, String relativePath);

  /// 读取指定媒体源的忽略目录相对路径列表。
  Future<List<String>> getIgnoredFolders(String sourceId);

  /// 从指定媒体源忽略名单中移除一条目录规则。
  Future<void> removeIgnoredFolder(String sourceId, String relativePath);

  /// 新增或更新系列（Series）分组实体。
  Future<void> upsertSeriesGroup(SeriesGroup group);

  /// 根据主键 ID 查询系列分组。
  Future<SeriesGroup?> findSeriesGroupById(String seriesId);

  /// 查询库内全部系列分组。
  Future<List<SeriesGroup>> getAllSeriesGroups();

  /// 删除指定系列分组并解除旗下作品绑定（不删除作品本身）。
  Future<void> deleteSeriesGroup(String seriesId);
}

/// 提供可验证的扫描前索引。写事务或并发后台提交期间令牌为空，必须重新读取。
abstract interface class ScanCatalogReader {
  Object? get scanCatalogToken;

  /// 写事务取得锁后校验扫描前的版本，期间若有变更需重新核对目录占用情况。
  bool matchesScanCatalog(Object token);

  Future<List<MediaVariant>> readScanCatalog(String sourceId);
}
