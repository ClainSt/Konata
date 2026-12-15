part of 'photos_storage.dart';

/// 清理前按实际内容固定删除范围。异步驱逐期间新增、替换的文件不属于本次操作。
typedef _PhotoStamp = ({int size, DateTime modified, DateTime changed});

_PhotoStamp _photoStamp(File file) {
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FileSystemException('图片路径已变化', file.path);
  }
  final stat = file.statSync();
  if (stat.type != FileSystemEntityType.file) {
    throw FileSystemException('图片不可读', file.path);
  }
  return (size: stat.size, modified: stat.modified, changed: stat.changed);
}

final class _PhotoTree {
  _PhotoTree(this.root, this.work, {this.forRemoval = false}) {
    if (!PhotosStorage._isManagedDirectory(root, work)) {
      throw FileSystemException('作品图片目录已变化', work.path);
    }
    directories.add(work);
    for (final entity in work.listSync(recursive: true, followLinks: false)) {
      if (entity is Directory &&
          PhotosStorage._isManagedDirectory(root, entity)) {
        directories.add(entity);
      } else if (entity is File) {
        final name = p.basename(entity.path).toLowerCase();
        if (!forRemoval &&
            (name.contains('.part.') || name.contains('.bak.'))) {
          throw FileSystemException('作品图片存在正在发布的文件或备份', entity.path);
        }
        files[entity.path] = _photoStamp(entity);
      } else {
        throw FileSystemException('作品目录中存在未受管的链接', entity.path);
      }
    }
  }

  final Directory root;
  final bool forRemoval;
  final Directory work;
  final directories = <Directory>[];
  final files = <String, _PhotoStamp>{};

  void verify() {
    final current = _PhotoTree(root, work, forRemoval: forRemoval);
    if (current.files.length != files.length ||
        current.directories.length != directories.length ||
        files.entries.any((item) => current.files[item.key] != item.value)) {
      throw FileSystemException('操作期间作品图片已变化，已保留当前目录', work.path);
    }
  }

  void removeEmptyFolders() {
    // 只清空已处理的目录。此时若其他任务加入了文件，系统会拒绝移除非空目录。
    for (final folder in directories.reversed) {
      if (forRemoval && folder.listSync(followLinks: false).isNotEmpty) {
        continue;
      }
      folder.deleteSync();
    }
  }
}

/// 仅传递目录和文件快照，驱逐回调依赖图像绑定，必须留在调用方。
Future<void> _removeWorkDirectory(
  Directory root,
  Directory dir,
  PhotoEvictCallback? evict,
) async {
  final tree = await Isolate.run(() => _PhotoTree(root, dir, forRemoval: true));
  if (evict != null) {
    for (final path in tree.files.keys) {
      await evict(File(path));
    }
  }
  await Isolate.run(() {
    tree.verify();
    final categories = {
      for (final sub in PhotoSubfolder.values)
        p.join(tree.work.path, sub.dirName),
    };
    for (final path in tree.files.keys) {
      if (categories.contains(p.dirname(path)) &&
          _photoRole(path) == _PhotoRole.cache) {
        File(path).deleteSync();
      }
    }
    tree.removeEmptyFolders();
  });
}

/// 目录冲突时先核对同名文件，绝不直接覆盖目标或递归清空来源。
Future<void> _mergePhotoDirectories(
  Directory root,
  Directory src,
  Directory dst,
) => Isolate.run(() async {
  if (!PhotosStorage._isManagedDirectory(root, src) ||
      !PhotosStorage._isManagedDirectory(root, dst, allowMissing: true)) {
    throw FileSystemException('作品图片合并目录无效', dst.path);
  }
  if (p.equals(src.path, dst.path) ||
      (dst.existsSync() &&
          FileSystemEntity.identicalSync(src.path, dst.path))) {
    return;
  }
  final tree = _PhotoTree(root, src);
  if (!dst.existsSync()) {
    try {
      src.renameSync(dst.path);
      return;
    } on FileSystemException catch (error) {
      developer.log(
        '图片目录重命名失败，尝试逐文件转移',
        name: 'konata.photos_storage',
        error: error,
      );
    }
  }
  final identicalFiles = <String, _PhotoStamp>{};
  final transfers = <String, File>{};
  final checked = <String>{};
  // 同一轮不等待外部事件时，同一个父目录只需确认一次归属。
  bool managed(Directory folder, {bool allowMissing = false}) =>
      !checked.add(folder.path) ||
      PhotosStorage._isManagedDirectory(
        root,
        folder,
        allowMissing: allowMissing,
      );
  for (final entry in tree.files.entries) {
    final relative = p.relative(entry.key, from: src.path);
    final target = File(p.join(dst.path, relative));
    if (!managed(target.parent, allowMissing: true)) {
      throw FileSystemException('合并目标子目录不受管理', target.parent.path);
    }
    transfers[entry.key] = target;
    if (FileSystemEntity.typeSync(target.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      continue;
    }
    final other = _photoStamp(target);
    if (other.size != entry.value.size ||
        await sha256.bind(File(entry.key).openRead()).single !=
            await sha256.bind(target.openRead()).single) {
      throw FileSystemException('存在同名但内容不同的图片文件，已保留两份原件', target.path);
    }
    checked.clear();
    identicalFiles[target.path] = other;
  }
  if (identicalFiles.isNotEmpty) tree.verify();
  checked.clear();
  if (!managed(dst, allowMissing: true)) {
    throw FileSystemException('目标图片目录已变化', dst.path);
  }
  dst.createSync(recursive: true);
  for (final item in transfers.entries) {
    final source = File(item.key);
    final target = item.value;
    final duplicate = identicalFiles[target.path];
    if (!managed(target.parent, allowMissing: true) ||
        !managed(source.parent) ||
        _photoStamp(source) != tree.files[source.path]) {
      throw FileSystemException('转移期间图片目录或源文件已变化', source.path);
    }
    if (duplicate != null && _photoStamp(target) == duplicate) {
      source.deleteSync();
    } else if (FileSystemEntity.typeSync(target.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      if (!target.parent.existsSync()) {
        target.parent.createSync(recursive: true);
      }
      source.renameSync(target.path);
    } else {
      throw FileSystemException('转移期间目标图片已变化', target.path);
    }
  }
  tree.removeEmptyFolders();
});
