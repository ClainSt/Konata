part of 'embedded_mpv_session.dart';

/// 单次内置视频装载描述。
class EmbeddedVideoLoadRequest {
  /// 创建视频装载请求。
  const EmbeddedVideoLoadRequest({
    required this.workId,
    required this.variant,
    this.source,
    this.startSeconds = 0.0,
    this.startPlaying = true,
    this.initialWidth = 1280,
    this.initialHeight = 720,
    this.prewarmedStreamToken,
    this.prewarmedMediaTarget,
  });

  final String workId;
  final MediaVariantRecord variant;
  final MediaSourceView? source;
  final double startSeconds;

  /// 冷恢复时在装载之前恢复暂停态，避免短暂自动播放。
  final bool startPlaying;
  final int initialWidth;
  final int initialHeight;

  /// 已在后台完成首尾元数据预热的流网桥会话令牌（无缝切换下一集时直接接管，免二次建联）。
  final String? prewarmedStreamToken;

  /// 与 [prewarmedStreamToken] 对应的本地回环播放 URL。
  final String? prewarmedMediaTarget;
}

typedef _PreparedVideoMedia = ({
  String mediaTarget,
  List<String> subtitlePaths,
  List<String> audioTargets,
  String? streamToken,
});

/// 原画截图模式（严格经 FFI 参数数组传递给 `screenshot-to-file`）。
enum ScreenshotCaptureMode {
  /// 纯净视频帧（不含字幕与任何 UI 浮层）。
  pureVideo('video', '纯净原画'),

  /// 视频帧叠加原生渲染字幕（不含 UI 浮层）。
  withSubtitles('subtitles', '含字幕原画');

  const ScreenshotCaptureMode(this.mpvFlag, this.label);

  /// 传递给 `libmpv` `screenshot-to-file` 的模式参数。
  final String mpvFlag;

  /// 界面展示名称。
  final String label;
}

/// 截图落盘或相册事务发布结果。
class ScreenshotCaptureResult {
  /// 创建截图结果。
  const ScreenshotCaptureResult({required this.mode, required this.displayLabel, this.file, this.galleryUri});

  /// 本次截图模式。
  final ScreenshotCaptureMode mode;

  /// 面向用户的路径或相册位置展示文案。
  final String displayLabel;

  /// 桌面端直存作品目录的文件实体（Android 经 MediaStore 发布并清理临时文件后为 null）。
  final File? file;

  /// Android `MediaStore` 事务入库返回的内容 URI。
  final String? galleryUri;
}

/// 经上层统一播放内核互斥申请唯一底层 `LibMpvClient` 句柄的回调签名。
typedef NativeMpvClientAcquirer = Future<LibMpvClient> Function({Future<void> Function()? onEvicted});

/// 经上层统一播放内核安全释放底层 `LibMpvClient` 句柄的回调签名。
typedef NativeMpvClientReleaser = Future<void> Function(LibMpvClient client);
