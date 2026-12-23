part of 'photos_storage.dart';

/// 图片文件失效时的外部内存驱逐回调（由宿主注入，底层保持零界面框架依赖）。
typedef PhotoEvictCallback = Future<void> Function(File file);

/// 自定义图片统计与精准清理的五类图片分类。
enum PhotoStorageCategory {
  /// 封面海报。
  posters('posters', '封面海报', false),

  /// 背景原画。
  backdrops('backdrops', '背景原画', false),

  /// 标题徽标。
  logos('logos', '标题徽标', false),

  /// 分集剧照（可再生）。
  thumbnails('thumbnails', '分集剧照', true),

  /// 扫图微缩图（可再生）。
  scans('scans', '扫图微缩图', true);

  const PhotoStorageCategory(this.dirName, this.displayLabel, this.isRegenerable);

  /// 磁盘子目录名。
  final String dirName;

  /// 中文展示标签。
  final String displayLabel;

  /// 是否属于可再生缓存类别。
  final bool isRegenerable;

  /// 映射至底层标准图片子目录枚举。
  PhotoSubfolder toSubfolder() => switch (this) {
    PhotoStorageCategory.posters => PhotoSubfolder.posters,
    PhotoStorageCategory.backdrops => PhotoSubfolder.backdrops,
    PhotoStorageCategory.logos => PhotoSubfolder.logos,
    PhotoStorageCategory.thumbnails => PhotoSubfolder.thumbnails,
    PhotoStorageCategory.scans => PhotoSubfolder.scans,
  };
}

/// 单个图片子类的容量统计快照。
final class PhotoCategoryStat {
  /// 创建子类统计条目。
  const PhotoCategoryStat({required this.bytes, required this.files});

  /// 空统计常量。
  static const PhotoCategoryStat zero = PhotoCategoryStat(bytes: 0, files: 0);

  /// 字节总数。
  final int bytes;

  /// 文件总张数。
  final int files;
}

/// 全站 `photos/` 磁盘占用统计快照。
final class PhotosStorageStats {
  /// 创建全局统计快照。
  const PhotosStorageStats({
    required this.rootPath,
    required this.totalBytes,
    required this.totalFiles,
    required this.workFolderCount,
    required this.byCategory,
    this.workCaches = const {},
    this.regenerable = PhotoCategoryStat.zero,
  });

  /// 当前生效的根目录绝对路径。
  final String rootPath;

  /// 总字节数。
  final int totalBytes;

  /// 总文件数。
  final int totalFiles;

  /// 已建立图片目录的作品数量。
  final int workFolderCount;

  /// 五类子目录的分项字节与文件数统计。
  final Map<PhotoSubfolder, PhotoCategoryStat> byCategory;

  /// 仅收录包含可清理图片的作品目录，不含用户自选文件。
  final Map<String, WorkPhotoCacheStat> workCaches;

  /// 可重新生成的缓存，排除同目录内用户导入的图片。
  final PhotoCategoryStat regenerable;

  int get regenerableBytes => regenerable.bytes;
  int get regenerableFiles => regenerable.files;
}
