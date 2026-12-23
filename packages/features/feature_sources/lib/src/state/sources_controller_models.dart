part of 'sources_controller.dart';

/// 识别旧版从光鸭账号地址提取的自动名称。
bool isLegacyCloudSourceLabel(MediaSource source) =>
    source.kind == MediaSourceKind.cloudDrive &&
    RegExp(r'^gya_[0-9a-f]{64}$').hasMatch(source.label) &&
    Uri.tryParse(source.location)?.host == source.label;

/// 按已占用名称分配最小可用编号。
String nextSourceLabel(MediaSourceKind kind, Set<String> used) {
  final base = defaultSourceLabel(kind);
  if (!used.contains(base)) return base;
  for (var i = 2; ; i++) {
    final label = '$base$i';
    if (!used.contains(label)) return label;
  }
}

/// 旧自动名称仅在展示层替换，不触碰源标识或授权信息。
List<MediaSource> friendlySourceLabels(List<MediaSource> sources) {
  final used = sources.where((s) => !isLegacyCloudSourceLabel(s)).map((s) => s.label).toSet();
  final aliases = <String, String>{};
  final legacy = sources.where(isLegacyCloudSourceLabel).toList()..sort((a, b) => a.id.compareTo(b.id));
  for (final source in legacy) {
    final label = nextSourceLabel(source.kind, used);
    used.add(label);
    aliases[source.id] = label;
  }
  return [
    for (final source in sources)
      if (aliases.containsKey(source.id)) source.copyWith(label: aliases[source.id]) else source,
  ];
}

final class _DuplicateSource implements Exception {
  const _DuplicateSource(this.message);
  final String message;
}

/// 打开窗口后，其他操作已经修改或移除了同一来源。
final class SourceEditConflict extends StateError {
  SourceEditConflict() : super('媒体源已变化，请重新打开后再试');
}

/// 媒体源保存或编辑操作结果。
@immutable
class SourceActionResult {
  /// 构造媒体源操作结果。
  const SourceActionResult({required this.success, this.source, this.errorMessage});

  /// 操作是否成功完成。
  final bool success;

  /// 已提交的来源快照。后续凭据写入失败时仍返回它，供原窗口安全重试。
  final MediaSource? source;

  /// 失败时展示给用户的中文错误原因。
  final String? errorMessage;
}

/// 媒体源关系已提交后，独立存储中未完成的清理步骤。
enum SourceDeletionCleanupStep {
  /// 扫描配置。
  metadata,

  /// 安全存储凭据。
  credentials,

  /// 已移除作品的刮削候选。
  scrapeCandidates,
}

/// 库内删除已提交的结果，不将后置清理失败伪装成事务回滚。
@immutable
class SourceDeletionResult {
  /// 保存未完成的清理步骤；关系事务未提交时不会产生该结果。
  SourceDeletionResult(Set<SourceDeletionCleanupStep> failedCleanupSteps)
    : failedCleanupSteps = Set.unmodifiable(failedCleanupSteps);

  /// 尚未完成的独立清理步骤。
  final Set<SourceDeletionCleanupStep> failedCleanupSteps;

  /// 全部独立清理是否成功。
  bool get cleanupComplete => failedCleanupSteps.isEmpty;
}

/// 媒体源连通性测试结果。
@immutable
class SourceTestResult {
  /// 构造连通性测试结果。
  const SourceTestResult({required this.success, required this.message});

  /// 是否成功连上媒体源根目录。
  final bool success;

  /// 中文结果摘要或诊断提示。
  final String message;
}

/// 单个媒体源在本地媒体库中的作品与物理文件统计摘要。
@immutable
class SourceLibraryStats {
  /// 构造媒体源入库统计摘要。
  const SourceLibraryStats({this.workCount = 0, this.videoCount = 0, this.totalFileCount = 0, this.reviewCount = 0});

  /// 该媒体源关联的未删除作品总数。
  final int workCount;

  /// 该媒体源下正片/特典视频文件数。
  final int videoCount;

  /// 该媒体源下全部已索引物理文件数（含音频与扫图）。
  final int totalFileCount;

  /// 该媒体源下待复核及未人工确认的未识别作品数。
  final int reviewCount;

  /// 是否已有任何入库记录。
  bool get hasAnyIndexed => workCount > 0 || totalFileCount > 0;

  bool _sameCounts(SourceLibraryStats? other) =>
      other != null &&
      workCount == other.workCount &&
      reviewCount == other.reviewCount &&
      videoCount == other.videoCount &&
      totalFileCount == other.totalFileCount;
}

/// 忽略目录按来源惰性读取。一次表变更只让当前仍展示的来源重新查询。
final class IgnoredFolderIndex {
  IgnoredFolderIndex._(this._controller, this._previous);

  final SourcesController _controller;
  final Map<String, List<String>> _previous;
  final Map<String, List<String>> _loaded = {};

  /// 同一来源的路径排序与重复项均未改变时，沿用上一轮的只读列表。
  List<String> operator [](String sourceId) =>
      _loaded.putIfAbsent(sourceId, () => _controller._readIgnoredPaths(sourceId, _previous[sourceId]));
}
