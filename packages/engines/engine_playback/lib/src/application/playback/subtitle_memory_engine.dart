import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../domain/playback/ass_subset_glyph_guard.dart';
import '../../domain/playback/opencc_dictionaries.dart';
import '../../domain/playback/subtitle_content_processor.dart';
import '../../domain/playback/subtitle_timeline_remapper.dart';
import '../../domain/playback/track_preferences.dart';
import '../../domain/text/legacy_codepage_tables.dart';
import '../../domain/text/multibyte_text_decoder.dart';
import '../../infrastructure/players/libmpv_ffi.dart';
import '../../infrastructure/subtitles/fontinass_cloud_client.dart';
import 'ass_bottom_anchor.dart';
import 'unified_playback_engine.dart';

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

/// 内存级无副作用字幕引擎（`memory://` 零落盘直注 + 单一串行权威意图通道）。
///
/// 核心并发与无副作用不变量：
/// 1. 使用全仓唯一 `MultibyteTextDecoder` 在内存统一归一为 UTF-8，绝不修改 `libmpv` 全局 `sub-codepage`；
/// 2. 统一通过 `sub-add memory://<content> cached <title>` 静默入轨并由权威通道显式绑定 `sid`，
///    彻底杜绝 `sub-auto=fuzzy` 下的自动抢选轨副作用，并按内容 SHA-1 去重复用，全过程零临时磁盘文件；
/// 3. 起播自动外挂字幕、侧栏选轨、手动加字幕、OpenCC、云端子集化与离线调轴共享单调递增意图代数与单一串行提交通道；
///    任一异步边界后若意图过时或物理媒体代数已推进，立即中止并保证对 `libmpv` **0 写回**。
class SubtitleMemoryEngine {
  /// 创建内存级字幕引擎实例。
  SubtitleMemoryEngine({
    required this.clientSupplier,
    UnifiedPlaybackEngine? playbackEngine,
    this.legacyCodePageDecoder,
    this.cloudSubsetTransform,
    this.onAssContentPrepared,
    this.onTrackStateChanged,
  }) : _playbackEngine = playbackEngine,
       _activePhysicalEpoch = playbackEngine?.physicalMediaEpoch ?? 0;

  /// 提供当前活跃 `libmpv` 客户端的只读回调。
  final LibMpvClient? Function() clientSupplier;
  final UnifiedPlaybackEngine? _playbackEngine;

  /// 可选平台代码页桥接（Windows 组装根注入 `WindowsCodePageDecoder.decode`）。
  final LegacyCodePageDecoder? legacyCodePageDecoder;

  /// 可选云端 ASS 字体子集化处理回调（由上层串联 `CloudSubsetCoordinator.runCloudSubset`）。
  final Future<String?> Function(String originalAssContent)? cloudSubsetTransform;

  /// ASS 正文解码或云端子集化就绪后的回调（用于提取 `[Fonts]` UUE 字体入池并刷新 `sub-fonts-dir`）。
  final Future<void> Function(String assContent)? onAssContentPrepared;

  /// 选轨或延迟原子提交完成后触发的通知回调（供会话刷新 UI 轨道快照）。
  final void Function()? onTrackStateChanged;

  int _latestIntentVersion = 0;
  int _activePhysicalEpoch;
  bool _disposed = false;
  Future<void> _serialCommitChain = Future<void>.value();

  /// 当前物理媒体周期内已通过 `memory://` 静默挂载的轨道去重映射（`contentSha1 -> trackId`）。
  final Map<String, int> _mountedMemoryTracksBySha1 = {};

  /// 当前物理媒体周期内已挂载的外部字幕源路径与底层 `trackId` 的映射表（便于原轨复用与反查源路径）。
  final Map<String, int> _mountedTrackIdBySourcePath = {};
  final Map<String, int> _originalTrackIdBySourcePath = {};
  final Map<int, String> _sourcePathByMountedTrackId = {};
  final Set<int> _derivedMemoryTrackIds = {};
  final Set<int> _cloudSubsetTrackIds = {};
  final Map<String, int> _cloudSubsetTrackIdBySourcePath = {};
  final Map<int, String> _cloudSubsetFontsDirByTrackId = {};

  /// 当前最新权威意图版本（用于诊断与测试）。
  int get latestIntentVersion => _latestIntentVersion;

  /// 当前已挂载去重的内存轨道数量。
  int get mountedMemoryTrackCount => _mountedMemoryTracksBySha1.length;

  /// 根据已挂载的 `memory://` 轨道 ID 反查原始外挂字幕文件路径（供 OpenCC / 调轴 / 云端子集回溯）。
  String? lookupSourcePathForTrackId(int trackId) => _sourcePathByMountedTrackId[trackId];

  /// 根据原始外挂字幕文件路径查询当前物理周期已挂载的轨道 ID。
  int? lookupTrackIdForSourcePath(String filePath) => _mountedTrackIdBySourcePath[_normalizePathKey(filePath)];

  /// 根据原始外挂字幕文件路径查询未做繁简/调轴/子集化改写的原始“原文”轨道 ID。
  int? lookupOriginalTrackIdForSourcePath(String filePath) => _originalTrackIdBySourcePath[_normalizePathKey(filePath)];

  /// 根据原始外挂字幕文件路径查询当前已挂载的云端子集化轨道 ID。
  int? lookupCloudSubsetTrackIdForSourcePath(String filePath) =>
      _cloudSubsetTrackIdBySourcePath[_normalizePathKey(filePath)];

  /// 判断指定轨道 ID 是否属于云端子集化独立对比轨道。
  bool isCloudSubsetTrackId(int trackId) => _cloudSubsetTrackIds.contains(trackId);

  /// 登记指定云端子集化轨道对应的独立字体池目录，供原轨与子集轨来回切换时精准隔离字库。
  void registerCloudSubsetFontsDir(int trackId, String dirPath) {
    final trimmed = dirPath.trim();
    if (trimmed.isEmpty) return;
    _cloudSubsetFontsDirByTrackId[trackId] = trimmed;
  }

  /// 查询指定云端子集化轨道绑定的字体池目录。
  String? lookupCloudSubsetFontsDirForTrackId(int trackId) => _cloudSubsetFontsDirByTrackId[trackId];

  /// 返回当前物理周期已挂载内存字幕轨 ID 到真实原始字幕路径的只读快照（供轨道合并去重与组名提炼）。
  Map<int, String> get mountedSourcePathsSnapshot => Map<int, String>.unmodifiable(_sourcePathByMountedTrackId);

  /// 返回当前物理周期已挂载云端子集化轨道 ID 的只读集合快照（供侧栏渲染「子集化」独立对比条目）。
  Set<int> get cloudSubsetTrackIdsSnapshot => Set<int>.unmodifiable(_cloudSubsetTrackIds);

  /// 推进意图代数，令一切尚未提交的在途异步字幕加载/转换任务立即失效（0 写回）。
  int invalidatePendingIntents() {
    _latestIntentVersion += 1;
    _playbackEngine?.cancelTaskDomain(PlaybackTaskDomain.rawSubtitleFetch);
    return _latestIntentVersion;
  }

  /// 在物理媒体切换（换集/重播）时重置内存轨去重表并取消上一集全部在途任务。
  void resetForPhysicalMediaEpoch([int? nextEpoch]) {
    _activePhysicalEpoch = nextEpoch ?? (_playbackEngine?.physicalMediaEpoch ?? (_activePhysicalEpoch + 1));
    _latestIntentVersion += 1;
    _mountedMemoryTracksBySha1.clear();
    _mountedTrackIdBySourcePath.clear();
    _originalTrackIdBySourcePath.clear();
    _sourcePathByMountedTrackId.clear();
    _derivedMemoryTrackIds.clear();
    _cloudSubsetTrackIds.clear();
    _cloudSubsetTrackIdBySourcePath.clear();
    _cloudSubsetFontsDirByTrackId.clear();
  }

  /// 同步更新瞬时 `sub-delay` 并同步推进权威意图代数，防止在途异步选轨覆盖新延迟。
  void setInstantSubtitleDelay(double seconds) {
    if (_disposed) return;
    invalidatePendingIntents();
    final client = _activeUsableClient();
    if (client == null) return;
    _writeSubDelay(client, seconds);
    onTrackStateChanged?.call();
  }

  SubtitleMemoryApplyResult _staleResult(Stopwatch stopwatch) =>
      SubtitleMemoryApplyResult(applied: false, staleAborted: true, elapsedMicros: stopwatch.elapsedMicroseconds);

  bool _isIntentAlive({required int targetVersion, required int targetEpoch, required ScopedTaskToken? taskToken}) =>
      !_disposed &&
      targetVersion == _latestIntentVersion &&
      targetEpoch == _currentPhysicalEpoch() &&
      (taskToken == null || (_playbackEngine?.isTaskAlive(taskToken) ?? false));

  /// 经单一串行权威通道静默批量挂载起播发现的外挂文本字幕（`cached`），并按偏好原子选轨。
  Future<SubtitleMemoryApplyResult> mountDiscoveredExternalSubtitles({
    required List<String> textSubtitlePaths,
    required CrossEpisodeTrackMemory trackMemory,
    required TrackPreferences trackPreferences,
    bool enableCloudSubsetForSelected = false,
    Future<CachedSubtitleVariant?> Function(String path, String text)? readCachedSubset,
    SubtitleOpenCcMode Function(String path)? cachedSubsetMode,
    void Function(String dir)? applyCachedFonts,
  }) async {
    final stopwatch = Stopwatch()..start();
    if (_disposed) return _staleResult(stopwatch);

    final targetVersion = ++_latestIntentVersion;
    final targetEpoch = _currentPhysicalEpoch();
    final taskToken = _playbackEngine?.acquireTaskToken(PlaybackTaskDomain.rawSubtitleFetch);
    bool isStillCurrent() =>
        _isIntentAlive(targetVersion: targetVersion, targetEpoch: targetEpoch, taskToken: taskToken);

    // 1. 异步解码所有外挂文本字幕至 UTF-8（彻底杜绝 GBK/Big5/Shift-JIS 裸路径直传乱码）。
    final preparedSlots = <_PreparedMemorySlot>[];
    final cachedSlots = <({_PreparedMemorySlot slot, String? fontsDir, bool selected, bool Function() isValid})>[];
    for (final rawPath in textSubtitlePaths) {
      if (!isStillCurrent()) return _staleResult(stopwatch);
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty) continue;
      try {
        String? original;
        final slot = await _prepareSlot(
          SubtitleSlotRequest.memory(
            localFilePath: trimmed,
            fileName: p.basename(trimmed),
            displayTitle: p.basename(trimmed),
            enableCloudSubset: enableCloudSubsetForSelected,
          ),
          onDecoded: readCachedSubset == null ? null : (text) => original = text,
          isStillCurrent: isStillCurrent,
        );
        preparedSlots.add(slot);
        // 与请求使用完全相同的简繁正文，定位与调轴只作用于最后挂载的副本。
        if (readCachedSubset != null && !slot.cloudSubsetApplied && original != null && isStillCurrent()) {
          final mode = cachedSubsetMode?.call(trimmed) ?? SubtitleOpenCcMode.none;
          final text = original!;
          if (SubtitleContentProcessor.hasEmbeddedFonts(text)) continue;
          final input = mode == SubtitleOpenCcMode.none
              ? text
              : await _convertSubsetInput(text, mode, false, await OpenCcDictionaries.prepare());
          if (input == null || !isStillCurrent()) continue;
          final cached = await readCachedSubset(trimmed, input);
          if (cached == null || !isStillCurrent() || !cached.isValid()) continue;
          final mounted = await _prepareCachedSubset(cached.content);
          if (mounted == null || mounted.sha1Hex == slot.contentSha1) continue;
          cachedSlots.add((
            slot: _PreparedMemorySlot(
              sourceFilePath: trimmed,
              displayTitle: slot.displayTitle,
              processedContent: mounted.content,
              contentSha1: mounted.sha1Hex,
              cloudSubsetApplied: true,
            ),
            fontsDir: cached.fontsDir,
            selected: cached.selected,
            isValid: cached.isValid,
          ));
        }
      } on Object catch (error) {
        // 单个外挂字幕读取失败不影响其余可用字幕挂载。
        developer.log('可恢复异常已记录', name: 'konata.subtitle_memory_engine', error: error);
      }
    }

    if (!isStillCurrent()) return _staleResult(stopwatch);

    // 2. 入串行权威提交锁：静默 `cached` 挂载全部文本轨并显式解析写入最终 `sid`。
    final completer = Completer<SubtitleMemoryApplyResult>();
    final op = _serialCommitChain.then((_) {
      final client = isStillCurrent() ? _activeUsableClient() : null;
      if (client == null) {
        completer.complete(_staleResult(stopwatch));
        return;
      }

      for (final slot in preparedSlots) {
        final id = _ensureMountedTrack(client, slot)?.trackId;
        if (slot.cloudSubsetApplied && id != null) _commitCloudTrack(client, id);
      }
      if (!isStillCurrent()) {
        completer.complete(_staleResult(stopwatch));
        return;
      }

      // 常规偏好只在原始轨道中选择。切回原轨后，子集轨仍保留供对比，不能抢回选择。
      final chosenSub = trackMemory.subtitleDisabled
          ? null
          : trackMemory.resolveSubtitleTrack(
              client
                  .readTrackList()
                  .where(
                    (t) =>
                        enableCloudSubsetForSelected ||
                        t.type != MpvTrackType.subtitle ||
                        !_cloudSubsetTrackIds.contains(t.id),
                  )
                  .toList(),
              fallback: trackPreferences,
            );
      int? selectedTrackId;
      for (final cached in cachedSlots) {
        if (!cached.isValid()) continue;
        final id = _ensureMountedTrack(client, cached.slot)?.trackId;
        if (id == null) continue;
        _commitCloudTrack(client, id);
        if (cached.fontsDir case final dir?) registerCloudSubsetFontsDir(id, dir);
        if (cached.selected && !trackMemory.subtitleDisabled) selectedTrackId = id;
      }
      if (trackMemory.subtitleDisabled) {
        client.setPropertyString('sid', 'no');
      } else if (selectedTrackId != null) {
        if (lookupCloudSubsetFontsDirForTrackId(selectedTrackId) case final dir?) applyCachedFonts?.call(dir);
        if (client.setPropertyInt64('sid', selectedTrackId) < 0) {
          client.setPropertyString('sid', '$selectedTrackId');
        }
      } else {
        if (chosenSub != null) {
          selectedTrackId = chosenSub.id;
          if (!chosenSub.selected) {
            final rc = client.setPropertyInt64('sid', chosenSub.id);
            if (rc < 0) {
              client.setPropertyString('sid', '${chosenSub.id}');
            }
          }
        }
      }

      onTrackStateChanged?.call();
      stopwatch.stop();
      completer.complete(
        SubtitleMemoryApplyResult(
          applied: true,
          staleAborted: false,
          primaryTrackId: selectedTrackId,
          elapsedMicros: stopwatch.elapsedMicroseconds,
        ),
      );
    });
    _serialCommitChain = op.catchError((Object _, StackTrace _) {});
    return completer.future;
  }

  /// 通过单一串行权威通道提交字幕意图（支持主/副双槽、`memory://` 直注与离线调轴）。
  Future<SubtitleMemoryApplyResult> applyIntent(AuthoritativeSubtitleIntent intent) async {
    final stopwatch = Stopwatch()..start();
    if (_disposed) return _staleResult(stopwatch);

    final targetVersion = ++_latestIntentVersion;
    final targetEpoch = _currentPhysicalEpoch();
    final taskToken = _playbackEngine?.acquireTaskToken(PlaybackTaskDomain.rawSubtitleFetch);
    bool isStillCurrent() =>
        _isIntentAlive(targetVersion: targetVersion, targetEpoch: targetEpoch, taskToken: taskToken) &&
        (intent.canCommit?.call() ?? true);

    // 1. 在提交锁外完成解码、简繁转换、子集化和调轴，过期请求不能改变当前轨。
    _PreparedMemorySlot? preparedPrimary;
    try {
      if (intent.primary != null) {
        preparedPrimary = await _prepareSlot(intent.primary!, isStillCurrent: isStillCurrent);
      }
      if (!isStillCurrent()) return _staleResult(stopwatch);
      if (preparedPrimary != null &&
          (preparedPrimary.openCcSkipReason == SubtitleContentProcessor.missingGlyphs ||
              (intent.primary!.requireCloudSubset && !preparedPrimary.cloudSubsetApplied))) {
        return SubtitleMemoryApplyResult(
          applied: false,
          staleAborted: false,
          primaryOpenCcSkipReason: preparedPrimary.openCcSkipReason,
          elapsedMicros: stopwatch.elapsedMicroseconds,
        );
      }
    } on Object catch (error) {
      return SubtitleMemoryApplyResult(
        applied: false,
        staleAborted: !isStillCurrent(),
        primaryOpenCcSkipReason:
            error is CloudSubsetSemanticRejectedException && error.reason == SubtitleContentProcessor.missingGlyphs
            ? SubtitleContentProcessor.missingGlyphs
            : null,
        elapsedMicros: stopwatch.elapsedMicroseconds,
      );
    }

    // 2. 串行原子提交安全空窗：入队后再次校验意图版本与物理代数，过时任务直接 0 写回退出。
    final completer = Completer<SubtitleMemoryApplyResult>();
    final op = _serialCommitChain.then((_) {
      final client = isStillCurrent() ? _activeUsableClient() : null;
      if (client == null) {
        completer.complete(_staleResult(stopwatch));
        return;
      }

      var usedCached = false;
      int? primaryTrackId;

      if (preparedPrimary != null) {
        final mount = _ensureMountedTrack(client, preparedPrimary);
        if (mount == null) {
          completer.complete(
            SubtitleMemoryApplyResult(
              applied: false,
              staleAborted: false,
              elapsedMicros: stopwatch.elapsedMicroseconds,
            ),
          );
          return;
        }
        primaryTrackId = mount.trackId;
        usedCached = mount.reused;
      }

      // 再次核验安全空窗后执行原子选轨与延迟同步归零。
      if (!isStillCurrent()) {
        completer.complete(_staleResult(stopwatch));
        return;
      }

      final rawCurrentSid = client.getPropertyString('sid')?.trim();
      final currentSid = rawCurrentSid != null ? int.tryParse(rawCurrentSid) : null;
      final needsSelection =
          intent.forceRebindPrimaryDecoder ||
          (primaryTrackId == null ? rawCurrentSid != 'no' : currentSid != primaryTrackId);
      final cloudApplied = preparedPrimary?.cloudSubsetApplied ?? false;
      if (needsSelection && !_selectPrimary(client, intent, currentSid, primaryTrackId)) {
        if (cloudApplied && primaryTrackId != null && !usedCached) {
          _discardCloudTrack(client, primaryTrackId);
        }
        onTrackStateChanged?.call();
        completer.complete(
          SubtitleMemoryApplyResult(applied: false, staleAborted: false, elapsedMicros: stopwatch.elapsedMicroseconds),
        );
        return;
      }
      if (cloudApplied && primaryTrackId != null) _commitCloudTrack(client, primaryTrackId);

      final hasRemappedTrack = preparedPrimary?.hasTimelineRemap ?? false;
      if (hasRemappedTrack) {
        _writeSubDelay(client, 0.0, refreshIfPaused: false);
      } else if (intent.instantSubDelaySeconds != null) {
        _writeSubDelay(client, intent.instantSubDelaySeconds!, refreshIfPaused: false);
      }

      if ((needsSelection || hasRemappedTrack || intent.instantSubDelaySeconds != null) &&
          (client.getPropertyFlag('pause') ?? false)) {
        client.command(['seek', '0', 'relative', 'exact']);
      }

      // 回收已被替换且不再使用的派生内存轨（如旧 OpenCC 繁简转换或旧调轴轨），防止轨道无限累积。
      _pruneSupersededDerivedTracks(client, activePrimaryId: primaryTrackId);

      onTrackStateChanged?.call();
      stopwatch.stop();
      completer.complete(
        SubtitleMemoryApplyResult(
          applied: true,
          staleAborted: false,
          primaryTrackId: primaryTrackId,
          primaryContentSha1: preparedPrimary?.contentSha1,
          primaryDecodedCharset: preparedPrimary?.decodedCharset,
          primarySubsetState: preparedPrimary?.subsetState,
          primaryOpenCcSkipReason: preparedPrimary?.openCcSkipReason,
          usedCachedMemoryTrack: usedCached,
          zeroedInstantSubDelay: hasRemappedTrack,
          cloudSubsetApplied: preparedPrimary?.cloudSubsetApplied ?? false,
          elapsedMicros: stopwatch.elapsedMicroseconds,
        ),
      );
    });
    _serialCommitChain = op.catchError((Object _, StackTrace _) {});
    return completer.future;
  }

  /// 释放字幕引擎并作废所有尚未完成的在途意图。
  void dispose() {
    _disposed = true;
    _latestIntentVersion += 1;
    OpenCcDictionaries.release();
    LegacyCodePageTables.release();
    _mountedMemoryTracksBySha1.clear();
    _mountedTrackIdBySourcePath.clear();
    _originalTrackIdBySourcePath.clear();
    _sourcePathByMountedTrackId.clear();
    _derivedMemoryTrackIds.clear();
    _cloudSubsetTrackIds.clear();
    _cloudSubsetTrackIdBySourcePath.clear();
    _cloudSubsetFontsDirByTrackId.clear();
  }

  void _pruneSupersededDerivedTracks(LibMpvClient client, {required int? activePrimaryId}) {
    if (_derivedMemoryTrackIds.isEmpty) return;
    final staleIds = <int>[
      for (final id in _derivedMemoryTrackIds)
        if (id != activePrimaryId) id,
    ];
    for (final staleId in staleIds) {
      final rc = client.command(['sub-remove', '$staleId']);
      if (rc >= 0) {
        _derivedMemoryTrackIds.remove(staleId);
        _sourcePathByMountedTrackId.remove(staleId);
        _mountedMemoryTracksBySha1.removeWhere((_, id) => id == staleId);
        _mountedTrackIdBySourcePath.removeWhere((_, id) => id == staleId);
      }
    }
  }

  int _currentPhysicalEpoch() {
    return _playbackEngine?.physicalMediaEpoch ?? _activePhysicalEpoch;
  }

  LibMpvClient? _activeUsableClient() {
    final client = clientSupplier();
    if (_disposed || client == null || client.isDisposed || !client.isInitialized) {
      return null;
    }
    return client;
  }

  static String _normalizePathKey(String rawPath) => rawPath.trim().replaceAll('\\', '/').toLowerCase();

  /// 大体积外挂特效字幕（>= 64 KiB）转入后台 Worker Isolate 执行解码、OpenCC 转换与离线调轴。
  static const int _isolateOffloadBytes = 64 * 1024;

  static ({String content, String sha1Hex, SubtitleSubsetState subsetState, String? openCcSkipReason})
  _processAndRemapText({
    required String workingText,
    required SubtitleOpenCcMode openCcMode,
    required bool forceOverrideSubsetGuard,
    required SubtitleTimelineTransform timelineTransform,
    required SubtitleTextFormat detectedFormat,
    required Uint8List? openCcArchive,
    String? fileName,
  }) {
    if (openCcArchive != null) OpenCcDictionaries.usePrepared(openCcArchive);
    final processed = SubtitleContentProcessor.process(
      content: workingText,
      mode: openCcMode,
      forceOverrideSubsetGuard: forceOverrideSubsetGuard,
    );
    // 自带字库的外挂不会送往云端。转换新增的字形无法显示时，保留原来的整条轨道。
    final missingGlyphs =
        processed.converted &&
        detectedFormat == SubtitleTextFormat.ass &&
        SubtitleContentProcessor.hasEmbeddedFonts(workingText) &&
        AssSubsetGlyphGuard.missingCodePoints(processed.content).isNotEmpty;
    final remapped = SubtitleTimelineRemapper.remap(
      content: missingGlyphs ? workingText : processed.content,
      transform: timelineTransform,
      format: detectedFormat,
      fileName: fileName,
    );
    final mounted = _prepareMountText(remapped, detectedFormat);
    return (
      content: mounted.content,
      sha1Hex: mounted.sha1Hex,
      subsetState: processed.subsetState,
      openCcSkipReason: missingGlyphs ? SubtitleContentProcessor.missingGlyphs : processed.skipReason,
    );
  }

  // 定位换算只作用于内存挂载副本。摘要与最终送给播放器的内容一致，控制栏显隐无需重新挂轨。
  static ({String content, String sha1Hex}) _prepareMountText(String content, SubtitleTextFormat format) {
    final mounted = format == SubtitleTextFormat.ass ? normalizeAssBottomAnchors(content) : content;
    return (content: mounted, sha1Hex: sha1.convert(utf8.encode(mounted)).toString());
  }

  static Future<({String content, String sha1Hex})?> _prepareCachedSubset(String content) => Isolate.run(() {
    if (AssSubsetGlyphGuard.missingCodePoints(content).isNotEmpty) return null;
    return _prepareMountText(content, SubtitleTextFormat.ass);
  });

  // 缓存回放和首次请求共享同一转换步骤。保持覆写标签、日文和原始时间轴不变。
  static Future<String?> _convertSubsetInput(
    String text,
    SubtitleOpenCcMode mode,
    bool forceOverride,
    Uint8List archive,
  ) => Isolate.run(() {
    OpenCcDictionaries.usePrepared(archive);
    final processed = SubtitleContentProcessor.process(
      content: text,
      mode: mode,
      forceOverrideSubsetGuard: forceOverride,
    );
    return processed.skipReason == null ? processed.content : null;
  });

  static Future<bool> _hasMissingGlyphs(String text) =>
      Isolate.run(() => AssSubsetGlyphGuard.missingCodePoints(text).isNotEmpty);

  Future<_PreparedMemorySlot> _prepareSlot(
    SubtitleSlotRequest request, {
    required bool Function() isStillCurrent,
    void Function(String)? onDecoded,
  }) async {
    if (request.existingTrackId != null) {
      return _PreparedMemorySlot(existingTrackId: request.existingTrackId, displayTitle: request.displayTitle);
    }

    Uint8List rawBytes;
    final trimmedLocalPath = request.localFilePath?.trim();
    if (request.loadBytes != null) {
      rawBytes = await request.loadBytes!();
    } else if (trimmedLocalPath != null && trimmedLocalPath.isNotEmpty) {
      rawBytes = await File(trimmedLocalPath).readAsBytes();
    } else {
      throw StateError('字幕槽位既未指定轨道 ID，也未提供字节加载源');
    }

    final useIsolate = rawBytes.length >= _isolateOffloadBytes;
    final fileNameHint = request.fileName ?? trimmedLocalPath;
    final openCcArchive = request.openCcMode == SubtitleOpenCcMode.none ? null : await OpenCcDictionaries.prepare();
    final needsFontHook = (request.enableCloudSubset && cloudSubsetTransform != null) || onAssContentPrepared != null;

    // 无字体处理钩子时只启动一次后台任务。需要查询缓存时一并带回原文，避免二次解码。
    if (useIsolate && legacyCodePageDecoder == null && !needsFontHook) {
      final keepOriginal = onDecoded != null;
      final openCcMode = request.openCcMode;
      final forceOverride = request.forceOverrideSubsetGuard;
      final transform = request.timelineTransform;
      Future<
        ({
          DetectedTextCharset charset,
          String? original,
          String content,
          String sha1Hex,
          SubtitleSubsetState subsetState,
          String? openCcSkipReason,
        })?
      >
      processInWorker(Uint8List? legacyArchive) {
        final transferable = TransferableTypedData.fromList([rawBytes]);
        return Isolate.run(() {
          final bytes = transferable.materialize().asUint8List();
          final unicode = MultibyteTextDecoder.decodeUnicode(bytes);
          if (unicode == null && legacyArchive == null) return null;
          if (legacyArchive != null) {
            LegacyCodePageTables.usePrepared(legacyArchive);
          }
          final decoded = unicode ?? MultibyteTextDecoder.decodeWithInfo(bytes);
          final format = SubtitleTimelineRemapper.detectFormat(decoded.text, fileName: fileNameHint);
          final out = _processAndRemapText(
            workingText: decoded.text,
            openCcMode: openCcMode,
            forceOverrideSubsetGuard: forceOverride,
            timelineTransform: transform,
            detectedFormat: format,
            openCcArchive: openCcArchive,
            fileName: fileNameHint,
          );
          return (
            charset: decoded.charset,
            original: keepOriginal ? decoded.text : null,
            content: out.content,
            sha1Hex: out.sha1Hex,
            subsetState: out.subsetState,
            openCcSkipReason: out.openCcSkipReason,
          );
        });
      }

      final result = await processInWorker(null) ?? (await processInWorker(await LegacyCodePageTables.prepare()))!;
      if (result.original case final original?) onDecoded?.call(original);
      return _PreparedMemorySlot(
        sourceFilePath: trimmedLocalPath,
        processedContent: result.content,
        contentSha1: result.sha1Hex,
        decodedCharset: result.charset,
        subsetState: result.subsetState,
        openCcSkipReason: result.openCcSkipReason,
        displayTitle: request.displayTitle ?? request.fileName,
        hasTimelineRemap: request.hasTimelineRemap,
        cloudSubsetApplied: false,
        isDerivedVariant: request.openCcMode != SubtitleOpenCcMode.none || request.hasTimelineRemap,
      );
    }

    final decoded = await MultibyteTextDecoder.decodeWithInfoAsync(
      rawBytes,
      legacyDecoder: legacyCodePageDecoder,
      offload: useIsolate,
    );
    onDecoded?.call(decoded.text);
    var workingText = decoded.text;
    var cloudApplied = false;

    final detectedFormat = SubtitleTimelineRemapper.detectFormat(workingText, fileName: fileNameHint);

    // 先确定整集实际需要的文字，再请求字库。回包已经按目标正文提取字体，禁止二次转换。
    var remainingMode = request.openCcMode;
    if (request.enableCloudSubset &&
        detectedFormat == SubtitleTextFormat.ass &&
        cloudSubsetTransform != null &&
        !SubtitleContentProcessor.hasEmbeddedFonts(workingText) &&
        isStillCurrent()) {
      final input = remainingMode == SubtitleOpenCcMode.none
          ? workingText
          : await _convertSubsetInput(workingText, remainingMode, request.forceOverrideSubsetGuard, openCcArchive!);
      if (input != null && isStillCurrent()) {
        remainingMode = SubtitleOpenCcMode.none;
        workingText = input;
        final subsetted = await cloudSubsetTransform!(input);
        if (subsetted != null && subsetted.isNotEmpty && isStillCurrent()) {
          if (await _hasMissingGlyphs(subsetted)) {
            return const _PreparedMemorySlot(openCcSkipReason: SubtitleContentProcessor.missingGlyphs);
          }
          workingText = subsetted;
          cloudApplied = true;
        }
      }
    }

    final textForWorker = workingText;
    final openCcMode = remainingMode;
    final remainingArchive = openCcMode == SubtitleOpenCcMode.none ? null : openCcArchive;
    final forceOverride = request.forceOverrideSubsetGuard;
    final transform = request.timelineTransform;
    // 小字幕经云端补入嵌入字体后可能扩展到数十 MiB。
    final out = useIsolate || textForWorker.length >= _isolateOffloadBytes
        ? await Isolate.run(
            () => _processAndRemapText(
              workingText: textForWorker,
              openCcMode: openCcMode,
              forceOverrideSubsetGuard: forceOverride,
              timelineTransform: transform,
              detectedFormat: detectedFormat,
              openCcArchive: remainingArchive,
              fileName: fileNameHint,
            ),
          )
        : _processAndRemapText(
            workingText: textForWorker,
            openCcMode: openCcMode,
            forceOverrideSubsetGuard: forceOverride,
            timelineTransform: transform,
            detectedFormat: detectedFormat,
            openCcArchive: remainingArchive,
            fileName: fileNameHint,
          );

    // 过期或缺字的结果不参与字库切换，也不覆盖当前轨道的字体目录。
    if (detectedFormat == SubtitleTextFormat.ass &&
        onAssContentPrepared != null &&
        out.openCcSkipReason != SubtitleContentProcessor.missingGlyphs &&
        SubtitleContentProcessor.hasEmbeddedFonts(workingText) &&
        isStillCurrent()) {
      await onAssContentPrepared!(workingText);
    }

    return _PreparedMemorySlot(
      sourceFilePath: trimmedLocalPath,
      processedContent: out.content,
      contentSha1: out.sha1Hex,
      decodedCharset: decoded.charset,
      subsetState: out.subsetState,
      openCcSkipReason: out.openCcSkipReason,
      displayTitle: request.displayTitle ?? request.fileName,
      hasTimelineRemap: request.hasTimelineRemap,
      cloudSubsetApplied: cloudApplied,
      isDerivedVariant: request.openCcMode != SubtitleOpenCcMode.none || request.hasTimelineRemap,
    );
  }

  // 保留旧子集，直到新轨的字库和 sid 都切换成功。失败时按同一顺序恢复字库和原轨。
  bool _selectPrimary(LibMpvClient client, AuthoritativeSubtitleIntent intent, int? current, int? target) {
    bool writeSid(int? id) => id == null
        ? client.setPropertyString('sid', 'no') >= 0
        : client.setPropertyInt64('sid', id) >= 0 || client.setPropertyString('sid', '$id') >= 0;

    final rebind =
        intent.forceRebindPrimaryDecoder ||
        _cloudSubsetTrackIds.contains(current) ||
        _cloudSubsetTrackIds.contains(target);
    if (current != null && current > 0 && target != null && rebind && !writeSid(null)) return false;
    try {
      if (target == null && !writeSid(null)) return false;
      intent.beforeSelectPrimary?.call(target);
      if (target == null || writeSid(target)) return true;
    } on Object catch (error) {
      developer.log('切换字幕失败，尝试恢复原轨', name: 'konata.subtitle_memory_engine', error: error);
    }
    try {
      intent.beforeSelectPrimary?.call(current);
    } on Object catch (error) {
      developer.log('恢复字幕字库失败', name: 'konata.subtitle_memory_engine', error: error);
    }
    writeSid(current);
    return false;
  }

  void _commitCloudTrack(LibMpvClient client, int id) {
    final path = _sourcePathByMountedTrackId[id];
    if (path == null) return;
    final key = _normalizePathKey(path);
    final old = _cloudSubsetTrackIdBySourcePath[key];
    _cloudSubsetTrackIdBySourcePath[key] = id;
    if (old != null && old != id) _discardCloudTrack(client, old);
  }

  void _discardCloudTrack(LibMpvClient client, int id) {
    if (client.command(['sub-remove', '$id']) < 0) return;
    _cloudSubsetTrackIds.remove(id);
    _cloudSubsetFontsDirByTrackId.remove(id);
    _sourcePathByMountedTrackId.remove(id);
    _mountedMemoryTracksBySha1.removeWhere((_, trackId) => trackId == id);
  }

  ({int trackId, bool reused})? _ensureMountedTrack(LibMpvClient client, _PreparedMemorySlot slot) {
    if (slot.existingTrackId != null) {
      return (trackId: slot.existingTrackId!, reused: true);
    }
    final content = slot.processedContent;
    final contentSha1 = slot.contentSha1;
    if (content == null || contentSha1 == null) return null;

    final existingTracks = client.readTrackList();
    final existingSubIds = <int>{
      for (final track in existingTracks)
        if (track.type == MpvTrackType.subtitle) track.id,
    };

    // 按「规范化源路径 + 内容 SHA-1」隔离去重键，避免不同外挂文件经 OpenCC 转换后撞同内容 SHA-1 互相覆盖源路径归属。
    final sourceKey = (slot.sourceFilePath != null && slot.sourceFilePath!.isNotEmpty)
        ? _normalizePathKey(slot.sourceFilePath!)
        : '';
    final cacheKey = sourceKey.isEmpty ? contentSha1 : '$sourceKey::$contentSha1';

    // 命中当前物理周期已挂载且仍在 track-list 中的同源同内容内存轨，直接去重复用。
    final cachedId = _mountedMemoryTracksBySha1[cacheKey];
    if (cachedId != null && existingSubIds.contains(cachedId)) {
      if (slot.cloudSubsetApplied) {
        _cloudSubsetTrackIds.add(cachedId);
        if (sourceKey.isNotEmpty) {
          _sourcePathByMountedTrackId.putIfAbsent(cachedId, () => slot.sourceFilePath!);
        }
      } else if (sourceKey.isNotEmpty) {
        if (!slot.isDerivedVariant) {
          _originalTrackIdBySourcePath[sourceKey] = cachedId;
          _mountedTrackIdBySourcePath[sourceKey] = cachedId;
        }
        _sourcePathByMountedTrackId.putIfAbsent(cachedId, () => slot.sourceFilePath!);
      }
      return (trackId: cachedId, reused: true);
    }

    final title = (slot.displayTitle != null && slot.displayTitle!.trim().isNotEmpty)
        ? slot.displayTitle!.trim()
        : 'KonataMem_${contentSha1.substring(0, 8)}';

    // 统一使用 `cached` 静默载入 `track-list`，即使开启 `sub-auto=fuzzy` 亦绝不自动抢选 `sid`，
    // 由单一串行权威意图通道显式提交最终 `sid`。
    final rc = client.command(['sub-add', 'memory://$content', 'cached', title]);
    if (rc < 0) return null;

    final refreshedTracks = client.readTrackList();
    int? mountedId;
    for (final track in refreshedTracks) {
      if (track.type == MpvTrackType.subtitle && !existingSubIds.contains(track.id)) {
        mountedId = track.id;
      }
    }
    // 原文、繁简和子集共用标题。没有新增轨道时不能用旧轨冒充本次挂载结果。
    if (mountedId == null) return null;
    final resolvedTrackId = mountedId;
    _mountedMemoryTracksBySha1[cacheKey] = resolvedTrackId;
    if (slot.cloudSubsetApplied) {
      // 云端子集化轨与原字幕轨并存，严禁覆盖原轨映射，也不纳入自动回收集合，支持随时来回切换对比。
      _cloudSubsetTrackIds.add(resolvedTrackId);
      if (sourceKey.isNotEmpty) {
        _sourcePathByMountedTrackId[resolvedTrackId] = slot.sourceFilePath!;
      }
      return (trackId: resolvedTrackId, reused: false);
    }
    if (slot.isDerivedVariant) {
      _derivedMemoryTrackIds.add(resolvedTrackId);
    }
    if (sourceKey.isNotEmpty) {
      if (!slot.isDerivedVariant) {
        _originalTrackIdBySourcePath[sourceKey] = resolvedTrackId;
        _mountedTrackIdBySourcePath[sourceKey] = resolvedTrackId;
      } else {
        _mountedTrackIdBySourcePath.putIfAbsent(sourceKey, () => resolvedTrackId);
      }
      _sourcePathByMountedTrackId[resolvedTrackId] = slot.sourceFilePath!;
    }
    return (trackId: resolvedTrackId, reused: false);
  }

  void _writeSubDelay(LibMpvClient client, double seconds, {bool refreshIfPaused = true}) {
    final rc = client.setPropertyDouble('sub-delay', seconds);
    if (rc < 0) {
      client.setPropertyString('sub-delay', seconds.toStringAsFixed(2));
    }
    if (refreshIfPaused && (client.getPropertyFlag('pause') ?? false)) {
      client.command(['seek', '0', 'relative', 'exact']);
    }
  }
}
