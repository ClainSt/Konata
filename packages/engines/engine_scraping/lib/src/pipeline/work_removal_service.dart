import 'dart:developer' as developer;

import 'package:konata_contracts/konata_contracts.dart';

import 'library_repository.dart';

/// 作品移除后独立执行的本地清理步骤。
enum WorkRemovalFollowUp { scrapeCandidates, photos }

/// 作品索引移除的提交结果，不将后置清理错误解释为关系回滚。
final class WorkRemovalResult {
  const WorkRemovalResult({
    required this.removed,
    this.followUpFailures = const {},
  });

  /// 本次是否实际移除了作品索引。
  final bool removed;

  /// 未完成的独立清理步骤。
  final Set<WorkRemovalFollowUp> followUpFailures;

  /// 已提交后的独立清理是否全部完成。
  bool get followUpComplete => followUpFailures.isEmpty;
}

/// 媒体库及详情页共用的作品移除操作，严格区分资料库事务与独立缓存清理。
abstract final class WorkRemovalService {
  /// 移除索引、可选忽略目录，并清理受管本机图片；不接触物理媒体源。
  static Future<WorkRemovalResult> remove({
    required LibraryRepository repository,
    WorkRemovalTarget? expected,
    required Future<void> Function(String) deleteWorkPhotos,
    required DomainEventBus eventBus,
    required String workId,
    required bool ignoreFolderOnRescan,
    required int occurredAtMs,
  }) async {
    final ignoredSources = repository.deleteWorkRelations(
      workId,
      expected: expected,
      ignoreFolderOnRescan: ignoreFolderOnRescan,
    );
    if (ignoredSources == null) return const WorkRemovalResult(removed: false);

    final failures = <WorkRemovalFollowUp>{};
    Future<void> followUp(
      WorkRemovalFollowUp step,
      Future<void> Function() action,
    ) async {
      try {
        await action();
      } catch (error) {
        failures.add(step);
        developer.log(
          '作品索引已移除，后置步骤 ${step.name} 未完成：${error.runtimeType}',
          name: 'konata.work_removal',
        );
      }
    }

    await followUp(
      WorkRemovalFollowUp.scrapeCandidates,
      () => repository.clearScrapeCandidates(workId),
    );
    await followUp(WorkRemovalFollowUp.photos, () => deleteWorkPhotos(workId));

    for (final sourceId in ignoredSources) {
      eventBus.publish(
        MediaSourceChangedEvent(
          sourceId: SourceId.trusted(sourceId),
          reason: 'ignored_folder_added',
          occurredAtMs: occurredAtMs,
        ),
      );
    }
    eventBus.publish(
      LibraryWorkChangedEvent(
        workId: WorkId.trusted(workId),
        reason: 'deleted',
        occurredAtMs: occurredAtMs,
      ),
    );
    return WorkRemovalResult(
      removed: true,
      followUpFailures: Set.unmodifiable(failures),
    );
  }
}
