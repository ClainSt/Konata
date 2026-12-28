import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';

import '../models/media_variant.dart';
import '../parsing/bdrip_parser.dart';
import '../scraping/cloud_media_file_classifier.dart';
import '../scraping/personal_filename_parser.dart';
import 'ignored_source_paths.dart';

/// 为共享扫描器注入刮削的完整集号解析与附属目录判定。
final class ScrapeDirectoryScanner extends DirectoryScanner {
  /// 创建按刮削语义解析的共享扫描器。
  const ScrapeDirectoryScanner({super.profile})
    : super(
        subtitleEpisodeParser: _parseEpisode,
        isSupplementaryDirectory: CloudMediaFileClassifier.isSupplementarySegment,
        extractExplicitTmdbId: PersonalFilenameParser.tmdbId,
      );

  /// 远端漏列字幕时只补回原视频的旧路径，不让一次缺项抹掉关联或覆盖健康快照。
  static List<ScannedFileEntry> retainRemoteSubtitles(
    DirectoryScanResult scan,
    MediaSourceKind kind,
    Iterable<MediaVariant> previous,
    IgnoredSourcePaths ignored, {
    Set<String>? unverifiedDirectories,
  }) {
    final files = scan.files;
    if (kind == MediaSourceKind.local || scan.cancelled || files.isEmpty) return files;
    final known = {
      for (final video in previous)
        if (video.assetKind == AssetKind.video && video.externalSubtitles.isNotEmpty) video.relativePath: video,
    };
    if (known.isEmpty) return files;
    List<ScannedFileEntry>? updated;
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      if (file.assetKind != AssetKind.video) continue;
      final old = known[file.relativePath];
      if (old == null || old.fileSize != file.fileSize || old.remoteFileId != file.remoteFileId) continue;
      Set<String>? combined;
      for (final path in old.externalSubtitles) {
        // 已经列出但本次不再匹配的字幕遵循新的匹配结果。
        if (file.externalSubtitles.contains(path) || scan.listedSubtitles.contains(path) || ignored.contains(path)) {
          continue;
        }
        // 同名字幕移入字幕子目录或仅改变大小写时优先使用新位置。
        final name = path.split('/').last.toLowerCase();
        if (file.externalSubtitles.any((p) => p.split('/').last.toLowerCase() == name)) continue;
        (combined ??= file.externalSubtitles.toSet()).add(path);
        unverifiedDirectories?.add(SourcePathRules.parentDirOf(path));
      }
      if (combined == null) continue;
      updated ??= List.of(files, growable: false);
      updated[i] = ScannedFileEntry(
        relativePath: file.relativePath,
        fileName: file.fileName,
        fileSize: file.fileSize,
        assetKind: file.assetKind,
        remoteFileId: file.remoteFileId,
        externalSubtitles: combined.toList(growable: false),
        subtitleGroupHint: file.subtitleGroupHint ?? old.subtitleGroup,
      );
    }
    return updated ?? files;
  }

  static SubtitleEpisodeProbe _parseEpisode(String fileName, {String? relativePath}) {
    final parsed = BdripParser.parseFileName(fileName, relativePath: relativePath);
    return SubtitleEpisodeProbe(category: parsed.category, season: parsed.season, episode: parsed.episode);
  }
}

/// 刮削入口所用的共享目录快照存储。
typedef ScrapeDirectoryScanSnapshotStore = DirectoryScanSnapshotStore;
