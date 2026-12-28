import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';

import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/work.dart';
import '../parsing/bdrip_parser.dart';
import '../scraping/personal_filename_parser.dart';
import 'ignored_source_paths.dart';
import 'library_repository.dart';

/// 同目录更换压制版本。保留原有文件主键和剧集主键，观看记录无需迁移。
final class VideoEditionUpdate {
  VideoEditionUpdate._();

  final _originals = <String, MediaVariant>{};
  final _works = <String, Work>{};
  final _episodes = <String, Episode>{};
  final replacements = <String, MediaVariant>{};

  static String _parent(String path) => SourcePathRules.parentDirOf(path.replaceAll('\\', '/'));

  /// 仅处理同时有新增和缺项的目录。不会因名称相近而跨目录匹配。
  static Future<VideoEditionUpdate> prepare({
    required LibraryRepository repository,
    required MediaSourceGateway gateway,
    required Iterable<MediaVariant> originals,
    required Set<String> coveredCopies,
    required Iterable<ScannedFileEntry> files,
    required Iterable<MediaVariant> missing,
    required bool Function()? cancelled,
  }) async {
    final plan = VideoEditionUpdate._();
    final absent = {
      for (final v in missing)
        if (v.assetKind == AssetKind.video) v.id: v,
    };
    final parents = absent.values.map((v) => _parent(v.relativePath)).toSet()..remove('');
    if (parents.isEmpty) return plan;
    final old = <String, List<MediaVariant>>{};
    final live = <String, List<ScannedFileEntry>>{};
    for (final v in originals) {
      if (v.assetKind != AssetKind.video) continue;
      final dir = _parent(v.relativePath);
      if (parents.contains(dir)) (old[dir] ??= []).add(v);
    }
    for (final file in files) {
      if (file.assetKind != AssetKind.video) continue;
      final dir = _parent(file.relativePath);
      if (parents.contains(dir)) (live[dir] ??= []).add(file);
    }
    for (final entry in old.entries) {
      if (cancelled?.call() ?? false) break;
      final dir = entry.key;
      final previous = entry.value;
      final next = live[dir];
      if (next == null || next.isEmpty) continue;
      final oldPaths = previous.map((v) => v.relativePath).toSet();
      if (next.every((file) => oldPaths.contains(file.relativePath))) continue;
      final ids = previous.map((v) => v.workId).toSet();
      if (ids.length != 1 || previous.any((v) => v.workLocked || v.mappingLocked || v.scopeLocked)) continue;
      final work = await repository.findWorkById(ids.single);
      if (work == null || work.isManualLocked || work.scrapeStatus != ScrapeStatus.matched) continue;
      final episodes = await repository.getEpisodesByWork(work.id);
      final byId = {for (final e in episodes) e.id: e};
      // 旧副本仍参加归属和并发复核，但不占用正片的集号。
      final distinct = previous.where((v) => !coveredCopies.contains(v.id));
      final changes = _match(dir, work, distinct, next, byId);
      if (changes.isEmpty || !changes.keys.every(absent.containsKey) || (cancelled?.call() ?? false)) continue;
      // 再次读取直属清单，旧版重新出现或新文件还在传输时不切换。
      List<RemoteEntry> confirmation;
      try {
        confirmation = await gateway.listDirectory(dir);
      } catch (_) {
        continue;
      }
      final candidates = confirmation.where((v) => !v.isDirectory && KonataMediaExtensions.isVideoFile(v.name));
      final duplicates = VideoCopies.find(candidates, path: (e) => e.relativePath, size: (e) => e.size);
      final videos = candidates.where((v) => !duplicates.contains(v));
      final confirmed = {for (final v in videos) v.relativePath: v};
      if (confirmed.length != next.length ||
          videos.length != next.length ||
          !next.every(
            (file) =>
                confirmed[file.relativePath]?.size == file.fileSize &&
                confirmed[file.relativePath]?.remoteFileId == file.remoteFileId,
          )) {
        continue;
      }
      plan._works[work.id] = work;
      for (final v in previous) {
        plan._originals[v.id] = v;
        final episode = byId[v.episodeId];
        if (episode != null) plan._episodes[episode.id] = episode;
      }
      plan.replacements.addAll(changes);
    }
    return plan;
  }

  static Map<String, MediaVariant> _match(
    String dir,
    Work work,
    Iterable<MediaVariant> previous,
    Iterable<ScannedFileEntry> next,
    Map<String, Episode> episodes,
  ) {
    final folderIds = PersonalFilenameParser.tmdbIds(dir.split('/').last);
    if (folderIds.isNotEmpty && (folderIds.length != 1 || folderIds.single != work.tmdbId)) return {};
    final oldBySlot = <(int, int), MediaVariant>{};
    final oldTitles = <String, String>{};
    final lastEpisode = <int, int>{};
    (int, int)? slot(ParsedBdripRelease parsed) {
      final n = parsed.episode;
      if (parsed.category != EpisodeCategory.main ||
          parsed.season <= 0 ||
          n == null ||
          n < 1 ||
          parsed.episodeEnd != null ||
          parsed.fractionalEpisode != null) {
        return null;
      }
      return (parsed.season, n);
    }

    for (final v in previous) {
      if (PersonalFilenameParser.tmdbIds(v.fileName).any((id) => id != work.tmdbId)) return {};
      final episode = episodes[v.episodeId];
      if (episode == null) return {};
      if (episode.category == EpisodeCategory.extra && next.any((file) => file.relativePath == v.relativePath)) {
        continue;
      }
      if (episode.category != EpisodeCategory.main ||
          episode.episodeNumberEnd != null ||
          episode.extraType != null ||
          episode.workId != work.id) {
        return {};
      }
      final parsed = BdripParser.parseFileName(v.fileName, relativePath: v.relativePath);
      final key = slot(parsed);
      if (key == null || key != (episode.seasonNumber, episode.episodeNumber) || oldBySlot.containsKey(key)) return {};
      oldBySlot[key] = v;
      if (key.$2 > (lastEpisode[key.$1] ?? 0)) lastEpisode[key.$1] = key.$2;
      oldTitles[v.id] = parsed.cleanTitle.trim().toLowerCase();
    }
    final changes = <String, MediaVariant>{};
    final seen = <(int, int)>{};
    final confirmedTitles = <(int, String)>{};
    final appendedTitles = <(int, String)>{};
    final oldPaths = previous.map((v) => v.relativePath).toSet();
    for (final file in next) {
      if (PersonalFilenameParser.tmdbIds(file.fileName).any((id) => id != work.tmdbId)) return {};
      final parsed = BdripParser.parseFileName(file.fileName, relativePath: file.relativePath);
      if (parsed.category == EpisodeCategory.extra) continue;
      final key = slot(parsed);
      if (key == null || !seen.add(key)) return {};
      final title = parsed.cleanTitle.trim().toLowerCase();
      final v = oldBySlot.remove(key);
      if (v == null) {
        // 换版同时追更，只接受已绑定作品同季同名、接在旧集号之后的新正片。
        final last = lastEpisode[key.$1];
        if (folderIds.isEmpty ||
            last == null ||
            key.$2 <= last ||
            title.isEmpty ||
            file.fileSize <= 0 ||
            oldPaths.contains(file.relativePath)) {
          return {};
        }
        appendedTitles.add((key.$1, title));
        continue;
      }
      confirmedTitles.add((key.$1, title));
      if (file.relativePath == v.relativePath) continue;
      if (oldPaths.contains(file.relativePath) || file.fileSize <= 0) return {};
      if (folderIds.isEmpty && (oldTitles[v.id]!.isEmpty || oldTitles[v.id] != title)) {
        return {};
      }
      changes[v.id] = MediaVariant(
        id: v.id,
        workId: v.workId,
        episodeId: v.episodeId,
        sourceId: v.sourceId,
        relativePath: file.relativePath,
        fileName: file.fileName,
        fileSize: file.fileSize,
        remoteFileId: file.remoteFileId,
        externalSubtitles: file.externalSubtitles,
        releaseGroup: parsed.releaseGroup,
        subtitleGroup: file.subtitleGroupHint ?? parsed.subtitleGroup,
        videoCodec: parsed.videoCodec,
        bitDepth: parsed.bitDepth,
        resolution: parsed.resolution,
        audioCodec: parsed.audioCodec,
        assetScope: v.assetScope,
      );
    }
    return oldBySlot.isEmpty && confirmedTitles.containsAll(appendedTitles) ? changes : {};
  }

  /// 在同一事务中重新检查旧绑定、锁定、忽略项和新路径占用，整批成功或整批放弃。
  Future<bool> apply(
    LibraryRepository repository,
    MediaSource source,
    bool Function()? cancelled, {
    required Object? catalogToken,
  }) async {
    if (replacements.isEmpty || (cancelled?.call() ?? false)) return false;
    return repository.runInTransaction(() async {
      if (!source.hasSameConnection(await repository.findSourceById(source.id))) return false;
      final ignored = IgnoredSourcePaths(source, await repository.getIgnoredFolders(source.id));
      final dirs = {for (final v in replacements.values) _parent(v.relativePath)};
      if (replacements.values.any((v) => ignored.contains(v.relativePath))) return false;
      if (_originals.values.any((v) => ignored.contains(v.relativePath))) return false;
      // 全量扫描已读完整索引，单部刷新已确认独享目录。只有版本不确定时才重新枚举同源文件。
      if (catalogToken == null ||
          repository is! ScanCatalogReader ||
          !(repository as ScanCatalogReader).matchesScanCatalog(catalogToken)) {
        final variants = await repository.getVariantsBySource(source.id);
        final current = variants.where((v) => v.assetKind == AssetKind.video && dirs.contains(_parent(v.relativePath)));
        if (current.length != _originals.length || current.any((v) => !v.hasSameScanIdentity(_originals[v.id]))) {
          return false;
        }
      }
      for (final work in _works.values) {
        final latest = await repository.findWorkById(work.id);
        if (latest == null || !work.hasSameScrapeState(latest)) return false;
      }
      final episodes = await repository.getEpisodesByWorkIds(_works.keys.toList());
      final byId = {for (final e in episodes) e.id: e};
      if (_episodes.values.any((e) => !e.hasSameScrapeState(byId[e.id])) || (cancelled?.call() ?? false)) return false;
      await repository.upsertMediaVariantsBatch(replacements.values.toList());
      return true;
    });
  }
}
