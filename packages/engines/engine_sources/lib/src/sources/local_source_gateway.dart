import 'dart:convert';
import 'dart:io';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import 'source_access_error.dart';

/// 本地磁盘媒体源只读网关。
class LocalSourceGateway
    implements
        MediaSourceGateway,
        ByteRangeReadableGateway,
        FileValidatorProbeGateway {
  /// 创建本地磁盘网关，[rootPath] 为媒体源根目录。
  LocalSourceGateway({required String rootPath})
    : _rootDir = Directory(
        rootPath.trim().isEmpty
            ? throw ArgumentError('本地媒体源目录不能为空')
            : p.normalize(rootPath),
      );

  final Directory _rootDir;

  static final _drivePrefix = RegExp(r'^[A-Za-z]:');

  /// 原图、缩略图和播放器共用相同的目录边界，不把错误路径改成另一份文件。
  static String? resolveWithinRoot(String root, String relativePath) {
    if (root.trim().isEmpty || relativePath.contains('\x00')) return null;
    final rel = relativePath.replaceAll('\\', '/');
    if (rel.startsWith('/') && rel != '/') return null;
    final parts = <String>[];
    for (final part in rel.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..' ||
          ((Platform.isWindows || part.length == 2) &&
              _drivePrefix.hasMatch(part))) {
        return null;
      }
      parts.add(part);
    }
    final base = p.normalize(p.absolute(root));
    if (parts.isEmpty) return base;
    final result = p.normalize(p.joinAll([base, ...parts]));
    return p.isWithin(base, result) ? result : null;
  }

  /// 解析媒体源内的相对路径，空路径表示根目录。
  String resolveAbsolutePath(String relativePath) {
    return resolveWithinRoot(_rootDir.path, relativePath) ??
        (throw ArgumentError('非法的本地媒体相对路径'));
  }

  String _toRelativePosix(String fullPath) {
    final rel = p.relative(fullPath, from: _rootDir.path);
    return rel == '.' ? '' : rel.replaceAll('\\', '/');
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    final targetPath = resolveAbsolutePath(relativePath);
    final dir = Directory(targetPath);
    if (!dir.existsSync()) return const <RemoteEntry>[];

    final entries = <RemoteEntry>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is Directory) {
        // 目录项直接利用枚举类型，免去额外属性查询系统调用以降低虚拟盘元数据开销。
        entries.add(
          RemoteEntry(
            relativePath: _toRelativePosix(entity.path),
            name: p.basename(entity.path),
            isDirectory: true,
            size: 0,
          ),
        );
        continue;
      }
      if (entity is! File) continue;
      final stat = entity.statSync();
      if (stat.type != FileSystemEntityType.file) continue;

      entries.add(
        RemoteEntry(
          relativePath: _toRelativePosix(entity.path),
          name: p.basename(entity.path),
          isDirectory: false,
          size: stat.size,
          modifiedAt: stat.modified,
        ),
      );
    }

    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async {
    final file = File(resolveAbsolutePath(relativePath));
    if (!file.existsSync()) return null;
    final length = await file.length();
    final readLength = length > maxBytes ? maxBytes : length;
    final bytes = <int>[];
    await for (final chunk in file.openRead(0, readLength)) {
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  @override
  Future<({int? length, String? validator})> probeFileMetadata(
    String relativePath,
  ) async {
    final file = File(resolveAbsolutePath(relativePath));
    if (!file.existsSync()) return (length: null, validator: null);
    final stat = file.statSync();
    return (
      length: stat.size,
      validator: 'mtime:${stat.modified.toUtc().microsecondsSinceEpoch}',
    );
  }

  @override
  Future<int?> probeFileLength(String relativePath) async {
    final file = File(resolveAbsolutePath(relativePath));
    if (!file.existsSync()) return null;
    return file.length();
  }

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async {
    final file = File(resolveAbsolutePath(relativePath));
    final total = await file.length();
    if (start >= total) return const Stream<List<int>>.empty();
    final endExclusive = endInclusive != null
        ? (endInclusive + 1).clamp(start, total)
        : total;
    return file.openRead(start, endExclusive);
  }

  @override
  Future<String?> testConnection() async {
    try {
      if (!_rootDir.existsSync()) {
        return SourceAccessErrorClassifier.formatKind(
          SourceAccessProblemKind.path,
          MediaSourceKind.local,
        );
      }
      await _rootDir.list(followLinks: false).take(1).toList();
      return null;
    } catch (error) {
      return SourceAccessErrorClassifier.toChineseMessage(
        error,
        MediaSourceKind.local,
      );
    }
  }

  @override
  Future<void> close() async {}
}
