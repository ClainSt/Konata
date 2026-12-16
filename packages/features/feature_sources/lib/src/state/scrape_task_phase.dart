import 'package:engine_scraping/engine_scraping.dart';

/// 扫库与元数据刮削任务对外暴露的高层阶段枚举。
enum ScrapeTaskStage {
  /// 当前无进行中或刚结束的刮削任务。
  idle,

  /// 正在检查与加载本地或远程映射表索引。
  checkingIndex,

  /// 正在遍历媒体源目录结构。
  scanning,

  /// 正在执行分集解析与多源元数据刮削。
  running,

  /// 本轮扫描与刮削已全部完成。
  completed,

  /// 用户主动取消了本轮扫描。
  cancelled,

  /// 扫描或刮削过程中因异常中止。
  failed,
}

/// 媒体源扫描与刮削状态机不可变状态基类（零 Riverpod 纯 Dart 模型）。
///
/// 由 `SourceScrapeController` 驱动并在状态切换时通知监听方；UI 与测试可直接基于
/// Dart 3 穷尽式模式匹配消费具体子状态。
sealed class ScrapeTaskPhase extends ScrapeSnapshot {
  /// 构造扫库任务阶段基类。
  const ScrapeTaskPhase({
    super.sourceId,
    super.sourceLabel,
    super.currentItemName,
    super.scannedDirectories,
    super.foundFiles,
    super.totalWorks,
    super.processedWorks,
    super.performance,
    super.matchedWorks,
    super.reviewWorks,
    super.unmatchedWorks,
    super.easyWorks,
    super.mediumWorks,
    super.hardWorks,
    super.hardRescuedWorks,
    super.currentDifficulty,
    super.lastMatchedTitle,
    super.selectedRoots,
    super.folderVideoCounts,
    super.completedFolders,
    super.cancelRequested,
    super.errorMessage,
  });

  // 只复制刮削与终态共用的统计。取消标记、实时难度与错误说明由目标阶段选择保留。
  ScrapeTaskPhase._work(
    ScrapeSnapshot progress, {
    String? sourceId,
    String? sourceLabel,
    super.currentDifficulty,
    super.cancelRequested,
    super.errorMessage,
  }) : super(
         sourceId: sourceId ?? progress.sourceId,
         sourceLabel: sourceLabel ?? progress.sourceLabel,
         currentItemName: progress.currentItemName,
         scannedDirectories: progress.scannedDirectories,
         foundFiles: progress.foundFiles,
         totalWorks: progress.totalWorks,
         processedWorks: progress.processedWorks,
         performance: progress.performance,
         matchedWorks: progress.matchedWorks,
         reviewWorks: progress.reviewWorks,
         unmatchedWorks: progress.unmatchedWorks,
         easyWorks: progress.easyWorks,
         mediumWorks: progress.mediumWorks,
         hardWorks: progress.hardWorks,
         hardRescuedWorks: progress.hardRescuedWorks,
         lastMatchedTitle: progress.lastMatchedTitle,
         selectedRoots: progress.selectedRoots,
         folderVideoCounts: progress.folderVideoCounts,
         completedFolders: progress.completedFolders,
       );

  /// 从底层进度快照构造对应的强类型任务阶段。
  factory ScrapeTaskPhase.fromProgress(ScrapeProgress progress) => switch (progress.phase) {
    ScrapePhase.idle => const ScrapeIdlePhase(),
    ScrapePhase.scanning ||
    ScrapePhase.grouping => ScrapeScanningPhase._scan(progress, isGrouping: progress.phase == ScrapePhase.grouping),
    ScrapePhase.scraping => ScrapeRunningPhase._running(progress),
    ScrapePhase.completed => ScrapeCompletedPhase._completed(progress),
    ScrapePhase.cancelled => ScrapeCancelledPhase._cancelled(progress, errorMessage: progress.errorMessage),
    ScrapePhase.failed => ScrapeFailedPhase._failed(progress),
  };

  /// 当前阶段枚举标识。
  ScrapeTaskStage get stage;

  /// 任务是否正在运行（横幅应展示实时进度与取消按钮）。
  bool get isActive =>
      stage == ScrapeTaskStage.checkingIndex || stage == ScrapeTaskStage.scanning || stage == ScrapeTaskStage.running;

  /// 任务是否已进入终态。
  bool get isTerminal =>
      stage == ScrapeTaskStage.completed || stage == ScrapeTaskStage.cancelled || stage == ScrapeTaskStage.failed;

  /// 横幅与详情共同使用独立状态，不拼接媒体源名称、统计或错误细节。
  String get statusLabel => switch (this) {
    ScrapeIdlePhase() => '当前无活动扫描任务',
    ScrapeCheckingIndexPhase(:final statusMessage) => statusMessage,
    ScrapeScanningPhase(:final isGrouping) => isGrouping ? '正在整理作品归组' : '正在扫描目录',
    ScrapeRunningPhase() =>
      cancelRequested ? '正在取消扫描' : (totalWorks > 0 && processedWorks >= totalWorks ? '正在整理系列归组' : '正在刮削'),
    ScrapeCompletedPhase() => '扫描完成',
    ScrapeCancelledPhase() => '扫描已取消',
    ScrapeFailedPhase() => '扫描失败',
  };

  /// 适配进度副标题与详情卡的补充说明文本。
  String get detailLabel {
    return switch (this) {
      ScrapeIdlePhase() => '尚未发起扫描任务',
      ScrapeCheckingIndexPhase(:final statusMessage) => statusMessage,
      ScrapeScanningPhase() =>
        currentItemName.isEmpty
            ? '已扫描 $scannedDirectories 个目录 · 发现 $foundFiles 个媒体文件'
            : '正在浏览：$currentItemName（$scannedDirectories 个目录，$foundFiles 个文件）',
      ScrapeRunningPhase() =>
        totalWorks > 0
            ? '进度 $processedWorks / $totalWorks · ${currentItemName.isEmpty ? "正在处理" : currentItemName}'
            : currentItemName,
      ScrapeCompletedPhase() => '共 $totalWorks 部 · 已匹配 $matchedWorks · 待复核 $reviewWorks · 未匹配 $unmatchedWorks',
      ScrapeCancelledPhase() => '已处理 $processedWorks / $totalWorks 部（已保存进度随时可继续）',
      ScrapeFailedPhase(:final errorMessage) => errorMessage ?? '扫库发生未知错误',
    };
  }
}

/// 空闲态阶段。
final class ScrapeIdlePhase extends ScrapeTaskPhase {
  /// 构造空闲态。
  const ScrapeIdlePhase() : super();

  @override
  ScrapeTaskStage get stage => ScrapeTaskStage.idle;
}

/// 索引检查与映射表热更新准备阶段。
final class ScrapeCheckingIndexPhase extends ScrapeTaskPhase {
  /// 构造索引检查阶段。
  const ScrapeCheckingIndexPhase({
    super.sourceId,
    super.sourceLabel,
    super.cancelRequested,
    this.statusMessage = '正在载入离线映射索引…',
  });

  /// 准备阶段的实时说明文本。
  final String statusMessage;

  @override
  ScrapeTaskStage get stage => ScrapeTaskStage.checkingIndex;
}

/// 目录扫描与归组阶段。
final class ScrapeScanningPhase extends ScrapeTaskPhase {
  /// 构造目录扫描阶段。
  const ScrapeScanningPhase({
    super.sourceId,
    super.sourceLabel,
    super.currentItemName,
    super.scannedDirectories,
    super.foundFiles,
    super.totalWorks,
    super.selectedRoots,
    super.folderVideoCounts,
    super.completedFolders,
    super.cancelRequested,
    this.isGrouping = false,
  });

  ScrapeScanningPhase._scan(ScrapeSnapshot progress, {required this.isGrouping, bool? cancelRequested})
    : super(
        sourceId: progress.sourceId,
        sourceLabel: progress.sourceLabel,
        currentItemName: progress.currentItemName,
        scannedDirectories: progress.scannedDirectories,
        foundFiles: progress.foundFiles,
        totalWorks: progress.totalWorks,
        selectedRoots: progress.selectedRoots,
        folderVideoCounts: progress.folderVideoCounts,
        completedFolders: progress.completedFolders,
        cancelRequested: cancelRequested ?? progress.cancelRequested,
      );

  /// 取消时保留扫描目录与归组状态。
  ScrapeScanningPhase withCancelRequested() =>
      ScrapeScanningPhase._scan(this, isGrouping: isGrouping, cancelRequested: true);

  /// 是否处于后台 Isolate 归组与词法解析阶段。
  final bool isGrouping;

  @override
  ScrapeTaskStage get stage => ScrapeTaskStage.scanning;
}

/// 分集与多源元数据刮削进行中阶段。
final class ScrapeRunningPhase extends ScrapeTaskPhase {
  /// 构造刮削运行阶段。
  const ScrapeRunningPhase({
    super.sourceId,
    super.sourceLabel,
    super.currentItemName,
    super.scannedDirectories,
    super.foundFiles,
    super.totalWorks,
    super.processedWorks,
    super.performance,
    super.matchedWorks,
    super.reviewWorks,
    super.unmatchedWorks,
    super.easyWorks,
    super.mediumWorks,
    super.hardWorks,
    super.hardRescuedWorks,
    super.currentDifficulty,
    super.lastMatchedTitle,
    super.selectedRoots,
    super.folderVideoCounts,
    super.completedFolders,
    super.cancelRequested,
  });

  @override
  ScrapeTaskStage get stage => ScrapeTaskStage.running;

  ScrapeRunningPhase._running(super.progress, {bool? cancelRequested})
    : super._work(
        currentDifficulty: progress.currentDifficulty,
        cancelRequested: cancelRequested ?? progress.cancelRequested,
      );

  /// 取消时仍需显示已有的匹配统计。
  ScrapeRunningPhase withCancelRequested() => ScrapeRunningPhase._running(this, cancelRequested: true);
}

/// 扫描正常完成阶段。
final class ScrapeCompletedPhase extends ScrapeTaskPhase {
  /// 构造扫描完成阶段。
  const ScrapeCompletedPhase({
    super.errorMessage,
    super.sourceId,
    super.sourceLabel,
    super.currentItemName,
    super.scannedDirectories,
    super.foundFiles,
    super.totalWorks,
    super.processedWorks,
    super.performance,
    super.matchedWorks,
    super.reviewWorks,
    super.unmatchedWorks,
    super.easyWorks,
    super.mediumWorks,
    super.hardWorks,
    super.hardRescuedWorks,
    super.lastMatchedTitle,
    super.selectedRoots,
    super.folderVideoCounts,
    super.completedFolders,
  });

  ScrapeCompletedPhase._completed(ScrapeProgress super.progress) : super._work(errorMessage: progress.errorMessage);

  @override
  double get progressRatio => 1.0;

  @override
  ScrapeTaskStage get stage => ScrapeTaskStage.completed;
}

/// 扫描被用户取消阶段。
final class ScrapeCancelledPhase extends ScrapeTaskPhase {
  /// 构造扫描取消阶段。
  const ScrapeCancelledPhase({
    super.sourceId,
    super.sourceLabel,
    super.currentItemName,
    super.scannedDirectories,
    super.foundFiles,
    super.totalWorks,
    super.processedWorks,
    super.performance,
    super.matchedWorks,
    super.reviewWorks,
    super.unmatchedWorks,
    super.easyWorks,
    super.mediumWorks,
    super.hardWorks,
    super.hardRescuedWorks,
    super.lastMatchedTitle,
    super.selectedRoots,
    super.folderVideoCounts,
    super.completedFolders,
    super.errorMessage,
  });

  ScrapeCancelledPhase._cancelled(super.progress, {super.sourceId, super.sourceLabel, super.errorMessage})
    : super._work();

  /// 收到取消请求时保留当前任务进度，忽略异步返回的旧失败原因。
  ScrapeCancelledPhase.fromTask(ScrapeTaskPhase task, MediaSource source)
    : this._cancelled(task, sourceId: source.id, sourceLabel: source.label);

  @override
  ScrapeTaskStage get stage => ScrapeTaskStage.cancelled;
}

/// 扫描异常失败阶段。
final class ScrapeFailedPhase extends ScrapeTaskPhase {
  /// 构造扫描失败阶段。
  const ScrapeFailedPhase({
    super.sourceId,
    super.sourceLabel,
    super.currentItemName,
    super.scannedDirectories,
    super.foundFiles,
    super.totalWorks,
    super.processedWorks,
    super.performance,
    super.matchedWorks,
    super.reviewWorks,
    super.unmatchedWorks,
    super.easyWorks,
    super.mediumWorks,
    super.hardWorks,
    super.hardRescuedWorks,
    super.lastMatchedTitle,
    super.selectedRoots,
    super.folderVideoCounts,
    super.completedFolders,
    required String super.errorMessage,
  });

  ScrapeFailedPhase._failed(ScrapeProgress super.progress)
    : super._work(errorMessage: progress.errorMessage ?? '扫库过程发生未知错误');

  @override
  ScrapeTaskStage get stage => ScrapeTaskStage.failed;
}
