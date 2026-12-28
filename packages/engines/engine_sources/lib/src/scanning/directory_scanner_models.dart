part of 'directory_scanner.dart';

/// 目录扫描产出的单个媒体文件条目（与上层刮削引擎解耦的纯值对象）。
class ScannedFileEntry {
  /// 创建文件条目记录。
  const ScannedFileEntry({
    required this.relativePath,
    required this.fileName,
    required this.fileSize,
    required this.assetKind,
    this.remoteFileId,
    this.externalSubtitles = const <String>[],
    this.subtitleGroupHint,
  });

  /// 相对于媒体源根目录的标准化斜杠路径。
  final String relativePath;

  /// 纯文件名。
  final String fileName;

  /// 文件字节大小。
  final int fileSize;

  /// 资产类型（视频、音频 CD 或扫图）。
  final AssetKind assetKind;

  /// 云盘文件的稳定标识；非云盘或旧快照未知时为空。
  final String? remoteFileId;

  /// 已匹配的外挂字幕相对路径列表。
  final List<String> externalSubtitles;

  /// 字幕文件名附带的字幕组提示。
  final String? subtitleGroupHint;
}

/// 目录扫描结果。
class DirectoryScanResult {
  /// 创建扫描结果实例。
  const DirectoryScanResult({
    required this.files,
    required this.nfoByFolder,
    required this.scannedDirectories,
    this.localCoverByFolder = const <String, String>{},
    this.folderVideoCounts = const <String, int>{},
    this.cancelled = false,
    this.ignoredCopies = const {},
    this.listedSubtitles = const {},
    this.reusedDirectories = 0,
    this.rateLimitHits = 0,
    this.resumedFromCheckpoint = false,
    this.snapshot,
  });

  /// 已归类与关联外挂字幕后的媒体文件条目列表。
  final List<ScannedFileEntry> files;

  /// 本次实际列出的字幕，含因匹配歧义而未绑定到视频的条目。
  final Set<String> listedSubtitles;

  /// 保留物理存在证据，防止旧库中曾收录的副本被列为缺失。
  final Set<ScannedFileEntry> ignoredCopies;

  /// 目录相对路径到 `.nfo` 文本内容的映射。
  final Map<String, String> nfoByFolder;

  /// 仅限本地磁盘源扫描时顺手识别的目录封面相对路径。
  final Map<String, String> localCoverByFolder;

  /// 本次遍历的目录总数（含快照直接复用的目录）。
  final int scannedDirectories;

  /// 各已遍历目录对应的视频文件计数。
  final Map<String, int> folderVideoCounts;

  /// 本次遍历是否因用户取消而提前中断。
  final bool cancelled;

  /// 本次扫描通过目录快照验证标识命中或断点恢复免网络请求的目录数。
  final int reusedDirectories;

  /// 目录与附属信息读取时进入限流退避的次数。
  final int rateLimitHits;

  /// 本次扫描是否自未完成断点检查点续扫恢复。
  final bool resumedFromCheckpoint;

  /// 本次扫描产出的完整目录树快照或中途断点检查点。
  final DirectoryScanSnapshot? snapshot;
}

/// 扫描进度回调。
typedef DirectoryScanProgressCallback = void Function(String currentDirectory, int scannedDirectories, int foundFiles);

/// 单目录枚举完成回调。
typedef DirectoryFolderVisitedCallback = void Function(String folderPath, int videoCount, bool completed);

/// 周期性与收尾目录快照持久化回调。
typedef DirectoryScanCheckpointCallback = Future<void> Function(DirectoryScanSnapshot snapshot);
