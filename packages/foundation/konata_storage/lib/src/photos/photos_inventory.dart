part of 'photos_storage.dart';

/// 可清理的作品图片和用于展示的海报路径，容量与实际删除共用分类规则。
typedef WorkPhotoCacheStat = ({
  Map<PhotoStorageCategory, PhotoCategoryStat> byCategory,
  String? posterPath,
});

enum _PhotoRole { cache, custom, other }

const _imageExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.webp',
  '.bmp',
  '.gif',
  '.avif',
  '.heic',
  '.heif',
  '.tif',
  '.tiff',
  '.jxl',
};
final _binaryCacheName = RegExp(r'^[0-9a-f]{20}\.bin$');

/// 仅缓存图片可批量删除。手选图片不能重新刮削，临时文件和备份由写入方管理。
_PhotoRole _photoRole(String path) {
  final name = p.basename(path).toLowerCase();
  if (name.contains('.part.') || name.contains('.bak.')) {
    return _PhotoRole.other;
  }
  if (name.startsWith('custom_')) return _PhotoRole.custom;
  if (_imageExtensions.contains(p.extension(name)) ||
      _binaryCacheName.hasMatch(name)) {
    return _PhotoRole.cache;
  }
  return _PhotoRole.other;
}

PhotosStorageStats _photoInventory(String path) {
  final root = Directory(path);
  final counts = <PhotoSubfolder, PhotoCategoryStat>{
    for (final sub in PhotoSubfolder.values) sub: PhotoCategoryStat.zero,
  };
  final caches = <String, WorkPhotoCacheStat>{};
  var works = 0;
  var regenerableBytes = 0;
  var regenerableFiles = 0;
  final folders = root.existsSync()
      ? root.listSync(followLinks: false)
      : const <FileSystemEntity>[];
  for (final dir in folders.whereType<Directory>()) {
    final name = p.basename(dir.path);
    works++;
    String? posterPath;
    final cache = <PhotoStorageCategory, PhotoCategoryStat>{};
    for (final category in PhotoStorageCategory.values) {
      final sub = category.toSubfolder();
      final folder = Directory(p.join(dir.path, sub.dirName));
      if (!folder.existsSync() ||
          !PhotosStorage._isManagedDirectory(root, folder)) {
        continue;
      }
      var totalBytes = 0;
      var totalFiles = 0;
      var removableBytes = 0;
      var removableFiles = 0;
      try {
        for (final entry
            in folder.listSync(followLinks: false).whereType<File>()) {
          final role = _photoRole(entry.path);
          if (role == _PhotoRole.other) continue;
          final stat = entry.statSync();
          if (stat.type != FileSystemEntityType.file) continue;
          if (sub == PhotoSubfolder.posters) posterPath ??= entry.path;
          totalBytes += stat.size;
          totalFiles++;
          if (role != _PhotoRole.cache) continue;
          removableBytes += stat.size;
          removableFiles++;
        }
      } on FileSystemException {
        // 切换目录或并发清理导致目录消失时，保留其他作品的可用统计。
        if (folder.existsSync()) rethrow;
      }
      final previous = counts[sub]!;
      counts[sub] = PhotoCategoryStat(
        bytes: previous.bytes + totalBytes,
        files: previous.files + totalFiles,
      );
      if (removableFiles == 0) continue;
      cache[category] = PhotoCategoryStat(
        bytes: removableBytes,
        files: removableFiles,
      );
      if (category.isRegenerable) {
        regenerableBytes += removableBytes;
        regenerableFiles += removableFiles;
      }
    }
    if (cache.isNotEmpty) {
      caches[name] = (
        byCategory: Map<PhotoStorageCategory, PhotoCategoryStat>.unmodifiable(
          cache,
        ),
        posterPath: posterPath,
      );
    }
  }
  return PhotosStorageStats(
    rootPath: path,
    totalBytes: counts.values.fold<int>(0, (sum, c) => sum + c.bytes),
    totalFiles: counts.values.fold<int>(0, (sum, c) => sum + c.files),
    workFolderCount: works,
    byCategory: Map<PhotoSubfolder, PhotoCategoryStat>.unmodifiable(counts),
    workCaches: Map<String, WorkPhotoCacheStat>.unmodifiable(caches),
    regenerable: PhotoCategoryStat(
      bytes: regenerableBytes,
      files: regenerableFiles,
    ),
  );
}

const _publishedExtensions = {'.bin', ..._imageExtensions};

String _checkedExtension(String extension) {
  final ext = (extension.startsWith('.') ? extension : '.$extension')
      .toLowerCase();
  if (!_publishedExtensions.contains(ext)) {
    throw ArgumentError('不支持的图片扩展名');
  }
  return ext;
}

/// 只探测完整文件名，按修改时间选择最新格式，避免遍历目录时误读发布临时文件。
File? _publishedArtwork(Directory dir, String digest) {
  File? best;
  DateTime? modified;
  for (final ext in _publishedExtensions) {
    final file = File(p.join(dir.path, '$digest$ext'));
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      continue;
    }
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) continue;
    if (modified != null && !stat.modified.isAfter(modified)) continue;
    modified = stat.modified;
    best = file;
  }
  return best;
}

Future<Uint8List?> _readRegularFile(File file) async {
  try {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final bytes = await file.readAsBytes();
    return bytes.isEmpty ? null : bytes;
  } on FileSystemException {
    return null;
  }
}

/// 清理记录仅供已发出的异步请求校验。超过上限后旧请求保守失效，避免常驻整库作品信息。
final class _ArtworkCleanups {
  final _at = <(String?, PhotoSubfolder?), int>{};
  int generation = 0;
  int _oldest = 0;

  void record({String? tag, PhotoSubfolder? subfolder}) {
    if (_at.length >= 512) {
      _oldest = generation;
      _at.clear();
    }
    _at[(tag, subfolder)] = ++generation;
  }

  bool contains(int since, String owner, PhotoSubfolder subfolder) {
    if (since == generation) return false;
    if (since < _oldest || (_at[(null, subfolder)] ?? 0) > since) return true;
    for (final tag in PhotosStorage.workDirectoryTags(owner)) {
      if ((_at[(tag, null)] ?? 0) > since ||
          (_at[(tag, subfolder)] ?? 0) > since) {
        return true;
      }
    }
    return false;
  }
}
