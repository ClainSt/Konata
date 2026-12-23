part of 'subtitle_memory_engine.dart';

/// 单字幕轨道的权威挂载目标描述。
class SubtitleSlotRequest {
  /// 创建基于现有底层轨道编号的字幕槽位请求（无需内存直注）。
  const SubtitleSlotRequest.existingTrack(int trackId, {this.displayTitle})
    : existingTrackId = trackId,
      localFilePath = null,
      loadBytes = null,
      fileName = null,
      openCcMode = SubtitleOpenCcMode.none,
      forceOverrideSubsetGuard = false,
      timelineTransform = SubtitleTimelineTransform.identity,
      enableCloudSubset = false,
      requireCloudSubset = false;

  /// 创建基于本地文件或异步原始字节加载器的内存直注字幕槽位请求。
  const SubtitleSlotRequest.memory({
    this.localFilePath,
    this.loadBytes,
    this.fileName,
    this.displayTitle,
    this.openCcMode = SubtitleOpenCcMode.none,
    this.forceOverrideSubsetGuard = false,
    this.timelineTransform = SubtitleTimelineTransform.identity,
    this.enableCloudSubset = false,
    this.requireCloudSubset = false,
  }) : existingTrackId = null;

  /// 已挂载在 `libmpv` 中的轨道 ID（若设置则直接选轨，不重复注入）。
  final int? existingTrackId;

  /// 本地原始字幕文件路径（与 [loadBytes] 二选一）。
  final String? localFilePath;

  /// 异步原始字幕字节加载器（便于远程流加载与并发确定性测试）。
  final Future<Uint8List> Function()? loadBytes;

  /// 原始文件名（用于辅助判定 ASS / SRT / VTT 格式）。
  final String? fileName;

  /// 注入 `libmpv` `track-list` 时显示的轨道标题。
  final String? displayTitle;

  /// 目标 OpenCC 繁简转换模式。
  final SubtitleOpenCcMode openCcMode;

  /// 是否强制绕过不透明混淆子集保护（自动模式默认严格为 `false`）。
  final bool forceOverrideSubsetGuard;

  /// 离线分段线性时间轴重映射参数（非恒等变换时自动同步归零 `sub-delay`）。
  final SubtitleTimelineTransform timelineTransform;

  /// 是否允许在启用且已授权时对 ASS/SSA 字幕触发可选云端字体子集化。
  final bool enableCloudSubset;

  /// 已选子集轨切换简繁时，只有新子集准备妥当才允许替换当前轨道。
  final bool requireCloudSubset;

  /// 是否包含非恒等时间轴离线重映射。
  bool get hasTimelineRemap => !timelineTransform.isIdentity;
}

/// 经单一串行通道执行的权威字幕意图。
class AuthoritativeSubtitleIntent {
  /// 创建权威字幕意图。
  const AuthoritativeSubtitleIntent({
    this.primary,
    this.instantSubDelaySeconds,
    this.beforeSelectPrimary,
    this.canCommit,
    this.forceRebindPrimaryDecoder = false,
  });

  /// 关闭字幕意图。
  const AuthoritativeSubtitleIntent.disable({this.beforeSelectPrimary})
    : primary = null,
      canCommit = null,
      instantSubDelaySeconds = null,
      forceRebindPrimaryDecoder = false;

  /// 主字幕槽位目标；为 `null` 时设置 `sid = no`。
  final SubtitleSlotRequest? primary;

  /// 可选同步写入的瞬时 `sub-delay`（秒）；若本次挂载了离线重映射轨则自动强制归零 `0.0`。
  final double? instantSubDelaySeconds;

  /// 写入主字幕 `sid` 前同步绑定字体。若切换失败，会以旧轨 ID 再次调用以恢复原字库。
  final void Function(int? primaryTrackId)? beforeSelectPrimary;

  /// 准备字体期间可能撤销授权，进入原生提交区前再次确认来源仍然有效。
  final bool Function()? canCommit;

  /// 是否强制先写 `sid = no` 卸载当前字幕解码器再切换字体目录并绑定目标轨，用于确保 `libass` 即时刷新字库。
  final bool forceRebindPrimaryDecoder;
}

/// 内存直注字幕引擎单次意图执行结果。
class SubtitleMemoryApplyResult {
  /// 创建执行结果快照。
  const SubtitleMemoryApplyResult({
    required this.applied,
    required this.staleAborted,
    this.primaryTrackId,
    this.primaryContentSha1,
    this.primaryDecodedCharset,
    this.primarySubsetState,
    this.primaryOpenCcSkipReason,
    this.usedCachedMemoryTrack = false,
    this.zeroedInstantSubDelay = false,
    this.cloudSubsetApplied = false,
    this.elapsedMicros = 0,
  });

  /// 意图是否成功原子提交至 `libmpv`。
  final bool applied;

  /// 是否因中途被更新意图、切集或关播取代而主动静默中止（0 写回）。
  final bool staleAborted;

  /// 最终生效的主字幕轨道 ID（关闭时为 `null`）。
  final int? primaryTrackId;

  /// 本次主字幕处理后文本的 SHA-1 摘要。
  final String? primaryContentSha1;

  /// 本次主字幕探测到的原始字符集。
  final DetectedTextCharset? primaryDecodedCharset;

  /// 本次主字幕探测到的三态子集分类。
  final SubtitleSubsetState? primarySubsetState;

  /// 若自动模式下因三态子集保护跳过 OpenCC，则记录跳过原因。
  final String? primaryOpenCcSkipReason;

  /// 本次是否直接命中已注入内存轨去重复用（0 次重复 `sub-add`）。
  final bool usedCachedMemoryTrack;

  /// 本次挂载重映射轨时是否同步归零了瞬时 `sub-delay`。
  final bool zeroedInstantSubDelay;

  /// 本次是否成功应用了经语义校验的云端字体子集化正文。
  final bool cloudSubsetApplied;

  /// 端到端处理与内存挂载耗时（微秒）。
  final int elapsedMicros;
}

/// 已通过本机授权、正文校验的离线子集轨，提交前再次检查媒体与授权。
typedef CachedSubtitleVariant = ({String content, String? fontsDir, bool selected, bool Function() isValid});

class _PreparedMemorySlot {
  const _PreparedMemorySlot({
    this.existingTrackId,
    this.sourceFilePath,
    this.processedContent,
    this.contentSha1,
    this.decodedCharset,
    this.subsetState,
    this.openCcSkipReason,
    this.displayTitle,
    this.hasTimelineRemap = false,
    this.cloudSubsetApplied = false,
    this.isDerivedVariant = false,
  });

  final int? existingTrackId;
  final String? sourceFilePath;
  final String? processedContent;
  final String? contentSha1;
  final DetectedTextCharset? decodedCharset;
  final SubtitleSubsetState? subsetState;
  final String? openCcSkipReason;
  final String? displayTitle;
  final bool hasTimelineRemap;
  final bool cloudSubsetApplied;
  final bool isDerivedVariant;
}
