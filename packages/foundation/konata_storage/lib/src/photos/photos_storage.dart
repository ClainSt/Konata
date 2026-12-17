import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import '../paths/atomic_file_writer.dart';
import '../paths/portable_storage_root_service.dart';

part 'photos_directory_changes.dart';
part 'photos_inventory.dart';
part 'photos_work_index.dart';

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

/// 统一根目录 `<Root>/photos/<作品名> [<workIdTag>]/<子目录>/` 纯 Dart 图片存储管理器。
///
/// 遵循严格按需懒创建与只读媒体源边界：
/// - 仅在真正写入图片字节时按需建夹，绝不预建空目录；
/// - 作品标题中的非法路径字符与复杂主键安全映射为合法目录名；
/// - 支持可选内存图像缓存驱逐回调，底层保持零界面框架依赖。
final class PhotosStorage {
  /// 创建图片存储管理器。
  PhotosStorage({this._overrideRoot, StorageRootPort? storageRoot, this.onEvictImageFile})
    : _storageRoot = storageRoot ?? const PortableStorageRootService();

  final Directory? _overrideRoot;
  final StorageRootPort _storageRoot;

  /// 删除或覆盖本地图片文件后的可选内存缓存驱逐回调。
  final PhotoEvictCallback? onEvictImageFile;

  final Map<String, String> _knownTitleByWorkId = <String, String>{};
  final Map<String, String> _workDirPathByTag = <String, String>{};
  final _workIndex = _PhotoWorkIndex();
  final _cleanups = _ArtworkCleanups();

  /// 读取或下载图片前捕获清理代次，按归属复核异步结果。
  int get cleanupGeneration => _cleanups.generation;

  /// 指定作品分类是否在开始读取或下载后被用户清理过。
  bool wasArtworkCleared(int since, String workId, PhotoSubfolder subfolder) =>
      _cleanups.contains(since, workId, subfolder);

  static final RegExp _safePlainId = RegExp(r'^[A-Za-z0-9_-]{1,32}$');
  static final RegExp _nonTagChars = RegExp(r'[^A-Za-z0-9_-]+');
  static final RegExp _invalidFileChars = RegExp(r'[\\/:*?"<>|\x00-\x1F]+');

  /// 解析当前生效的 `photos/` 根目录路径。
  Future<Directory> resolveRootDirectory() async {
    final override = _overrideRoot;
    if (override != null) return override;
    return Directory(await _storageRoot.resolvePhotosDirPath());
  }

  /// 将作品名规范化为安全可读目录前缀。
  static String sanitizeTitle(String raw) {
    final cleaned = raw
        .replaceAll(_invalidFileChars, '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'[. ]+$'), '');
    if (cleaned.isEmpty) return 'Untitled';
    return cleaned.length > 64 ? cleaned.substring(0, 64).trim() : cleaned;
  }

  /// 将任意作品主键确定性编码为路径安全短标签。
  static String encodeWorkIdTag(String workId) {
    final trimmed = workId.trim();
    if (_safePlainId.hasMatch(trimmed)) {
      return trimmed;
    }
    final prefix = trimmed.replaceAll(_nonTagChars, '');
    final head = prefix.isEmpty ? 'w' : (prefix.length > 12 ? prefix.substring(0, 12) : prefix);
    final hash10 = sha256.convert(utf8.encode(trimmed)).toString().substring(0, 10);
    return '$head-$hash10';
  }

  /// 批量关联旧目录时，每个作品的兼容标签只计算一次。
  static Set<String> workDirectoryTags(String workId) {
    final clean = workId.trim();
    if (clean.isEmpty) return const {};
    return {clean, encodeWorkIdTag(clean), _legacyWorkDirectoryTag(clean)};
  }

  /// 识别当前、原始及旧刮削引擎标签，用于历史目录兼容，不生成旧格式新目录。
  static bool matchesWorkDirectoryTag(String tag, String workId) {
    final clean = workId.trim();
    if (clean.isEmpty) return false;
    if (tag == clean || tag == encodeWorkIdTag(clean)) return true;
    return tag == _legacyWorkDirectoryTag(clean);
  }

  static String _legacyWorkDirectoryTag(String clean) {
    final prefix = clean.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    final head = prefix.isEmpty ? 'w' : (prefix.length > 12 ? prefix.substring(0, 12) : prefix);
    final hash = sha256.convert(utf8.encode(clean)).toString().substring(0, 10);
    return '$head-$hash';
  }

  static bool _matchesWorkDirectoryName(String name, Set<String> tags) {
    final start = name.lastIndexOf(' [');
    if (start < 0 || !name.endsWith(']')) return false;
    return tags.contains(name.substring(start + 2, name.length - 1));
  }

  /// 拼接作品文件夹标准命名：`<安全作品名> [<workIdTag>]`。
  static String formatWorkFolderName({required String workId, required String title}) =>
      '${sanitizeTitle(title)} [${encodeWorkIdTag(workId)}]';

  /// 计算稳定的缓存文件短哈希键。
  static String shortDigest(String key) => sha256.convert(utf8.encode(key)).toString().substring(0, 20);

  /// 仅在内存中登记作品最新标题映射（零磁盘读写）。
  void cacheWorkTitle(String workId, String title) {
    final cleanId = workId.trim();
    final cleanTitle = title.trim();
    if (cleanId.isEmpty || cleanTitle.isEmpty) return;
    _knownTitleByWorkId[cleanId] = cleanTitle;
  }

  /// 当作品标题修改时，同步将既有的作品目录重命名为新标题目录。
  Future<void> renameWorkFolderIfNeeded(String workId, String newTitle) async {
    final cleanId = workId.trim();
    final cleanTitle = newTitle.trim();
    if (cleanId.isEmpty || cleanTitle.isEmpty) return;
    _knownTitleByWorkId[cleanId] = cleanTitle;

    final root = await resolveRootDirectory();
    if (!root.existsSync()) return;

    final desiredName = formatWorkFolderName(workId: cleanId, title: cleanTitle);
    final desiredDir = Directory(p.join(root.path, desiredName));
    final existingDirs = _findAllWorkDirsForId(root, cleanId);
    if (existingDirs.isEmpty) return;

    for (final src in existingDirs) {
      if (p.equals(src.path, desiredDir.path)) continue;
      await _mergePhotoDirectories(root, src, desiredDir);
    }
    _workDirPathByTag[encodeWorkIdTag(cleanId)] = desiredDir.path;
  }

  /// 合并两部作品已缓存的本地图片目录并清理源目录。
  Future<void> mergeWorkPhotos({
    required String sourceWorkId,
    required String targetWorkId,
    String? targetTitle,
  }) async {
    final cleanSource = sourceWorkId.trim();
    final cleanTarget = targetWorkId.trim();
    if (cleanSource.isEmpty || cleanTarget.isEmpty || cleanSource == cleanTarget) {
      return;
    }
    if (targetTitle != null && targetTitle.trim().isNotEmpty) {
      _knownTitleByWorkId[cleanTarget] = targetTitle.trim();
    }
    final root = await resolveRootDirectory();
    if (!root.existsSync()) return;

    _cleanups.record(tag: encodeWorkIdTag(cleanSource));
    final sourceDirs = _findAllWorkDirsForId(root, cleanSource);
    if (sourceDirs.isEmpty) return;
    final targetDir = await resolveWorkDirectory(cleanTarget, title: targetTitle);
    for (final src in sourceDirs) {
      await _mergePhotoDirectories(root, src, targetDir);
    }
    _knownTitleByWorkId.remove(cleanSource);
    _cleanups.record(tag: encodeWorkIdTag(cleanSource));
    _cleanups.record(tag: encodeWorkIdTag(cleanTarget));
    _workDirPathByTag.remove(encodeWorkIdTag(cleanSource));
  }

  /// 移除作品时只清理标准子目录内的缓存，保留手动导入的图片和其他文件。
  Future<void> deleteWorkPhotos(String workId) async {
    final cleanId = workId.trim();
    if (cleanId.isEmpty) return;
    _cleanups.record(tag: encodeWorkIdTag(cleanId));
    final root = await resolveRootDirectory();

    for (final dir in _findAllWorkDirsForId(root, cleanId)) {
      if (!_isManagedDirectory(root, dir)) continue;
      await _removeWorkDirectory(root, dir, onEvictImageFile);
      _cleanups.record(tag: encodeWorkIdTag(cleanId));
    }
    _knownTitleByWorkId.remove(cleanId);
    _workDirPathByTag.remove(encodeWorkIdTag(cleanId));
  }

  /// 定位作品目录（默认懒解析，不主动建空目录）。
  Future<Directory> resolveWorkDirectory(String workId, {String? title}) async {
    final root = await resolveRootDirectory();
    return _workDirectoryIn(root, workId, title);
  }

  Future<Directory> _workDirectoryIn(Directory root, String workId, String? title, {PhotoSubfolder? subfolder}) async {
    final cleanId = workId.trim();
    if (title != null && title.trim().isNotEmpty) {
      _knownTitleByWorkId[cleanId] = title.trim();
    }
    final tag = encodeWorkIdTag(cleanId);
    final cachedPath = _workDirPathByTag[tag];
    if (cachedPath != null) {
      final dir = Directory(cachedPath);
      if (dir.existsSync() &&
          p.equals(root.path, dir.parent.path) &&
          (subfolder != null || _isManagedDirectory(root, dir))) {
        return dir;
      }
      _workDirPathByTag.remove(tag);
      _workIndex.invalidate();
    }
    final knownTitle = _knownTitleByWorkId[cleanId];
    if (knownTitle != null) {
      final candidate = Directory(p.join(root.path, formatWorkFolderName(workId: cleanId, title: knownTitle)));
      if (_isManagedDirectory(root, candidate)) {
        _workDirPathByTag[tag] = candidate.path;
        return candidate;
      }
    }
    // 海报墙跨作品批量查找才需要异步索引。扫图按单个作品调度，不能让首个下载等待目录流。
    final existing = subfolder == PhotoSubfolder.posters
        ? await _workIndex.find(root, cleanId)
        : _findAllWorkDirsForId(root, cleanId).firstOrNull;
    if (existing != null) {
      _workDirPathByTag[tag] = existing.path;
      return existing;
    }
    return Directory(p.join(root.path, formatWorkFolderName(workId: cleanId, title: knownTitle ?? cleanId)));
  }

  /// 解析指定作品子目录路径（不主动建空文件夹）。
  Future<Directory> resolveSubfolderDirectory(String workId, PhotoSubfolder subfolder, {String? title}) async {
    final root = await resolveRootDirectory();
    // 子目录校验会逐段复核作品目录，避免在同一次读取中重复解析两遍真实路径。
    final workDir = await _workDirectoryIn(root, workId, title, subfolder: subfolder);
    final dir = Directory(p.join(workDir.path, subfolder.dirName));
    if (!_isManagedDirectory(root, dir, allowMissing: true)) {
      throw FileSystemException('图片目录链接或路径越界', dir.path);
    }
    return dir;
  }

  /// 仅删除当前作品指定子目录中的受管图片；拒绝外部路径、跨作品引用及链接重定向。
  Future<bool> deleteManagedArtworkFile({
    required String workId,
    required PhotoSubfolder subfolder,
    required String path,
  }) async {
    if (workId.trim().isEmpty || !p.isAbsolute(path)) return false;
    final root = await resolveRootDirectory();
    final normalized = p.normalize(path);
    if (!p.isWithin(root.absolute.path, normalized)) return false;
    final segments = p.split(p.relative(normalized, from: root.absolute.path));
    if (segments.length != 3 || segments[1] != subfolder.dirName) return false;
    if (!segments.first.endsWith(' [${encodeWorkIdTag(workId)}]') && !segments.first.endsWith(' [$workId]')) {
      return false;
    }
    final file = File(normalized);
    try {
      if (FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file) {
        return false;
      }
      final realRoot = await root.resolveSymbolicLinks();
      final realPath = await file.resolveSymbolicLinks();
      final expected = p.joinAll([realRoot, ...segments]);
      if (!p.equals(realPath, expected)) return false;
      await file.delete();
      if (_photoRole(file.path) == _PhotoRole.cache) {
        _cleanups.record(tag: encodeWorkIdTag(workId), subfolder: subfolder);
      }
      await onEvictImageFile?.call(file);
      return true;
    } on FileSystemException catch (error) {
      developer.log('受管图片清理未完成', name: 'konata.photos_storage', error: error);
      return false;
    }
  }

  /// 根据已定位的作品子目录计算缩略图路径，可供后台批量查缓存。
  /// 媒体源地址、账户和云盘文件编号仅用于摘要，不在文件名暴露原文。
  static File scanThumbnailIn(
    Directory directory, {
    required String variantId,
    required String relativePath,
    required int fileSize,
    MediaSourceView? source,
    String? remoteFileId,
    bool allowLegacyRead = false,
  }) {
    final path = relativePath.replaceAll('\\', '/');
    final remote = remoteFileId?.isNotEmpty == true ? remoteFileId : null;
    File fromKey(String key) => File(p.join(directory.path, '${shortDigest(key)}.webp'));
    File legacy() => fromKey('$path#$fileSize#$variantId');
    if (source == null && remote == null) return legacy();

    // 全彩预览与旧调色板缓存分开，按需重新取图，避免把低色深预览当成新结果。
    final scoped = fromKey(
      jsonEncode([
        'full-color-v1',
        variantId,
        path,
        fileSize,
        remote,
        source?.id.value,
        source?.kind.name,
        source?.location,
        source?.username,
      ]),
    );
    // 旧缓存没有记录根目录。只在源配置可追溯且早于缓存、且不依赖云盘编号时兼容读取。
    final modified = source?.updatedAtMs ?? 0;
    if (allowLegacyRead &&
        modified > 0 &&
        remote == null &&
        source?.kind != MediaSourceKind.cloudDrive &&
        !scoped.existsSync()) {
      final old = legacy();
      final stat = old.statSync();
      if (stat.type == FileSystemEntityType.file && stat.modified.millisecondsSinceEpoch > modified) {
        return old;
      }
    }
    return scoped;
  }

  /// 返回指定作品扫图微缩图的目标文件路径（写入前才建目录）。
  Future<File> scanThumbnailFile({
    required String workId,
    required String variantId,
    required String relativePath,
    required int fileSize,
    MediaSourceView? source,
    String? remoteFileId,
    bool allowLegacyRead = false,
    String? title,
  }) async {
    final dir = await resolveSubfolderDirectory(workId, PhotoSubfolder.scans, title: title);
    return scanThumbnailIn(
      dir,
      variantId: variantId,
      relativePath: relativePath,
      fileSize: fileSize,
      source: source,
      remoteFileId: remoteFileId,
      allowLegacyRead: allowLegacyRead,
    );
  }

  /// 读取已缓存的扫图微缩图字节（未命中返回空，绝不建目录）。
  Future<Uint8List?> readScanThumbnail({
    required String workId,
    required String variantId,
    required String relativePath,
    required int fileSize,
    MediaSourceView? source,
    String? remoteFileId,
    String? title,
  }) async {
    final file = await scanThumbnailFile(
      workId: workId,
      variantId: variantId,
      relativePath: relativePath,
      fileSize: fileSize,
      source: source,
      remoteFileId: remoteFileId,
      title: title,
      allowLegacyRead: true,
    );
    return _readRegularFile(file);
  }

  /// 仅读取已缓存扫图微缩图前 32 字节帧头（用于极速解析宽高比）。
  Future<Uint8List?> readScanThumbnailHeader({
    required String workId,
    required String variantId,
    required String relativePath,
    required int fileSize,
    MediaSourceView? source,
    String? remoteFileId,
    String? title,
  }) async {
    final file = await scanThumbnailFile(
      workId: workId,
      variantId: variantId,
      relativePath: relativePath,
      fileSize: fileSize,
      source: source,
      remoteFileId: remoteFileId,
      title: title,
      allowLegacyRead: true,
    );
    if (FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file) {
      return null;
    }
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final header = await raf.read(32);
      return header.isEmpty ? null : header;
    } on FileSystemException {
      return null;
    } finally {
      await raf?.close();
    }
  }

  /// 懒创建目录并原子落盘轻量化扫图微缩图。
  Future<File> writeScanThumbnail({
    required String workId,
    required String variantId,
    required String relativePath,
    required int fileSize,
    MediaSourceView? source,
    String? remoteFileId,
    required Uint8List webpBytes,
    String? title,
  }) async {
    final file = await scanThumbnailFile(
      workId: workId,
      variantId: variantId,
      relativePath: relativePath,
      fileSize: fileSize,
      source: source,
      remoteFileId: remoteFileId,
      title: title,
    );
    await _writeAtomic(file, webpBytes);
    _workDirPathByTag[encodeWorkIdTag(workId)] = file.parent.parent.path;
    return file;
  }

  /// 读取作品在指定子目录中按缓存键落盘的图片字节。
  Future<Uint8List?> readArtwork({
    required String workId,
    required PhotoSubfolder subfolder,
    required String cacheKey,
    String? title,
  }) async {
    final dir = await resolveSubfolderDirectory(workId, subfolder, title: title);
    if (!dir.existsSync()) return null;
    final file = _publishedArtwork(dir, shortDigest(cacheKey));
    if (file == null) return null;
    return _readRegularFile(file);
  }

  /// 将图片字节按缓存键原子写入指定作品子目录并返回落盘文件。
  Future<File> writeArtwork({
    required String workId,
    required PhotoSubfolder subfolder,
    required String cacheKey,
    required Uint8List bytes,
    String extension = '.bin',
    String? title,
    bool Function()? stillCurrent,
  }) async {
    final since = cleanupGeneration;
    bool canPublish() => !wasArtworkCleared(since, workId, subfolder) && (stillCurrent?.call() ?? true);
    final dir = await resolveSubfolderDirectory(workId, subfolder, title: title);
    final ext = _checkedExtension(extension);
    final file = File(p.join(dir.path, '${shortDigest(cacheKey)}$ext'));
    await _writeAtomic(file, bytes, canPublish: canPublish);
    _workDirPathByTag[encodeWorkIdTag(workId)] = file.parent.parent.path;
    await onEvictImageFile?.call(file);
    return file;
  }

  /// 按作品标识与子目录兜底读取指定文件名的本地图片字节。
  Future<Uint8List?> readLocalWorkFile({
    required String workId,
    required PhotoSubfolder subfolder,
    required String fileName,
    String? title,
  }) async {
    final dir = await resolveSubfolderDirectory(workId, subfolder, title: title);
    return _readRegularFile(File(p.join(dir.path, p.basename(fileName))));
  }

  // 同步保存不同图时毫秒值可能相等。序号覆盖同一隔离线程的所有图库实例，
  // 随机前缀将不同进程和隔离线程的写入分开。
  static final _writerTag = Random.secure().nextInt(1 << 32).toRadixString(36);
  static int _writeSequence = 0;
  static String _nextFileTag() =>
      '${DateTime.now().millisecondsSinceEpoch}_${_writerTag}_${(++_writeSequence).toRadixString(36)}';

  /// 将用户选定或裁切后的自定义艺术图原子写入作品对应子目录。
  Future<File> saveCustomArtwork({
    required String workId,
    required PhotoSubfolder subfolder,
    required Uint8List bytes,
    String extension = '.png',
    String? title,
  }) async {
    final dir = await resolveSubfolderDirectory(workId, subfolder, title: title);
    final ext = _checkedExtension(extension);
    final file = File(p.join(dir.path, 'custom_${_nextFileTag()}$ext'));
    await _writeAtomic(file, bytes);
    _workDirPathByTag[encodeWorkIdTag(workId)] = file.parent.parent.path;
    await onEvictImageFile?.call(file);
    return file;
  }

  /// 按文件头识别本机缓存扩展名。
  static String detectImageExtension(Uint8List bytes) {
    if (bytes.length >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
      return '.png';
    }
    if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      return '.jpg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return '.webp';
    }
    return '.bin';
  }

  /// 按画面实际来源命名自动抽帧图片。保留既有剧照前缀，便于官方剧照到达时识别和替换。
  static String videoFrameName(String cacheKey, {required bool backdrop, bool webp = false}) {
    final prefix = backdrop ? 'video_frame_auto_v2_src_' : 'video_still_v2_src_';
    return '$prefix${shortDigest(cacheKey)}${webp ? '.webp' : '.png'}';
  }

  /// 复用图库的受管目录检查与同卷原子写入，避免直接删除正被其他页面读取的旧图。
  Future<File> saveVideoFrame({
    required String workId,
    required String cacheKey,
    required Uint8List bytes,
    required bool backdrop,
    bool picked = false,
    String? title,
  }) async {
    final directory = await resolveSubfolderDirectory(
      workId,
      backdrop ? PhotoSubfolder.backdrops : PhotoSubfolder.thumbnails,
      title: title,
    );
    final webp = detectImageExtension(bytes) == '.webp';
    final name = videoFrameName(cacheKey, backdrop: backdrop, webp: webp);
    // 用户手选的帧使用独立内容标识，保留来源摘要以检测视频换绑。
    final file = File(
      p.join(
        directory.path,
        picked
            ? '${p.basenameWithoutExtension(name)}_pick_${sha256.convert(bytes).toString().substring(0, 20)}${p.extension(name)}'
            : name,
      ),
    );
    await _writeAtomic(file, bytes);
    _workDirPathByTag[encodeWorkIdTag(workId)] = file.parent.parent.path;
    await onEvictImageFile?.call(file);
    return file;
  }

  /// 单次遍历汇总实际占用与清理清单，只传递路径，避免将宿主回调发送到工作线程。
  Future<PhotosStorageStats> computeStats() async {
    final path = (await resolveRootDirectory()).path;
    if (!Directory(path).existsSync()) return _photoInventory(path);
    return Isolate.run(() => _photoInventory(path));
  }

  /// 安全列举指定作品目录下的图片文件，拒绝跨目录链接及任意外部路径。
  Future<List<File>> listManagedCategoryFiles({
    required String workDirKey,
    required PhotoStorageCategory category,
  }) async {
    final root = await resolveRootDirectory();
    if (workDirKey.isEmpty || p.basename(workDirKey) != workDirKey) {
      return const [];
    }
    final dir = Directory(p.join(root.path, workDirKey, category.dirName));
    return _isManagedDirectory(root, dir) ? dir.listSync(followLinks: false).whereType<File>().toList() : const [];
  }

  /// 按类别批量清理本地图片缓存（可选限定单个作品），并触发内存图像驱逐回调。
  Future<int> clearCategories(Set<PhotoStorageCategory> categories, {String? workId}) async =>
      (await clearSelectedCategories(categories, workId: workId)).removedFiles;

  /// 共享批量清理入口，按实际删除文件汇总数量和释放字节。
  Future<({int removedFiles, int freedBytes})> clearSelectedCategories(
    Set<PhotoStorageCategory> categories, {
    String? workId,
    Set<String>? workDirKeys,
  }) async {
    if (categories.isEmpty || workDirKeys?.isEmpty == true) {
      return (removedFiles: 0, freedBytes: 0);
    }
    final ownerTag = workId == null ? null : encodeWorkIdTag(workId);
    if (workDirKeys == null) {
      for (final category in categories) {
        _cleanups.record(tag: ownerTag, subfolder: category.toSubfolder());
      }
    }
    final root = await resolveRootDirectory();
    if (!root.existsSync()) return (removedFiles: 0, freedBytes: 0);
    final dirs = workId == null
        ? root.listSync(followLinks: false).whereType<Directory>()
        : _findAllWorkDirsForId(root, workId.trim());
    var removed = 0;
    var freed = 0;
    for (final dir in dirs) {
      if (workDirKeys != null && !workDirKeys.contains(p.basename(dir.path))) {
        continue;
      }
      final name = p.basename(dir.path);
      final start = name.lastIndexOf(' [');
      final tag = ownerTag ?? (start < 0 || !name.endsWith(']') ? name : name.substring(start + 2, name.length - 1));
      for (final cat in categories) {
        if (workDirKeys != null) {
          _cleanups.record(tag: tag, subfolder: cat.toSubfolder());
        }
        final subDir = Directory(p.join(dir.path, cat.dirName));
        if (!_isManagedDirectory(root, subDir)) continue;
        for (final file in subDir.listSync(followLinks: false).whereType<File>()) {
          try {
            if (_photoRole(file.path) != _PhotoRole.cache) continue;
            final before = file.statSync();
            if (before.type != FileSystemEntityType.file) continue;
            await onEvictImageFile?.call(file);
            // 驱逐回调可能异步等待，实际删除前再次确认父目录和文件仍为受管实体。
            if (!_isManagedDirectory(root, subDir) ||
                FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file) {
              continue;
            }
            final after = file.statSync();
            if (after.type != FileSystemEntityType.file ||
                after.modified != before.modified ||
                after.changed != before.changed ||
                after.size != before.size) {
              continue;
            }
            file.deleteSync();
            removed++;
            _cleanups.record(tag: tag, subfolder: cat.toSubfolder());
            freed += before.size;
          } on FileSystemException catch (error) {
            developer.log('图片分类清理未完成', name: 'konata.photos_storage', error: error);
          }
        }
      }
    }
    return (removedFiles: removed, freedBytes: freed);
  }

  // 逐级校验真实目录归属，拒绝符号链接、目录联接点及缺失路径中的非目录实体。
  static bool _isManagedDirectory(Directory root, Directory dir, {bool allowMissing = false}) {
    final rootPath = p.normalize(root.absolute.path);
    final candidate = p.normalize(dir.absolute.path);
    if (!p.isWithin(rootPath, candidate)) return false;
    try {
      final realRoot = root.existsSync() ? root.resolveSymbolicLinksSync() : rootPath;
      final relative = p.split(p.relative(candidate, from: rootPath));
      var current = rootPath;
      var expected = realRoot;
      for (final segment in relative) {
        current = p.join(current, segment);
        expected = p.join(expected, segment);
        final type = FileSystemEntity.typeSync(current, followLinks: false);
        if (type == FileSystemEntityType.notFound) return allowMissing;
        if (type != FileSystemEntityType.directory) return false;
        if (!p.equals(Directory(current).resolveSymbolicLinksSync(), expected)) {
          return false;
        }
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _writeAtomic(File target, Uint8List bytes, {bool Function()? canPublish}) async {
    void checkCurrent() {
      if (canPublish?.call() == false) {
        throw const FileSystemException('图片已清理或被新版本取代');
      }
    }

    final root = await resolveRootDirectory();
    checkCurrent();
    if (!_isManagedDirectory(root, target.parent, allowMissing: true) ||
        FileSystemEntity.typeSync(target.path, followLinks: false) == FileSystemEntityType.link) {
      throw FileSystemException('图片写入路径越界', target.path);
    }
    _workIndex.ensureParent(root, target.parent);
    final part = File('${target.path}.part.${_nextFileTag()}');
    try {
      await part.writeAsBytes(bytes, flush: true);
      checkCurrent();
      await AtomicFileWriter.replaceFile(part, target, expectedLength: bytes.length, canPublish: canPublish);
    } catch (_) {
      try {
        if (part.existsSync()) await part.delete();
      } on FileSystemException catch (error) {
        developer.log('清理图片临时文件失败', name: 'konata.photos_storage', error: error);
      }
      rethrow;
    }
  }

  static List<Directory> _findAllWorkDirsForId(Directory root, String workId) {
    if (!root.existsSync() || workId.isEmpty) return const <Directory>[];
    final clean = workId.trim();
    if (clean.isEmpty) return const <Directory>[];
    // 同一次目录扫描只计算一次兼容标签，保留原枚举顺序与逐目录安全校验。
    final tags = workDirectoryTags(clean);
    final matches = <Directory>[];
    for (final entity in root.listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (_matchesWorkDirectoryName(name, tags) && _isManagedDirectory(root, entity)) {
        matches.add(entity);
      }
    }
    return matches;
  }
}
