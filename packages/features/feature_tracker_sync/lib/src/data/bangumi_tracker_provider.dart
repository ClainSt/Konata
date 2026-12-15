import 'package:konata_contracts/konata_contracts.dart';

import 'bangumi_queue_progress.dart';
import 'bangumi_sync_client.dart';
import 'bangumi_sync_config_store.dart';
import 'bangumi_sync_models.dart';

/// 自动同步被关闭或协调器已释放，队列保持原状。
final class BangumiPushInterrupted implements Exception {
  const BangumiPushInterrupted();
}

/// Bangumi 官方进度同步提供者实现。
///
/// 实现共享契约 [ProgressTrackerProvider]，由追番协调器统一编排入队与重试。
final class BangumiTrackerProvider implements ProgressTrackerProvider {
  /// 创建 Bangumi 追番提供者适配器。
  BangumiTrackerProvider({required this._configStore, required this._client});

  /// Bangumi 提供者固定标识。
  static const String trackerKey = 'bangumi';

  /// Bangumi 中文显示名称。
  static const String trackerDisplayName = 'Bangumi 番组计划';

  // 通用推送结果不带状态码，只识别适配器生成的鉴权标记，条目编号可能包含 401 或 403。
  static const _authPrefix = '鉴权失效：';
  static bool isAuthFailure(TrackerSyncResult result) =>
      result.errorMessage?.startsWith(_authPrefix) ?? false;

  final BangumiSyncConfigStore _configStore;
  final BangumiSyncClient _client;

  @override
  String get trackerId => trackerKey;

  @override
  String get displayName => trackerDisplayName;

  @override
  Future<bool> isConfigured() => _configStore.hasToken();

  @override
  Future<TrackerSyncResult> pushProgress(
    TrackerProgressPayload payload,
  ) async => (await pushBatch([payload])).single;

  /// 同一条目且目标状态一致的事件共享远端快照，结果仍按入参逐集返回。
  Future<List<TrackerSyncResult>> pushBatch(
    List<TrackerProgressPayload> batch, {
    bool Function()? canContinue,
    bool Function(BangumiLocalEpisodes local)? isStillComplete,
    Map<String, BangumiLocalEpisodes> localByWork = const {},
  }) async {
    if (batch.isEmpty) return [];
    final first = batch.first;
    if (batch.any(
      (p) =>
          p.externalSubjectId != first.externalSubjectId ||
          p.completed != first.completed,
    )) {
      throw ArgumentError('补推批次必须属于相同条目和状态');
    }
    final subjectId = int.tryParse(first.externalSubjectId.trim());
    if (subjectId == null || subjectId <= 0) {
      return List.filled(
        batch.length,
        const TrackerSyncResult.failed(
          errorMessage: '缺少有效的 Bangumi 条目编号',
          retryable: false,
        ),
      );
    }
    final results = <TrackerProgressPayload, TrackerSyncResult>{};
    for (final p in batch) {
      if ((p.episodeNumber ?? 0) <= 0) {
        results[p] = const TrackerSyncResult.failed(
          errorMessage: '缺少有效的正片集号映射',
          retryable: false,
        );
      }
    }
    final valid = batch.where((p) => !results.containsKey(p)).toList();
    if (valid.isEmpty) return [for (final p in batch) results[p]!];
    final common = await _pushValid(
      subjectId,
      valid,
      results,
      canContinue,
      localByWork,
      isStillComplete,
    );
    return [for (final p in batch) results[p] ?? common];
  }

  Future<TrackerSyncResult> _pushValid(
    int subjectId,
    List<TrackerProgressPayload> valid,
    Map<TrackerProgressPayload, TrackerSyncResult> results,
    bool Function()? canContinue,
    Map<String, BangumiLocalEpisodes> localByWork,
    bool Function(BangumiLocalEpisodes local)? isStillComplete,
  ) async {
    void checkActive() {
      if (canContinue?.call() == false) throw const BangumiPushInterrupted();
    }

    final completed = valid.first.completed;
    try {
      final token = await _configStore.readToken();
      checkActive();
      if (token == null || token.isEmpty) {
        return const TrackerSyncResult.failed(
          errorMessage: '$_authPrefix尚未登录 Bangumi',
          retryable: false,
        );
      }
      var collectionChanged = false;
      final existingCollection = await _client.fetchUserSubjectCollection(
        token: token,
        subjectId: subjectId,
      );
      checkActive();

      final remoteEpisodes = await _client.fetchSubjectEpisodes(
        token: token,
        subjectId: subjectId,
        type: 0,
      );
      checkActive();
      final targetStatus = completed
          ? BangumiEpisodeWatchStatus.watched
          : BangumiEpisodeWatchStatus.unwatched;
      final indexes =
          <BangumiLocalEpisodes?, Map<int, BangumiRemoteEpisodeProgress>>{};
      final changed = <int>{};
      final completionCandidates = <String, int>{};
      for (final payload in valid) {
        final number = payload.episodeNumber!;
        final meta = payload.extraMetadata;
        final local = localByWork[meta['workId']];
        final byNumber = indexes.putIfAbsent(
          local,
          () => BangumiEpisodeAligner.indexRemoteMainEpisodes(
            remoteEpisodes,
            local: local,
          ),
        );
        final range = pendingBangumiRange(number, meta);
        if (range == null) {
          results[payload] = const TrackerSyncResult.failed(
            errorMessage: '正片集号范围无效',
            retryable: false,
          );
          continue;
        }
        final (first, last) = range;
        final missing = BangumiEpisodeAligner.firstMissingNumber(
          byNumber,
          first,
          last,
        );
        if (missing != null) {
          results[payload] = TrackerSyncResult.failed(
            errorMessage: 'Bangumi 条目 $subjectId 未找到第 $missing 集',
            retryable: false,
          );
          continue;
        }
        for (var delta = 0; delta <= last - first; delta++) {
          final ep = byNumber[first + delta]!;
          if (ep.status != targetStatus) changed.add(ep.episodeId);
        }
        final total = meta['localMainEpisodeCount'];
        final count = meta['localCompletedCount'];
        if (completed &&
            !meta.containsKey('pendingFirst') &&
            total is int &&
            count is int &&
            total > 0 &&
            count == total &&
            local != null) {
          completionCandidates[local.work.id.value] = total;
        }
      }
      // 没有一条可对齐时也不应擅自把想看改为在看。
      if (valid.every(results.containsKey)) {
        return results[valid.first]!;
      }
      if (completed &&
          (existingCollection == null ||
              existingCollection == BangumiCollectionType.wish)) {
        await _client.upsertUserSubjectCollection(
          token: token,
          subjectId: subjectId,
          type: BangumiCollectionType.doing,
        );
        collectionChanged = true;
        checkActive();
      }

      if (changed.length == 1) {
        await _client.setEpisodeStatus(
          token: token,
          episodeId: changed.single,
          status: targetStatus,
        );
      } else if (changed.isNotEmpty) {
        await _client.patchSubjectEpisodes(
          token: token,
          subjectId: subjectId,
          episodeIds: changed.toList(),
          status: targetStatus,
        );
      }
      checkActive();
      final config = _configStore.readConfig();
      // 离线期间可能有新增分集或撤销操作。升为看过前，按当前绑定、完播记录和远端完整性复核一次。
      bool canMarkAll(MapEntry<String, int> entry) {
        final local = localByWork[entry.key];
        if (local == null ||
            local.main.length != entry.value ||
            isStillComplete?.call(local) == false) {
          return false;
        }
        final byNumber = indexes.putIfAbsent(
          local,
          () => BangumiEpisodeAligner.indexRemoteMainEpisodes(
            remoteEpisodes,
            local: local,
          ),
        );
        return local.main.every((ep) {
          final start = BangumiEpisodeAligner.resolveMainEpisodeNumberForPush(
            work: local.work,
            episode: ep,
          );
          return start != null &&
              BangumiEpisodeAligner.firstMissingNumber(
                    byNumber,
                    start,
                    ep.episodeNumberEnd,
                  ) ==
                  null;
        });
      }

      if (existingCollection != BangumiCollectionType.collect &&
          completionCandidates.isNotEmpty &&
          config.syncMode == BangumiSyncMode.autoCompleteAndPush &&
          config.autoMarkCollectionCompleted &&
          remoteEpisodes.isNotEmpty &&
          remoteEpisodes.every(
            (ep) =>
                changed.contains(ep.episodeId) ||
                ep.status == BangumiEpisodeWatchStatus.watched,
          ) &&
          completionCandidates.entries.any(canMarkAll)) {
        await _client.upsertUserSubjectCollection(
          token: token,
          subjectId: subjectId,
          type: BangumiCollectionType.collect,
        );
        collectionChanged = true;
      }
      return TrackerSyncResult.succeeded(
        remoteSummary:
            'subject=$subjectId ep=${valid.map((p) => p.episodeNumber).join(",")}${collectionChanged ? ' (收藏已更新)' : ''}',
      );
    } on BangumiPushInterrupted {
      rethrow;
    } on BangumiLocalCredentialUnavailable {
      rethrow;
    } on BangumiAuthException catch (error) {
      return TrackerSyncResult.failed(
        errorMessage: '$_authPrefix${error.message}',
        retryable: false,
      );
    } on BangumiApiException catch (error) {
      return TrackerSyncResult.failed(
        errorMessage: error.message,
        retryable: error.retryable,
      );
    } catch (error) {
      final redacted = NetworkErrorSanitizer.redactSecrets(error.toString());
      return TrackerSyncResult.failed(
        errorMessage: DiagnosticTextSanitizer.redactSecrets(redacted),
        retryable: true,
      );
    }
  }
}

/// 供静态模块清单使用的延迟代理提供者。
///
/// 在运行时依赖完成装配后自动委派至真实 [BangumiTrackerProvider] 实例。
final class DelegatingBangumiTrackerProvider
    implements ProgressTrackerProvider {
  /// 创建延迟代理实例。
  DelegatingBangumiTrackerProvider();

  BangumiTrackerProvider? _delegate;

  /// 绑定真实 Bangumi 提供者实现。
  void bind(BangumiTrackerProvider delegate) {
    _delegate = delegate;
  }

  /// 解除当前绑定实例。
  void unbind(BangumiTrackerProvider delegate) {
    if (identical(_delegate, delegate)) {
      _delegate = null;
    }
  }

  @override
  String get trackerId => BangumiTrackerProvider.trackerKey;

  @override
  String get displayName => BangumiTrackerProvider.trackerDisplayName;

  @override
  Future<bool> isConfigured() async {
    final delegate = _delegate;
    if (delegate == null) {
      return false;
    }
    return delegate.isConfigured();
  }

  @override
  Future<TrackerSyncResult> pushProgress(TrackerProgressPayload payload) async {
    final delegate = _delegate;
    if (delegate == null) {
      return const TrackerSyncResult.failed(
        errorMessage: 'Bangumi 同步提供者尚未完成装配',
        retryable: true,
      );
    }
    return delegate.pushProgress(payload);
  }
}
