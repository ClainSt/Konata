import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/playback_record.dart';
import '../models/series_group.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';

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

/// 媒体库核心持久化仓储抽象接口（纯 Dart 领域端口，隔离具体 SQLite DAO 实现）。
abstract interface class LibraryRepository {
  /// 新增或更新媒体源元数据。
  Future<void> upsertMediaSource(MediaSource source);

  /// 根据主键 ID 查询媒体源。
  Future<MediaSource?> findSourceById(String sourceId);

  /// 获取全部已配置的媒体源列表。
  Future<List<MediaSource>> getMediaSources();

  /// 新增或更新作品实体。
  Future<void> upsertWork(Work work);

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

  /// 按强身份筛选可能重复的作品，保留跨身份关联的候选。
  Future<Set<String>> mergeCandidateIds(Set<String>? focus);

  /// 按作品批量读取特典、音乐和扫图，保留每个作品的版本顺序。
  Future<Map<String, List<SupplementaryVariant>>> getSupplementaryByWorkIds(
    List<String> workIds,
  );

  /// 查询指定媒体源下全部已入库的物理文件版本。
  Future<List<MediaVariant>> getVariantsBySource(String sourceId);

  /// 读取同源其他作品已占用的有效相对路径，可按原样包含的目录名预筛。
  Future<List<String>> getOtherWorkPaths(
    String sourceId,
    String workId, {
    String? containing,
  });

  /// 查询库内全部物理文件版本。
  Future<List<MediaVariant>> getAllVariants();

  /// 在单一数据库事务中原子执行一组读写操作。
  Future<T> runInTransaction<T>(Future<T> Function() action);

  /// 保存作品的 Top-5 待复核候选摘要（覆盖旧候选）。
  Future<void> saveScrapeCandidates(
    String workId,
    List<ScrapeCandidateSummary> candidates,
  );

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
  Set<String>? deleteWorkRelations(
    String workId, {
    required bool ignoreFolderOnRescan,
  });

  /// 在同一同步事务内生成并提交作品关系迁移计划。
  WorkRelationMergePlan applyWorkMerge({
    required String sourceWorkId,
    required String targetWorkId,
    required WorkRelationMergePlan Function(WorkMergeSnapshot) plan,
  });

  /// 在同一同步资料库事务内创建独立目标、迁移归属并收敛源墓碑。
  WorkRelationMergePlan applyWorkSplit({
    required String sourceWorkId,
    required WorkRelationMergePlan Function(
      Work source,
      List<Episode> episodes,
      List<MediaVariant> variants,
    )
    plan,
  });

  /// 资料库归属提交后，在同一独立用户库事务内迁移至各实际归属作品。
  /// 返回 false 表示仍有无法映射的历史保留在原作品，不能静默删除。
  bool migrateWorkPlaybackHistory({
    required String sourceWorkId,
    required Map<String, Map<String, Episode?>> movedVariantEpisodesByTarget,
    required bool sourceRetired,
  });

  /// 写入或刷新单集播放历史与精确到秒的观看进度。
  Future<void> recordPlayback(PlaybackRecord record);

  /// 按播放时间倒序查询全局播放历史。
  Future<List<PlaybackRecord>> getPlaybackHistory({int limit = 100});

  /// 查询指定作品下全部已记录剧集的播放进度。
  Future<List<PlaybackRecord>> getPlaybacksByWork(String workId);

  /// 仅按指定的剧集与原归属作品读取最新有效视频进度，忽略音频与旧的错误归属。
  Future<Map<String, PlaybackRecord>> getSharedVideoPlaybacks(
    Map<String, String> episodeOwners,
  );

  /// 查询指定作品最近一次播放记录。
  Future<PlaybackRecord?> getLatestPlaybackForWork(String workId);

  /// 删除单条播放历史记录。
  Future<void> deletePlaybackRecord(String recordId);

  /// 清空全部播放历史记录。
  Future<void> clearPlaybackHistory();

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
