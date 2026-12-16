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

  /// 列举本地媒体源相对子目录下的直接文件与目录条目（仅限只读遍历）。
  static Future<List<RemoteEntry>> listLocalDirectory(String rootPath, String dirRelativePath) async {
    final absDir = resolveLocalSafePath(rootPath, dirRelativePath);
    final dir = Directory(absDir);
    if (!dir.existsSync()) {
      return const <RemoteEntry>[];
    }
    final cleanPrefix = dirRelativePath.trim().replaceAll('\\', '/');
    final prefix = cleanPrefix.endsWith('/') ? cleanPrefix.substring(0, cleanPrefix.length - 1) : cleanPrefix;
    final out = <RemoteEntry>[];
    for (final entity in dir.listSync(followLinks: false)) {
      final stat = entity.statSync();
      final isDir = stat.type == FileSystemEntityType.directory;
      final isFile = stat.type == FileSystemEntityType.file;
      if (!isDir && !isFile) {
        continue;
      }
      final name = p.basename(entity.path);
      final rel = prefix.isEmpty ? name : '$prefix/$name';
      out.add(
        RemoteEntry(
          name: name,
          relativePath: rel,
          isDirectory: isDir,
          size: isDir ? 0 : stat.size,
          modifiedAt: stat.modified,
        ),
      );
    }
    return out;
  }
}
