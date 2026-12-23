import 'dart:io';

import '../../domain/playback/ass_semantic_verifier.dart';
import '../../domain/playback/subtitle_content_processor.dart';
import '../../infrastructure/subtitles/fontinass_cloud_client.dart';
import 'unified_playback_engine.dart';

/// 同一次应用启动中记住用户处理过的字幕来源和最后选中的子集轨，不跨播放复用原生轨道 ID。
final class CloudSubsetTrackMemory {
  final _modes = <String, SubtitleOpenCcMode>{};
  final _added = <String>{};
  String? _selected;

  static String _key(String path) => path.trim().replaceAll('\\', '/');

  bool contains(String path) => _modes.containsKey(_key(path));
  bool selected(String path) => _key(path) == _selected;
  SubtitleOpenCcMode modeFor(String path) => _modes[_key(path)] ?? SubtitleOpenCcMode.none;
  Iterable<String> get manuallyAdded => _added.where(contains);

  void markManual(String path) => _added.add(path);

  // 取消选中时保留各个来源最近一次成功使用的模式，供重新进入本集时只读查找。
  void select(String? path, {SubtitleOpenCcMode mode = SubtitleOpenCcMode.none}) {
    _selected = path == null ? null : _key(path);
    if (_selected case final key?) _modes[key] = mode;
  }
}

/// 云端子集化按域编排协调器（严格绑定 `PlaybackTaskDomain.cloudSubset` 与逐 Origin 撤权即时中止）。
///
/// 关闭开关取消整个子集化域，撤销来源只中断该来源请求，不影响其余播放任务域。
class CloudSubsetCoordinator {
  /// 创建云端子集化协调器。
  CloudSubsetCoordinator({required this.playbackEngine, required this.cloudClient});

  /// 统一播放四维代数引擎。
  final UnifiedPlaybackEngine playbackEngine;

  /// FontInAss 纯净云端子集化客户端。
  final FontInAssCloudClient cloudClient;

  final Map<CloudSubsetOrigin, Set<CloudSubsetCancellationHandle>> _activeHandlesByOrigin = {};
  final _tracks = <(String, String), CloudSubsetTrackMemory>{};

  /// 播放器控制器可以销毁重建，记忆只随应用级协调器存活。
  CloudSubsetTrackMemory? tracksFor(String episodeId, String variantId, {bool create = false}) {
    final key = (episodeId, variantId);
    return create ? _tracks.putIfAbsent(key, CloudSubsetTrackMemory.new) : _tracks[key];
  }

  /// 授权指定服务地址 Origin。
  CloudSubsetOrigin authorizeOrigin(Uri endpointUri) {
    return cloudClient.authorizationStore.grant(endpointUri);
  }

  /// 撤销指定 Origin 授权并即时中止该 Origin 上全部在途云端子集化请求，
  /// 仅取消 `PlaybackTaskDomain.cloudSubset` 域而不影响其余三个异步域。
  void revokeOriginAndCancel(Uri endpointUri) {
    final origin = CloudSubsetOrigin.fromUri(endpointUri);
    cloudClient.authorizationStore.revoke(endpointUri);
    final handles = _activeHandlesByOrigin.remove(origin);
    if (handles != null) {
      for (final handle in handles) {
        handle.cancel();
      }
    }
  }

  /// 仅取消全部在途云端子集化任务（不触碰其他播放任务域）。
  void cancelAllCloudSubsetTasks() {
    playbackEngine.cancelTaskDomain(PlaybackTaskDomain.cloudSubset);
    for (final handles in _activeHandlesByOrigin.values) {
      for (final handle in handles) {
        handle.cancel();
      }
    }
    _activeHandlesByOrigin.clear();
  }

  /// 在 `PlaybackTaskDomain.cloudSubset` 独立分域内执行云端字体子集化。
  Future<CloudSubsetResult> runCloudSubset({
    required Uri endpointUri,
    required String originalAssContent,
    bool automatic = false,
  }) async {
    final origin = CloudSubsetOrigin.fromUri(endpointUri);
    // 新意图取代旧意图时同时断开在途连接，不等待下一段响应。
    cancelAllCloudSubsetTasks();
    final token = playbackEngine.acquireTaskToken(PlaybackTaskDomain.cloudSubset);
    final handle = CloudSubsetCancellationHandle();
    _activeHandlesByOrigin.putIfAbsent(origin, () => <CloudSubsetCancellationHandle>{}).add(handle);

    Future<CloudSubsetResult> submit() => cloudClient.requestSubset(
      endpointUri: endpointUri,
      originalAssContent: originalAssContent,
      requireEmbeddedFonts: true,
      cancellation: handle,
      isTaskAlive: () => playbackEngine.isTaskAlive(token),
    );
    try {
      final elapsed = Stopwatch()..start();
      try {
        return await submit();
      } on Object catch (error) {
        if (!automatic ||
            (error is! SocketException && error is! CloudSubsetUnavailableException) ||
            elapsed.elapsed >= const Duration(seconds: 5)) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 350));
        // 退避期间可能已换集、撤权或关闭开关，重用同一令牌，不能新建任务抢占新轨。
        if (handle.isCancelled || !playbackEngine.isTaskAlive(token)) throw const CloudSubsetCancelledException();
        return await submit();
      }
    } finally {
      final bucket = _activeHandlesByOrigin[origin];
      bucket?.remove(handle);
      if (bucket != null && bucket.isEmpty) {
        _activeHandlesByOrigin.remove(origin);
      }
    }
  }
}
