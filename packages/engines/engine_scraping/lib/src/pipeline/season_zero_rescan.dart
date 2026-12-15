import '../matching/directory_grouper.dart';
import '../models/media_variant.dart';
import '../models/work.dart';
import 'library_repository.dart';
import 'scrape_transfer.dart';
import 'scrape_work_persister.dart';

/// 识别同一目录内已分别绑定到不同 Bangumi 条目的第 0 季特别篇。
/// 重扫先按媒体源和完整路径确定原归属，不能依据命中次数将整个目录归到一部。
final class SeasonZeroRescan {
  SeasonZeroRescan._(this.folder);

  final GroupedWorkFolder folder;
  final ownersById = <String, Work>{};
  final workIdByBangumiId = <int, String>{};
  final _changes = <MediaVariant>[];
  final _unassigned = <MediaVariant>[];

  bool get isSplit => ownersById.length >= 2 && workIdByBangumiId.length >= 2;
  bool get hasNewFiles => _unassigned.isNotEmpty;
  bool get hasChanges => _changes.isNotEmpty;
  List<String> get orderedWorkIds => ownersById.keys.toList(growable: false);
  String get reviewId => ScrapeWorkPersister.deterministicId(
    '${folder.variants.first.sourceId}::s0-review::${folder.folderRelativePath}',
  );

  /// 只有需要调整文件归属时才重新匹配。字幕增删、文件大小和远端标识变化都沿用原分集。
  static SeasonZeroRescan inspect({
    required GroupedWorkFolder folder,
    required Map<String, Work> worksById,
    required Map<String, MediaVariant> sourceVariantByPath,
  }) {
    final result = SeasonZeroRescan._(folder);
    for (final file in folder.variants) {
      final previous =
          sourceVariantByPath['${file.sourceId}::${file.relativePath}'];
      final owner = previous == null ? null : worksById[previous.workId];
      if (previous == null ||
          owner == null ||
          owner.scrapeStatus != ScrapeStatus.matched ||
          owner.tmdbMediaType != TmdbMediaType.tv ||
          owner.matchedSeason != 0 ||
          (owner.bangumiId ?? 0) <= 0) {
        result._unassigned.add(file);
        continue;
      }
      result.ownersById[owner.id] = owner;
      result.workIdByBangumiId.putIfAbsent(owner.bangumiId!, () => owner.id);
      if (previous.fileSize != file.fileSize ||
          (file.remoteFileId != null &&
              previous.remoteFileId != file.remoteFileId) ||
          !previous.hasSameSubtitles(file)) {
        result._changes.add(
          previous.copyWith(
            fileSize: file.fileSize,
            remoteFileId: file.remoteFileId,
            externalSubtitles: file.externalSubtitles,
          ),
        );
      }
    }
    return result;
  }

  /// 新文件没能匹配时，单独放入待复核列表，保留原有作品、剧照和分集编号。
  GroupedWorkFolder reviewFolder() => GroupedWorkFolder(
    folderRelativePath: folder.folderRelativePath,
    folderName: folder.folderName,
    cleanTitle: folder.cleanTitle,
    seasonHint: 0,
    variants: _unassigned,
    slotAssignmentsByPath: {
      for (final file in _unassigned)
        file.relativePath: ?folder.slotAssignmentsByPath[file.relativePath],
    },
  );

  /// 用户已处理的待复核条目不能被重扫自动接管。
  void checkReviewWork(Work? previous, ScanVariantIndex index) {
    if (previous != null &&
        (previous.scrapeStatus != ScrapeStatus.needsReview ||
            previous.isManualLocked ||
            previous.hasFieldLock ||
            previous.tmdbId != null ||
            previous.bangumiId != null)) {
      throw ScrapeWorkConflict(previous.id);
    }
    for (final file in _unassigned) {
      final old = index.findByPath(file.sourceId, file.relativePath);
      if (old != null &&
          (old.workId != previous?.id ||
              old.mappingLocked ||
              old.scopeLocked ||
              old.workLocked)) {
        throw ScrapeWorkConflict(old.workId);
      }
    }
  }

  /// 调用方在同一事务内处理待复核文件，失败时连同字幕和文件属性一并回滚。
  Future<void> updateKnownFiles(
    LibraryRepository repository,
    ScanVariantIndex index, {
    ScrapeTransfer? transfer,
    required Set<String> written,
  }) async {
    for (final owner in ownersById.values) {
      if (written.contains(owner.id)) continue;
      final current = await repository.findWorkById(owner.id);
      if (current == null || !owner.hasSameScrapeState(current)) {
        throw ScrapeWorkConflict(owner.id);
      }
    }
    _changes.removeWhere((file) => written.contains(file.workId));
    for (final file in _changes) {
      final original = index[file.id];
      if (original == null ||
          !original.hasSameScanIdentity(
            await repository.findVariantById(file.id),
          )) {
        throw ScrapeWorkConflict(file.workId);
      }
    }
    if (_changes.isNotEmpty) {
      if (transfer != null) {
        transfer.variants.addAll(_changes);
      } else {
        await repository.upsertMediaVariantsBatch(_changes);
      }
    }
  }

  /// 仅在事务提交后更新同一批扫描的索引。
  void publish(ScanVariantIndex index) => index.recordPersisted(_changes);
}
