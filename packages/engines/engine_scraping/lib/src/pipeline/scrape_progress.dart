import 'dart:collection';

import '../scraping/match_difficulty_classifier.dart';
import 'scrape_performance.dart';

/// 刮削调度阶段枚举。
enum ScrapePhase {
  /// 空闲就绪状态。
  idle,

  /// 正在遍历媒体源目录树。
  scanning,

  /// 正在后台 Isolate 执行目录聚合与词法解析。
  grouping,

  /// 正在执行 TMDB 元数据刮削与入库。
  scraping,

  /// 全部阶段已完成。
  completed,

  /// 已被用户主动取消。
  cancelled,

  /// 刮削流程发生异常中止。
  failed,
}

/// 引擎进度与媒体源界面共享的统计快照。阶段由各自的状态机定义。
abstract class ScrapeSnapshot {
  const ScrapeSnapshot({
    this.performance,
    this.sourceId,
    this.sourceLabel = '',
    this.currentItemName = '',
    this.scannedDirectories = 0,
    this.foundFiles = 0,
    this.totalWorks = 0,
    this.processedWorks = 0,
    this.matchedWorks = 0,
    this.reviewWorks = 0,
    this.unmatchedWorks = 0,
    this.easyWorks = 0,
    this.mediumWorks = 0,
    this.hardWorks = 0,
    this.currentDifficulty,
    this.hardRescuedWorks = 0,
    this.lastMatchedTitle,
    this.selectedRoots = const [],
    this.folderVideoCounts = const {},
    this.completedFolders = const {},
    this.cancelRequested = false,
    this.errorMessage,
  });

  /// 当前正在处理的媒体源 ID。
  final String? sourceId;

  /// 当前正在处理的媒体源显示名称。
  final String sourceLabel;

  /// 当前正在扫描的目录或正在刮削的作品名称。
  final String currentItemName;

  /// 已扫描目录总数。
  final int scannedDirectories;

  /// 已发现的媒体文件总数。
  final int foundFiles;

  /// 归组后的作品总数。
  final int totalWorks;

  /// 已完成刮削处理的作品数。
  final int processedWorks;
  final ScrapePerformance? performance;

  /// 自动高置信匹配的作品数。
  final int matchedWorks;

  /// 进入待人工复核队列的作品数。
  final int reviewWorks;

  /// 未识别到匹配条目的作品数。
  final int unmatchedWorks;

  /// 归组判定为「简单」档位的作品总数。
  final int easyWorks;

  /// 归组判定为「中等」档位的作品总数。
  final int mediumWorks;

  /// 归组判定为「困难」档位的作品总数。
  final int hardWorks;

  /// 当前正在调度执行的匹配难度档位（简单 → 中等 → 困难）。
  final MatchDifficulty? currentDifficulty;

  /// 经由第二套困难目录专属规则成功挽救并自动绑定的作品数。
  final int hardRescuedWorks;

  /// 最近一部成功匹配并实时推送至媒体库的作品名称。
  final String? lastMatchedTitle;

  /// 本次扫描所选的相对子目录作用域（空表示全库根目录）。
  final List<String> selectedRoots;

  /// 各已访问目录对应的视频文件计数映射。
  final Map<String, int> folderVideoCounts;

  /// 已完成目录列表枚举的路径集合。
  final Set<String> completedFolders;

  /// 是否已发出取消请求。
  final bool cancelRequested;

  /// 失败时的错误提示，或已提交归并的未完成步骤提示。
  final String? errorMessage;

  static final RegExp _edgeSlashes = RegExp(r'^/+|/+$');

  static String _normalizeFolder(String path) {
    final trimmed = path.trim();
    if (!trimmed.contains('\\') && !trimmed.startsWith('/') && !trimmed.endsWith('/')) return trimmed;
    return trimmed.replaceAll('\\', '/').replaceAll(_edgeSlashes, '');
  }

  /// 冻结一次目录计数。排序及统计跟随这份副本，后续作品进度和界面阶段可共享。
  static Map<String, int> freezeFolderVideoCounts(Map<String, int> counts) => _FrozenFolderCounts(counts);

  /// 按目录层级排序后的已遍历目录路径列表。
  List<String> get visitedFolders {
    if (folderVideoCounts case final _FrozenFolderCounts counts) return counts.sorted;
    return folderVideoCounts.keys.toList()..sort();
  }

  /// 本次扫描已发现的纯视频文件总数。
  int get totalVideos {
    if (folderVideoCounts case final _FrozenFolderCounts counts) return counts.total;
    return folderVideoCounts.values.fold(0, (sum, count) => sum + count);
  }

  /// 统计指定勾选子目录树下累计发现的视频文件数。
  int videosUnderRoot(String root) {
    final norm = _normalizeFolder(root);
    if (norm.isEmpty) return totalVideos;
    if (folderVideoCounts case final _FrozenFolderCounts counts) return counts.subtree[norm] ?? 0;
    // 外部传入的 Map 可能被原地修改，只读视图的底层也可能改变。
    var sum = 0;
    folderVideoCounts.forEach((folder, count) {
      final f = _normalizeFolder(folder);
      if (f == norm || f.startsWith('$norm/')) {
        sum += count;
      }
    });
    return sum;
  }

  /// 未知总数返回空值，界面可据此显示不定长进度。
  double? get progressRatio => totalWorks <= 0 ? null : (processedWorks / totalWorks).clamp(0.0, 1.0);

  /// 百分比计算在总数未知时从零开始。
  double get fraction => progressRatio ?? 0.0;
}

final class _FrozenFolderCounts extends UnmodifiableMapView<String, int> {
  _FrozenFolderCounts(Map<String, int> source) : super(Map.of(source));

  late final sorted = List<String>.unmodifiable(keys.toList()..sort());
  late final total = values.fold<int>(0, (sum, count) => sum + count);
  late final subtree = _countSubtrees();

  // 每条路径只归一化一次，沿分隔符累加，避免为每个勾选目录重复遍历整棵树。
  Map<String, int> _countSubtrees() {
    final totals = <String, int>{};
    forEach((folder, count) {
      final path = ScrapeSnapshot._normalizeFolder(folder);
      for (var end = path.length; end > 0; end = path.lastIndexOf('/', end - 1)) {
        final key = path.substring(0, end);
        totals[key] = (totals[key] ?? 0) + count;
      }
    });
    return totals;
  }
}

/// 强类型刮削进度状态快照。
class ScrapeProgress extends ScrapeSnapshot {
  /// 创建刮削进度快照。
  const ScrapeProgress({
    super.performance,
    this.phase = ScrapePhase.idle,
    super.sourceId,
    super.sourceLabel,
    super.currentItemName,
    super.scannedDirectories,
    super.foundFiles,
    super.totalWorks,
    super.processedWorks,
    super.matchedWorks,
    super.reviewWorks,
    super.unmatchedWorks,
    super.easyWorks,
    super.mediumWorks,
    super.hardWorks,
    super.currentDifficulty,
    super.hardRescuedWorks,
    super.lastMatchedTitle,
    super.selectedRoots,
    super.folderVideoCounts,
    super.completedFolders,
    super.cancelRequested,
    super.errorMessage,
  });

  /// 当前所处阶段。
  final ScrapePhase phase;

  /// 是否处于运行中。
  bool get isRunning => phase == ScrapePhase.scanning || phase == ScrapePhase.grouping || phase == ScrapePhase.scraping;

  @override
  double? get progressRatio => phase == ScrapePhase.completed ? 1.0 : super.progressRatio;

  /// 生成更新部分字段后的新进度快照。
  ScrapeProgress copyWith({
    ScrapePhase? phase,
    String? sourceId,
    String? sourceLabel,
    String? currentItemName,
    int? scannedDirectories,
    int? foundFiles,
    int? totalWorks,
    int? processedWorks,
    ScrapePerformance? performance,
    int? matchedWorks,
    int? reviewWorks,
    int? unmatchedWorks,
    int? easyWorks,
    int? mediumWorks,
    int? hardWorks,
    MatchDifficulty? currentDifficulty,
    int? hardRescuedWorks,
    String? lastMatchedTitle,
    List<String>? selectedRoots,
    Map<String, int>? folderVideoCounts,
    Set<String>? completedFolders,
    bool? cancelRequested,
    String? errorMessage,
  }) {
    return ScrapeProgress(
      performance: performance ?? this.performance,
      phase: phase ?? this.phase,
      sourceId: sourceId ?? this.sourceId,
      sourceLabel: sourceLabel ?? this.sourceLabel,
      currentItemName: currentItemName ?? this.currentItemName,
      scannedDirectories: scannedDirectories ?? this.scannedDirectories,
      foundFiles: foundFiles ?? this.foundFiles,
      totalWorks: totalWorks ?? this.totalWorks,
      processedWorks: processedWorks ?? this.processedWorks,
      matchedWorks: matchedWorks ?? this.matchedWorks,
      reviewWorks: reviewWorks ?? this.reviewWorks,
      unmatchedWorks: unmatchedWorks ?? this.unmatchedWorks,
      easyWorks: easyWorks ?? this.easyWorks,
      mediumWorks: mediumWorks ?? this.mediumWorks,
      hardWorks: hardWorks ?? this.hardWorks,
      currentDifficulty: currentDifficulty ?? this.currentDifficulty,
      hardRescuedWorks: hardRescuedWorks ?? this.hardRescuedWorks,
      lastMatchedTitle: lastMatchedTitle ?? this.lastMatchedTitle,
      selectedRoots: selectedRoots ?? this.selectedRoots,
      folderVideoCounts: folderVideoCounts ?? this.folderVideoCounts,
      completedFolders: completedFolders ?? this.completedFolders,
      cancelRequested: cancelRequested ?? this.cancelRequested,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

/// 单部作品交互式「重新抓取元数据」的实时阶段进度快照。
class WorkRescrapeProgress {
  /// 创建单作重抓进度快照。
  const WorkRescrapeProgress({
    required this.workId,
    required this.stageLabel,
    required this.stepIndex,
    required this.totalSteps,
    this.detailText,
  });

  /// 正在重新抓取的作品 ID。
  final String workId;

  /// 当前阶段中文提示文案。
  final String stageLabel;

  /// 当前步骤序号（从 1 起，至 [totalSteps]）。
  final int stepIndex;

  /// 预计总步骤数。
  final int totalSteps;

  /// 可选补充明细（例如独立特别篇拆分序号与标题）。
  final String? detailText;

  /// 当前完成比例（`0.0 ~ 1.0`）。
  double get fraction {
    if (totalSteps <= 0) return 0.0;
    return (stepIndex / totalSteps).clamp(0.0, 1.0);
  }

  /// 当前完成百分比整数（`0 ~ 100`）。
  int get percent => (fraction * 100).round();
}

/// 单部作品重新抓取实时阶段进度监听回调。
typedef WorkRescrapeProgressListener = void Function(WorkRescrapeProgress progress);
