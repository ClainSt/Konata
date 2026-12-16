import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_storage/konata_storage.dart';

import 'detail_edit_models.dart';

/// 详情页手动匹配与文件迁移的提交和后续艺术图整理。
abstract final class DetailWorkMergeHelper {
  /// 按打开时的作品版本绑定番组，混合绑定同时重建目标季的分集。
  static Future<Work> bindBangumi({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required TmdbService tmdbService,
    required BangumiService bangumiService,
    required String workId,
    required BangumiMatchRequest request,
    Work? expectedWork,
  }) async {
    final binding = await ManualWorkBinding.begin(repository, workId, expected: expectedWork);
    final updated = await binding.bindBangumi(request, tmdb: tmdbService, bangumi: bangumiService);
    await renameCommittedWorkPhotos(photosStorage.renameWorkFolderIfNeeded, updated.id, updated.title);
    return await repository.findWorkById(workId) ?? updated;
  }

  /// 迁移整部作品或勾选的物理文件，提交后再合并本机艺术图。
  static Future<WorkMergeOutcome> transferVariantsToTarget({
    required LibraryRepository repository,
    required PhotosStorage photosStorage,
    required String sourceWorkId,
    required String targetWorkId,
    List<String>? selectedVariantIds,
    EpisodeCategory? forceCategory,
  }) async {
    final chosenIds = selectedVariantIds?.toList(growable: false);
    await ReleaseGroups.prepare();
    late final List<Episode> existingEpisodes;
    final applied = repository.applyWorkMerge(
      sourceWorkId: sourceWorkId,
      targetWorkId: targetWorkId,
      plan: (snapshot) {
        existingEpisodes = snapshot.targetEpisodes;
        return ManualWorkTransfer.planMerge(snapshot: snapshot, selectedIds: chosenIds, forceCategory: forceCategory);
      },
    );

    final failures = await WorkTransferCompletion.finish(
      repository: repository,
      sourceWorkId: sourceWorkId,
      applied: applied,
      existingEpisodes: existingEpisodes,
      mergePhotos: photosStorage.mergeWorkPhotos,
    );
    return WorkMergeOutcome(
      targetWork: applied.target,
      movedVariantCount: applied.variants.length,
      sourceWorkDeleted: applied.retireSource,
      sourceWorkId: sourceWorkId,
      followUpFailures: failures,
    );
  }
}
