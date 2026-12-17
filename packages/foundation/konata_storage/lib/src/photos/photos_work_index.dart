part of 'photos_storage.dart';

typedef _PhotosRootStamp = ({String path, int size, DateTime modified, DateTime changed});

/// 只用于按图片查找作品目录。删除、合并、重命名仍逐次枚举磁盘上的全部同名目录。
final class _PhotoWorkIndex {
  final _byTag = <String, List<({int order, Directory directory})>>{};
  int _order = 0;
  _PhotosRootStamp? _stamp;
  Future<void>? _reading;

  static _PhotosRootStamp? _readStamp(Directory root) {
    final stat = root.statSync();
    if (stat.type != FileSystemEntityType.directory) return null;
    return (path: root.path, size: stat.size, modified: stat.modified, changed: stat.changed);
  }

  void invalidate() => _stamp = null;

  void _add(Directory directory) {
    final name = p.basename(directory.path);
    final start = name.lastIndexOf(' [');
    if (start < 0 || !name.endsWith(']')) return;
    final tag = name.substring(start + 2, name.length - 1);
    (_byTag[tag] ??= []).add((order: _order++, directory: directory));
  }

  Future<void> _read(Directory root, _PhotosRootStamp before) async {
    invalidate();
    _order = 0;
    _byTag.clear();
    try {
      await for (final entry in root.list(followLinks: false)) {
        if (entry is Directory) _add(entry);
      }
      if (before == _readStamp(root)) _stamp = before;
    } finally {
      _reading = null;
    }
  }

  Future<Directory?> find(Directory root, String workId) async {
    if (workId.isEmpty) return null;
    // 首屏多张海报只发起一次异步枚举。外部并发改动时有限重试，持续变化则按原规则现场查找。
    for (var attempt = 0; attempt < 2; attempt++) {
      final current = _readStamp(root);
      if (current == null) return null;
      if (_stamp != current) {
        await (_reading ??= _read(root, current));
        if (_stamp != current) continue;
      }
      // 同一作品可能同时存在原始、编码、旧版三种目录名，保留原文件系统枚举顺序。
      Directory? first;
      var best = _order;
      for (final tag in PhotosStorage.workDirectoryTags(workId)) {
        final matches = _byTag[tag];
        if (matches == null) continue;
        for (final item in matches) {
          if (item.order >= best) break;
          if (PhotosStorage._isManagedDirectory(root, item.directory)) {
            first = item.directory;
            best = item.order;
            break;
          }
          // 文件系统时间戳粒度不足时也能发现外部改名。
          invalidate();
        }
      }
      if (_stamp != null) return first;
    }
    return PhotosStorage._findAllWorkDirsForId(root, workId).firstOrNull;
  }

  void ensureParent(Directory root, Directory folder) {
    // 仅增量登记本次确实新建的作品，不能把外部变更一并标记为已处理。
    final work = folder.parent;
    final adding = _stamp != null && !work.existsSync() && _stamp == _readStamp(root);
    folder.createSync(recursive: true);
    if (adding) {
      _add(work);
      _stamp = _readStamp(root);
    }
  }
}
