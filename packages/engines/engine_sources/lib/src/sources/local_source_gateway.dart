import 'dart:convert';
import 'dart:io';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import 'source_access_error.dart';

/// 本地磁盘媒体源只读网关。
class LocalSourceGateway implements MediaSourceGateway, ByteRangeReadableGateway, FileValidatorProbeGateway {
  /// 创建本地磁盘网关，[rootPath] 为媒体源根目录。
  LocalSourceGateway({required String rootPath})
    : _rootDir = Directory(rootPath.trim().isEmpty ? throw ArgumentError('本地媒体源目录不能为空') : p.normalize(rootPath));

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
      if (part == '..' || ((Platform.isWindows || part.length == 2) && _drivePrefix.hasMatch(part))) {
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
    return resolveWithinRoot(_rootDir.path, relativePath) ?? (throw ArgumentError('非法的本地媒体相对路径'));
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    final targetPath = resolveAbsolutePath(relativePath);
    final dir = Directory(targetPath);
    if (!dir.existsSync()) return const <RemoteEntry>[];

    // 同层条目共用规范化后的父路径，保留文件名原始大小写和分隔符转换规则。
    final parent = p.relative(targetPath, from: _rootDir.path);
    final prefix = parent == '.' ? '' : "${parent.replaceAll('\\', '/')}/";
    final entries = <RemoteEntry>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! Directory && entity is! File) continue;
      final name = p.basename(entity.path);
      final path = prefix + name.replaceAll('\\', '/');
      if (entity is Directory) {
        entries.add(RemoteEntry(relativePath: path, name: name, isDirectory: true, size: 0));
        continue;
      }
      final stat = entity.statSync();
      if (stat.type != FileSystemEntityType.file) continue;
      entries.add(
        RemoteEntry(relativePath: path, name: name, isDirectory: false, size: stat.size, modifiedAt: stat.modified),
      );
    }

    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  @override
  Future<String?> readTextFile(String relativePath, {int maxBytes = 256 * 1024}) async {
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
  Future<({int? length, String? validator})> probeFileMetadata(String relativePath) async {
    final file = File(resolveAbsolutePath(relativePath));
    if (!file.existsSync()) return (length: null, validator: null);
    final stat = file.statSync();
    return (length: stat.size, validator: 'mtime:${stat.modified.toUtc().microsecondsSinceEpoch}');
  }

  @override
  Future<int?> probeFileLength(String relativePath) async {
    final file = File(resolveAbsolutePath(relativePath));
    if (!file.existsSync()) return null;
    return file.length();
  }

  @override
  Future<Stream<List<int>>> openByteRange(String relativePath, {required int start, int? endInclusive}) async {
    final file = File(resolveAbsolutePath(relativePath));
    final total = await file.length();
    if (start >= total) return const Stream<List<int>>.empty();
    final endExclusive = endInclusive != null ? (endInclusive + 1).clamp(start, total) : total;
    return file.openRead(start, endExclusive);
  }

  @override
  Future<String?> testConnection() async {
    try {
      if (!_rootDir.existsSync()) {
        return SourceAccessErrorClassifier.formatKind(SourceAccessProblemKind.path, MediaSourceKind.local);
      }
      await _rootDir.list(followLinks: false).take(1).toList();
      return null;
    } catch (error) {
      return SourceAccessErrorClassifier.toChineseMessage(error, MediaSourceKind.local);
    }
  }

  @override
  Future<void> close() async {}
}
