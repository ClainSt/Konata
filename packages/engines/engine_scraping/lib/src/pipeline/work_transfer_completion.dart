import 'dart:developer' as developer;

import 'package:konata_contracts/konata_contracts.dart';

import 'library_repository.dart';

/// 资料库完成作品归属迁移后仍需独立执行的步骤。
enum WorkMergeFollowUp {
  playbackHistory('播放历史', 'work_merge_playback_failed'),
  scrapeCandidates('复核候选', 'work_merge_candidates_failed'),
  photos('作品图片', 'work_merge_photos_failed');

  const WorkMergeFollowUp(this.label, this.code);

  /// 用于提示尚未完成的步骤。
  final String label;

  /// 供诊断事件按步骤统计的故障码。
  final String code;
}

/// 手动归属和扫描归并共用的收尾操作，资料库已经提交，单个故障不阻止后续步骤。
abstract final class WorkTransferCompletion {
  /// 合并已同步提交进度，仅新建拆分目标需要单独迁移。
  static Future<Set<WorkMergeFollowUp>> finish({
    required LibraryRepository repository,
    required String sourceWorkId,
    required WorkRelationMergePlan applied,
    bool historyCommitted = false,
    Future<void> Function({required String sourceWorkId, required String targetWorkId, String? targetTitle})?
    mergePhotos,
    DiagnosticLogPort? diagnosticLog,
  }) async {
    final targetId = applied.target.id;
    final failures = <WorkMergeFollowUp>{};
    Future<void> run(WorkMergeFollowUp step, Future<void> Function() action) async {
      try {
        await action();
      } catch (error) {
        failures.add(step);
        final message = '作品归属已提交，${step.label}未全部迁移';
        developer.log('$message（${error.runtimeType}）', name: 'konata.work_transfer_completion');
        diagnosticLog?.logEvent(
          subsystem: DiagnosticSubsystem.scraper,
          code: step.code,
          message: message,
          severity: DiagnosticSeverity.warn,
          context: {'reason': error.runtimeType.toString()},
        );
      }
    }

    if (!historyCommitted) {
      await run(WorkMergeFollowUp.playbackHistory, () async {
        final byId = {for (final e in applied.episodes) e.id: e};
        final complete = repository.migrateWorkPlaybackHistory(
          sourceWorkId: sourceWorkId,
          movedVariantEpisodesByTarget: {
            targetId: {for (final v in applied.variants) v.id: byId[v.episodeId]},
          },
          sourceRetired: applied.retireSource,
        );
        if (!complete) throw StateError('部分播放记录缺少对应分集，仍保留在原作品');
      });
    }
    if (applied.retireSource) {
      await run(WorkMergeFollowUp.scrapeCandidates, () => repository.clearScrapeCandidates(sourceWorkId));
      if (mergePhotos != null) {
        await run(
          WorkMergeFollowUp.photos,
          () => mergePhotos(sourceWorkId: sourceWorkId, targetWorkId: targetId, targetTitle: applied.target.title),
        );
      }
    }
    return Set.unmodifiable(failures);
  }
}
