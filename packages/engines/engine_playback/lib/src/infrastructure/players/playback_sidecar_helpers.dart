import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:engine_sources/engine_sources.dart' show LocalSourceGateway;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

/// 外挂字幕匹配回调签名（可由上层注入 `engine_sources` 的完整 `SubtitleMatcher`）。
typedef ExternalSubtitleMatchFn =
    List<String> Function({required String videoRelativePath, required List<String> allSubtitlePaths});

/// 本地附属目录列举、安全路径解析和字幕缓存范围。
abstract final class PlaybackSidecarHelpers {
  /// 内置与外部播放器共享字幕缓存范围。切换根目录、账号或配置后不读取旧文件。
  static String subtitleCacheScope(MediaSourceView source) => sha256
      .convert(
        utf8.encode(
          jsonEncode([source.id.value, source.kind.name, source.location, source.username ?? '', source.updatedAtMs]),
        ),
      )
      .toString();

  /// 将媒体源内的相对路径安全解析为根目录内的物理绝对路径，严防 `..` 路径穿越。
  static String resolveLocalSafePath(String rootPath, String relativePath) {
    return LocalSourceGateway.resolveWithinRoot(rootPath, relativePath) ?? (throw ArgumentError('非法的本地媒体相对路径'));
  }

  /// 仅匹配附属文件名时关闭 [includeMetadata]，避免为每个目录项再查询一次属性。
  static Future<List<RemoteEntry>> listLocalDirectory(
    String rootPath,
    String dirRelativePath, {
    bool includeMetadata = true,
  }) async {
    final absDir = resolveLocalSafePath(rootPath, dirRelativePath);
    final dir = Directory(absDir);
    if ((await FileStat.stat(absDir)).type != FileSystemEntityType.directory) return const <RemoteEntry>[];
    final relative = p.relative(absDir, from: rootPath);
    final prefix = relative == '.' ? '' : '${relative.replaceAll('\\', '/')}/';
    final out = <RemoteEntry>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! Directory && entity is! File) continue;
      final isDir = entity is Directory;
      final stat = includeMetadata ? await FileStat.stat(entity.path) : null;
      if (stat?.type == FileSystemEntityType.notFound) continue;
      final name = p.basename(entity.path);
      out.add(
        RemoteEntry(
          name: name,
          relativePath: '$prefix$name',
          isDirectory: isDir,
          size: isDir ? 0 : stat?.size ?? 0,
          modifiedAt: stat?.modified,
        ),
      );
    }
    return out;
  }
}
