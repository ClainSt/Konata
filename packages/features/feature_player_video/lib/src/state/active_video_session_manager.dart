import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/video_session_models.dart';
import 'video_playback_controller.dart';
import 'video_playback_state.dart';

/// 构建独立视频播放控制器的工厂回调（由外层薄胶水注入具体依赖）。
typedef VideoPlaybackControllerFactory = VideoPlaybackController Function();

/// 全局跨路由活跃视频会话总管（零 Riverpod 纯状态管理器）。
///
/// 负责将当前活跃的 [VideoPlaybackController] 提升出路由局部生命周期，
/// 保证用户收拢至跨页 16:9 悬浮视频小窗或从小窗回弹全屏舞台时绝不重建底层解码会话。
class ActiveVideoSessionManager extends ChangeNotifier {
  /// 创建全局活跃视频会话总管。
  ActiveVideoSessionManager({required this._controllerFactory});

  final VideoPlaybackControllerFactory _controllerFactory;

  VideoLaunchRequest? _activeRequest;
  VideoPlaybackController? _controller;
  bool _stageExpanded = false;
  bool _disposed = false;
  bool _closeInProgress = false;
  Object? _stageRouteOwner;
  VideoPlaybackController? _systemPipOwner;
  // 原生会话关闭与退出动画的通知器生命周期分离，旧路由回弹期间也可能重叠。
  final _stageRouteControllers =
      Map<Object, VideoPlaybackController>.identity();
  final _retiredControllers = <VideoPlaybackController>{};

  /// 当前活跃视频起播请求（无活跃会话时为 `null`）。
  VideoLaunchRequest? get activeRequest => _activeRequest;

  /// 当前跨页保活的视频播放控制器实例。
  VideoPlaybackController? get controller => _controller;

  /// 当前全屏视频舞台是否正处于前台展开态。
  bool get isStageExpanded => _stageExpanded;

  /// 当前是否存在已激活的跨页视频会话。
  bool get hasActiveSession => _controller != null && _activeRequest != null;

  /// 当前是否应于应用根层展示跨页可拖拽 16:9 悬浮视频小窗。
  bool get shouldShowFloatingMiniPlayer =>
      _controller != null &&
      !_stageExpanded &&
      _controller!.state.miniMode == VideoMiniMode.floating;

  /// 原生画中画操作只作用于已确认进入画中画且仍存活的会话。
  VideoPlaybackController? get systemPipController {
    final owner = _currentSystemPipOwner;
    return owner?.systemPipActive == true ? owner : null;
  }

  VideoPlaybackController? get _currentSystemPipOwner {
    final owner = _systemPipOwner;
    return !_disposed &&
            !_closeInProgress &&
            identical(owner, _controller) &&
            owner?.state.isClosing == false
        ? owner
        : null;
  }

  /// 系统退出回调可能先于滑走回调，保留进入时的会话归属直至关闭。
  void handleSystemPipModeChanged(bool active) {
    if (_disposed || _closeInProgress) return;
    if (active) {
      final ctrl = _controller;
      if (ctrl == null ||
          !_stageExpanded ||
          ctrl.state.isMiniPlayer ||
          !ctrl.state.hasFirstFrame ||
          ctrl.state.isInitializing ||
          ctrl.state.isClosing ||
          ctrl.state.audioOnlyMode ||
          ctrl.state.errorMessage != null) {
        return;
      }
      _systemPipOwner = ctrl;
      ctrl.setSystemPipActive(true);
    } else {
      _currentSystemPipOwner?.setSystemPipActive(false);
    }
  }

  /// 忽略没有已确认会话归属的滑走事件，避免暂停后续新开的播放器。
  Future<void> handleSystemPipDismissed() async {
    final owner = _currentSystemPipOwner;
    if (owner == null) return;
    _systemPipOwner = null;
    await owner.dismissSystemPip();
  }

  /// 入口分流与实际打开共用目标判定，避免小窗切集后复用最初的文件。
  bool canReuseSession(VideoLaunchRequest request) {
    final current = _activeRequest;
    return !_disposed &&
        !_closeInProgress &&
        _controller?.state.isClosing == false &&
        current != null &&
        request.matchesTarget(
          current.workId,
          current.episodeId,
          current.variantId,
        );
  }

  /// 启动新的视频播放会话，或对同作品同分集同版本的既有会话原地回弹复用（零重新解码）。
  Future<VideoPlaybackController> openOrReuseSession(
    VideoLaunchRequest request, {
    required Object routeOwner,
  }) async {
    if (_disposed) throw StateError('视频会话管理器已关闭');
    if (_closeInProgress) throw StateError('原播放会话正在关闭');
    final existing = _controller;
    if (existing != null && canReuseSession(request)) {
      if (existing.state.desktopMiniLayoutPending) {
        throw StateError('原播放会话正在切换窗口');
      }
      if (existing.state.isMiniPlayer) {
        await existing.exitMiniPlayerToStage();
        if (existing.state.isMiniPlayer) throw StateError('无法恢复播放舞台');
      }
      // 等待原生窗口回弹时，旧会话可能已收到关闭请求。
      if (_disposed ||
          _closeInProgress ||
          !identical(_controller, existing) ||
          existing.state.isClosing) {
        throw StateError('原播放会话正在关闭');
      }
      _stageRouteOwner = routeOwner;
      _stageRouteControllers[routeOwner] = existing;
      _stageExpanded = true;
      _safeNotify();
      return existing;
    }

    if (existing != null) {
      if (!await closeActiveSession()) throw StateError('无法关闭原播放会话');
    }

    if (_disposed) throw StateError('视频会话管理器已关闭');
    final created = _controllerFactory();
    created.addListener(_onControllerChanged);
    _controller = created;
    _activeRequest = request;
    _stageRouteOwner = routeOwner;
    _stageRouteControllers[routeOwner] = created;
    _stageExpanded = true;
    unawaited(created.initialize(request));
    _safeNotify();
    return created;
  }

  /// 将既有活跃视频会话切入跨页 16:9 悬浮小窗态（保持解码会话存活，仅通知全屏路由收起）。
  Future<void> collapseToFloatingMini() async {
    final ctrl = _controller;
    if (ctrl == null || _disposed || _closeInProgress) return;
    await ctrl.enterMiniPlayer(desktopAlwaysOnTop: false);
    if (_disposed || _closeInProgress || !identical(_controller, ctrl)) return;
    _stageExpanded = ctrl.state.miniMode != VideoMiniMode.floating;
    _safeNotify();
  }

  /// 标记全屏视频舞台路由已退场；若未进入悬浮小窗态则同步安全销毁会话。
  void handleStageRoutePopped(Object routeOwner) {
    if (_disposed) return;
    final released = _stageRouteControllers.remove(routeOwner);
    if (released != null &&
        !_stageRouteControllers.containsValue(released) &&
        _retiredControllers.remove(released)) {
      released.dispose();
    }
    if (!identical(_stageRouteOwner, routeOwner)) return;
    _stageRouteOwner = null;
    final ctrl = _controller;
    if (ctrl == null) {
      _stageExpanded = false;
      _safeNotify();
      return;
    }
    _stageExpanded = false;
    if (ctrl.state.miniMode != VideoMiniMode.floating) {
      unawaited(closeActiveSession());
    } else {
      _safeNotify();
    }
  }

  /// 彻底关闭当前活跃视频会话并释放全部原生解码资源。
  Future<bool> closeActiveSession() async {
    if (_closeInProgress) return false;
    final ctrl = _controller;
    if (ctrl == null) return true;
    _closeInProgress = true;
    try {
      await ctrl.closeSession();
    } catch (_) {
      if (!ctrl.state.isClosing) {
        ctrl.showTransientNotice('窗口恢复失败，请重试', isError: true);
        return false;
      }
      // 解码器已进入关闭阶段时，即使清理异常也不能继续使用该实例。
    } finally {
      _closeInProgress = false;
    }
    if (identical(_controller, ctrl)) {
      _systemPipOwner = null;
      _controller = null;
      _activeRequest = null;
      _stageRouteOwner = null;
      _stageExpanded = false;
      _safeNotify();
      ctrl.removeListener(_onControllerChanged);
      if (_stageRouteControllers.containsValue(ctrl)) {
        _retiredControllers.add(ctrl);
      } else {
        ctrl.dispose();
      }
    }
    return true;
  }

  Future<void> _disposeOldController(VideoPlaybackController ctrl) async {
    try {
      await ctrl.closeSession();
    } finally {
      ctrl.dispose();
    }
  }

  void _onControllerChanged() {
    final state = _controller?.state;
    final work = state?.currentWork;
    final current = _activeRequest;
    if (state != null &&
        work != null &&
        state.hasPlayableMedia &&
        (current?.workId != work.id ||
            current?.episodeId != state.currentEpisode.id ||
            current?.variantId != state.currentVariant.id)) {
      // 原地切集、换版与换季不会重建舞台路由，回弹目标须跟随已接纳的媒体。
      _activeRequest = VideoLaunchRequest(
        workId: work.id,
        episodeId: state.currentEpisode.id,
        variantId: state.currentVariant.id,
      );
    }
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    final ctrl = _controller;
    _systemPipOwner = null;
    _controller = null;
    _activeRequest = null;
    _stageRouteOwner = null;
    _stageExpanded = false;
    if (ctrl != null) {
      ctrl.removeListener(_onControllerChanged);
      unawaited(_disposeOldController(ctrl));
    }
    _stageRouteControllers.clear();
    for (final retired in _retiredControllers) {
      retired.dispose();
    }
    _retiredControllers.clear();
    super.dispose();
  }
}
