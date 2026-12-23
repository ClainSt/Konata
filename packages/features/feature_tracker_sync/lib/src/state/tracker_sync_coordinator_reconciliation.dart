part of 'tracker_sync_coordinator.dart';

extension _TrackerSyncCoordinatorReconciliation on TrackerSyncCoordinator {
  Future<BangumiWorkSyncResult> _syncWorkInternal(
    WorkId workId, {
    int? expectedSubject,
    List<TrackerSyncQueueItem>? pendingUnwatched,
    bool allowEmptyMatch = false,
    Future<String?> Function()? batchToken,
    Future<Map<int, BangumiCollectionType?>> Function()? batchCollections,
  }) async {
    final work = _databases.library.works.findById(workId);
    if (work == null || work.isDeleted) {
      return BangumiWorkSyncResult(workId: workId, workTitle: workId.value, skippedReason: '作品不存在或已删除');
    }

    final subjectId = work.bangumiId;
    if (subjectId == null || subjectId <= 0) {
      return BangumiWorkSyncResult(workId: work.id, workTitle: work.title, skippedReason: '未绑定 Bangumi 条目编号');
    }

    if (expectedSubject != null && expectedSubject != subjectId) {
      return BangumiWorkSyncResult(workId: work.id, workTitle: work.title, skippedReason: '作品绑定已变更');
    }

    if (authInvalid) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        authInvalid: true,
        errorMessage: authErrorMessage ?? 'Bangumi PAT 已失效，请重新绑定',
      );
    }

    String? token;
    var pushed = 0;
    var pulled = 0;
    final epoch = ++_tokenPresenceEpoch;
    try {
      token = await (batchToken?.call() ?? _configStore.readToken());
      if (batchToken == null || !_hasToken || token == null || token.isEmpty) {
        _recordTokenPresence(token != null && token.isNotEmpty, epoch);
      }
      if (token == null || token.isEmpty) {
        return BangumiWorkSyncResult(
          workId: work.id,
          workTitle: work.title,
          subjectId: subjectId,
          skippedReason: '尚未登录 Bangumi',
        );
      }

      final library = _databases.library;
      var episodes = library.episodes.listByWork(work.id);
      var episodeRevision = library.engine.changeBus.revision;
      if (!episodes.any((e) => !e.isDeleted && e.category == EpisodeCategory.main && e.seasonNumber > 0)) {
        return BangumiWorkSyncResult(
          workId: work.id,
          workTitle: work.title,
          subjectId: subjectId,
          skippedReason: episodes.any((e) => !e.isDeleted && e.category == EpisodeCategory.main && e.seasonNumber == 0)
              ? '仅第 0 季正片'
              : '没有正片',
        );
      }
      final user = _databases.userState;
      final mainIds = TrackerSyncCoordinator._mainEpisodeNumbers(episodes).keys.toSet();
      final completedIds = user.playbackRecords.completedEpisodeIds(mainIds, workId: work.id);
      var progressRevision = user.engine.changeBus.revision;
      final cancellations =
          pendingUnwatched ?? _pendingUnwatchedBySubject()[subjectId.toString()] ?? const <TrackerSyncQueueItem>[];
      var progressChanged = false;
      bool hasNewProgress() {
        if (_pendingCompletionEvents.any((event) => event.workId == work.id && mainIds.contains(event.episodeId))) {
          return true;
        }
        if (progressRevision == user.engine.changeBus.revision) return false;
        progressRevision = user.engine.changeBus.revision;
        return !setEquals(completedIds, user.playbackRecords.completedEpisodeIds(mainIds, workId: work.id));
      }

      BangumiWorkSyncResult stopped() => BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        pushedEpisodes: pushed,
        skippedReason: progressChanged ? '同步期间观看状态已修改' : '同步已停止',
      );
      bool bindingIntact() {
        if (hasNewProgress()) {
          progressChanged = true;
          return false;
        }
        final current = library.works.findById(work.id);
        if (current == null ||
            current.isDeleted ||
            current.bangumiId != subjectId ||
            current.matchedSeason != work.matchedSeason ||
            current.tmdbMediaType != work.tmdbMediaType) {
          return false;
        }
        // 仅在网络等待期间发生库写入时复核集号与归属。改名可继续，改集、移除和改类须重做对齐。
        final revision = library.engine.changeBus.revision;
        if (revision == episodeRevision) return true;
        final updated = library.episodes.listByWork(work.id);
        if (!mapEquals(
          TrackerSyncCoordinator._mainEpisodeNumbers(episodes),
          TrackerSyncCoordinator._mainEpisodeNumbers(updated),
        )) {
          return false;
        }
        episodes = updated;
        episodeRevision = revision;
        return true;
      }

      if (authInvalid || _disposed) return stopped();
      final index = await batchCollections?.call();
      if (authInvalid || _disposed) return stopped();
      // 缺键代表分页不完整，不能等同于未收藏。同一编号再次出现也要复核前次写入。
      final indexed = index?.containsKey(subjectId) ?? false;
      final cached = index?.remove(subjectId);
      if (allowEmptyMatch && indexed && cached == null) {
        if (!bindingIntact()) return stopped();
        if (completedIds.isEmpty) {
          return BangumiWorkSyncResult(workId: work.id, workTitle: work.title, subjectId: subjectId, noProgress: true);
        }
      }
      final remoteEpisodes = await _client.fetchSubjectEpisodes(token: token, subjectId: subjectId, type: 0);
      if (authInvalid || _disposed) return stopped();
      final needsCheck =
          !indexed ||
          (cached == null &&
              (remoteEpisodes.any((ep) => ep.status == BangumiEpisodeWatchStatus.watched) || completedIds.isNotEmpty));
      final existingCollection = needsCheck
          ? await _client.fetchUserSubjectCollection(
              token: token,
              subjectId: subjectId,
              username: _config.verifiedProfile?.username,
            )
          : cached;
      if (authInvalid || _disposed || !bindingIntact()) return stopped();
      final excluded = pendingBangumiCancellations(work, episodes, cancellations);

      final plan = BangumiEpisodeAligner.buildPlan(
        pendingCancellations: excluded,
        collectionWatched: existingCollection == BangumiCollectionType.collect,
        work: work,
        localEpisodes: episodes,
        completedLocalEpisodeIds: completedIds,
        remoteEpisodes: remoteEpisodes,
        syncMode: _config.syncMode,
      );
      if (plan.matchedLocalEpisodes.isEmpty) {
        return BangumiWorkSyncResult(
          workId: work.id,
          workTitle: work.title,
          subjectId: subjectId,
          skippedReason: excluded.isEmpty ? '未找到可对齐的正片剧集' : '正在同步取消已看状态',
        );
      }

      if (plan.episodeIdsToPushWatched.isNotEmpty) {
        await _client.patchSubjectEpisodes(
          token: token,
          subjectId: subjectId,
          episodeIds: plan.episodeIdsToPushWatched,
          status: BangumiEpisodeWatchStatus.watched,
        );
        pushed = plan.episodeIdsToPushWatched.length;
        // 推送等待期间作品可能被改绑，不再把原条目的观看记录写回新绑定。
        if (authInvalid || _disposed || !bindingIntact()) return stopped();
      }

      if (plan.localEpisodeIdsToPullWatched.isNotEmpty) {
        pulled = _applyPulledEpisodeCompletions(
          inferred: plan.inferredEpisodeIds,
          work: work,
          episodes: episodes,
          pulledEpisodeIds: plan.localEpisodeIdsToPullWatched,
        );
      }

      var collectionUpdated = false;
      // 特典、未绑定季和远端缺号均不代表当前番组有观看进度。
      final localCompletedAfter = plan.matchedLocalEpisodes.where((ep) => completedIds.contains(ep.id)).length + pulled;
      final hasAnyCompleted = localCompletedAfter > 0;
      final shouldMarkCollect =
          _config.autoMarkCollectionCompleted &&
          _config.syncMode == BangumiSyncMode.autoCompleteAndPush &&
          plan.allLocalCompletedAfterPull &&
          plan.allRemoteCompletedAfterPush;

      if (shouldMarkCollect && existingCollection != BangumiCollectionType.collect) {
        await _client.upsertUserSubjectCollection(
          token: token,
          subjectId: subjectId,
          type: BangumiCollectionType.collect,
        );
        collectionUpdated = true;
      } else if (hasAnyCompleted && (existingCollection == null || existingCollection == BangumiCollectionType.wish)) {
        await _client.upsertUserSubjectCollection(
          token: token,
          subjectId: subjectId,
          type: BangumiCollectionType.doing,
        );
        collectionUpdated = true;
      }

      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        matchedLocalEpisodeCount: plan.matchedLocalEpisodes.length,
        localCompletedEpisodeCount: localCompletedAfter,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        collectionUpdated: collectionUpdated,
      );
    } on BangumiLocalCredentialUnavailable catch (error, stack) {
      _recordLocalCredentialFailure(error, stack, epoch);
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        authInvalid: true,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: BangumiLocalCredentialUnavailable.message,
      );
    } on BangumiAuthException catch (error) {
      final nowMs = _clock().toUtc().millisecondsSinceEpoch;
      final safeMsg = _sanitizeError(error.message, extraSecret: token);
      _authInvalidByTracker[BangumiTrackerProvider.trackerKey] = true;
      _authMessageByTracker[BangumiTrackerProvider.trackerKey] = safeMsg;
      _configStore.writeAuthState(authInvalid: true, authError: safeMsg, updatedAtMs: nowMs);
      _statusMessage = safeMsg;
      _safeNotify();
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        authInvalid: true,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: safeMsg,
      );
    } on BangumiApiException catch (error) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: _sanitizeError(error.message, extraSecret: token),
      );
    } catch (error) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: _sanitizeError(error.toString(), extraSecret: token),
      );
    }
  }

  Future<BangumiLibrarySyncReport> _syncAllInternal({
    bool checkEveryEpisode = false,
    bool ignoreManualGuard = false,
    Map<WorkId, int>? selected,
  }) async {
    _progress = BangumiSyncProgress(selectedOnly: selected != null);
    _lastReport = null;
    Timer? progressTimer;
    _setBusy(true);
    final startedAt = _clock();
    try {
      _config = _configStore.readConfig();
      if (!ignoreManualGuard && !_config.enabled) {
        final report = BangumiLibrarySyncReport(
          startedAt: startedAt,
          finishedAt: _clock(),
          errorMessages: const <String>['Bangumi 追番同步已关闭'],
        );
        _lastReport = report;
        _statusMessage = 'Bangumi 追番同步已关闭';
        return report;
      }

      if (authInvalid) {
        final msg = authErrorMessage ?? 'Bangumi PAT 已失效，请重新绑定后再试';
        final report = BangumiLibrarySyncReport(
          startedAt: startedAt,
          finishedAt: _clock(),
          authInvalid: true,
          errorMessages: <String>[msg],
        );
        _lastReport = report;
        _statusMessage = msg;
        return report;
      }

      final cancellations = _pendingUnwatchedBySubject();
      if (selected == null) {
        await _flushDueQueueInternal(
          trackerId: BangumiTrackerProvider.trackerKey,
          includeBackoffScheduled: true,
          nowOverride: startedAt,
        );
      }
      if (authInvalid) {
        final msg = authErrorMessage ?? 'Bangumi PAT 已失效，请重新绑定后再试';
        final report = BangumiLibrarySyncReport(
          startedAt: startedAt,
          finishedAt: _clock(),
          authInvalid: true,
          errorMessages: <String>[msg],
        );
        _lastReport = report;
        _statusMessage = msg;
        return report;
      }

      final visible = _databases.library.works.listVisible();
      final works = selected == null ? visible : visible.where((w) => selected.containsKey(w.id)).toList();
      final failedSubjects = <WorkId, int>{};
      final skipCounts = <String, int>{};
      void skip(String reason, [int count = 1]) {
        skipCounts[reason] = (skipCounts[reason] ?? 0) + count;
      }

      if (selected != null && selected.length > works.length) {
        skip('作品已移除', selected.length - works.length);
      }
      var syncedWorks = 0;
      var noProgressCount = 0;
      var skippedWorks = (selected?.length ?? works.length) - works.length;
      var pushedEpisodes = 0;
      var pulledEpisodes = 0;
      var updatedCollections = 0;
      var failedWorks = 0;
      var hitAuthInvalid = false;
      final errors = <String>[];

      // 同一远端条目的读写串行，彼此独立的作品共用四个工作槽。
      final groups = <int, List<WorkRecord>>{};
      for (final work in works) {
        final id = work.bangumiId;
        if (id == null || id <= 0) {
          skip('未绑定 Bangumi ID');
          skippedWorks++;
          continue;
        }
        if (selected != null && selected[work.id] != id) {
          skippedWorks++;
          skip('作品绑定已变更');
          continue;
        }
        (groups[id] ??= []).add(work);
      }
      // 未补推成功的条目必须继续逐集核对，不能仅根据收藏清单判定。
      final pendingSubjects = {for (final item in pendingBangumiItems) int.tryParse(item.externalSubjectId)};
      final jobs = groups.values.iterator;
      final active = <WorkId, String>{};
      final username = _config.verifiedProfile?.username;
      var indexLabel = '读取 Bangumi 动画收藏';
      final indexWatch = Stopwatch();
      var collectionPages = 0;
      var unresolvedSubjects = 0;
      var readingIndex = groups.length >= 20 && username != null && username.isNotEmpty;
      void publish() {
        if (_disposed) return;
        _progress = BangumiSyncProgress(
          total: selected?.length ?? works.length,
          selectedOnly: selected != null,
          synced: syncedWorks,
          noProgressCount: noProgressCount,
          skipped: skippedWorks,
          failed: failedWorks,
          pushed: pushedEpisodes,
          pulled: pulledEpisodes,
          active: readingIndex ? [indexLabel] : List.unmodifiable(active.values),
        );
        _safeNotify();
      }

      // 同一批次复用本机凭据，网页会话仍通过凭据仓按需续期。
      late final pat = _configStore.readToken();
      Future<String?> readToken() => _configStore.oauthSession == null ? pat : _configStore.readToken();
      Future<Map<int, BangumiCollectionType?>> loadIndex() async {
        if (!readingIndex || username == null) return {};
        try {
          final token = await readToken();
          if (token == null || token.isEmpty) return {};
          indexWatch.start();
          final result = await _client.fetchCollectionIndex(
            token: token,
            username: username,
            subjects: groups.keys.toSet(),
            onProgress: (loaded, total) {
              collectionPages++;
              indexLabel = '读取动画收藏 $loaded / $total 条';
            },
          );
          unresolvedSubjects = groups.length - result.length;
          return result;
        } finally {
          indexWatch.stop();
          readingIndex = false;
        }
      }

      late final index = loadIndex();
      Future<void> worker() async {
        while (!hitAuthInvalid && !authInvalid && !_disposed && jobs.moveNext()) {
          final group = jobs.current;
          for (final work in group) {
            if (hitAuthInvalid || authInvalid || _disposed) return;
            active[work.id] = work.title;
            final res = await _syncWorkInternal(
              work.id,
              expectedSubject: work.bangumiId,
              pendingUnwatched: cancellations[work.bangumiId.toString()] ?? const [],
              allowEmptyMatch: selected == null && !checkEveryEpisode && !pendingSubjects.contains(work.bangumiId),
              batchToken: readToken,
              batchCollections: () => index,
            );
            active.remove(work.id);
            // 收藏更新可能晚于单集写入失败，报告保留已实际完成的数量。
            pushedEpisodes += res.pushedEpisodes;
            pulledEpisodes += res.pulledEpisodes;
            if (res.authInvalid || res.hasError) {
              failedWorks++;
              if (!res.authInvalid) failedSubjects[work.id] = work.bangumiId!;
              hitAuthInvalid = hitAuthInvalid || res.authInvalid;
              errors.add('${res.workTitle}：${res.errorMessage ?? "登录已失效"}');
            } else if (res.skippedReason != null) {
              skip(res.skippedReason!);
              skippedWorks++;
            } else {
              syncedWorks++;
              if (res.noProgress) noProgressCount++;

              if (res.collectionUpdated) updatedCollections++;
            }
          }
        }
      }

      final workers = [for (var i = 0; i < math.min(4, groups.length); i++) worker()];
      publish();
      progressTimer = Timer.periodic(const Duration(milliseconds: 300), (_) => publish());
      await Future.wait(workers);
      progressTimer.cancel();
      publish();
      if (authInvalid) hitAuthInvalid = true;

      final finishedAt = _clock();
      if (selected == null && !hitAuthInvalid && !_disposed && (failedWorks == 0 || syncedWorks > 0)) {
        _config = _config.copyWith(lastFullSyncAtMs: finishedAt.toUtc().millisecondsSinceEpoch);
        await _configStore.saveConfig(_config);
      }

      final report = BangumiLibrarySyncReport(
        startedAt: startedAt,
        finishedAt: finishedAt,
        syncedWorks: syncedWorks,
        noProgressCount: noProgressCount,
        skippedWorks: skippedWorks,
        pushedEpisodes: pushedEpisodes,
        pulledEpisodes: pulledEpisodes,
        updatedCollections: updatedCollections,
        failedWorks: failedWorks,
        authInvalid: hitAuthInvalid,
        errorMessages: errors,
        collectionDuration: indexWatch.elapsedTicks > 0 ? indexWatch.elapsed : null,
        collectionPages: collectionPages,
        unresolvedSubjects: unresolvedSubjects,
        failedSubjects: Map.unmodifiable(failedSubjects),
        skipCounts: Map.unmodifiable(skipCounts),
        selectedOnly: selected != null,
      );
      _lastReport = report;
      _statusMessage = hitAuthInvalid
          ? (errors.isNotEmpty ? errors.first : 'Bangumi PAT 已失效，请重新绑定')
          : '同步结束，成功 $syncedWorks 部，跳过 $skippedWorks 部，失败 $failedWorks 部，推送 $pushedEpisodes 集，回写 $pulledEpisodes 集';
      return report;
    } finally {
      progressTimer?.cancel();
      _progress = null;
      _setBusy(false);
    }
  }

  int _applyPulledEpisodeCompletions({
    required Set<EpisodeId> inferred,
    required WorkRecord work,
    required List<EpisodeRecord> episodes,
    required List<EpisodeId> pulledEpisodeIds,
  }) {
    final variants = _databases.library.mediaVariants.listByWork(work.id);
    final firstByEpisode = <EpisodeId, VariantId>{};
    for (final variant in variants) {
      final id = variant.episodeId;
      if (id != null && !variant.isDeleted && variant.assetKind == AssetKind.video) {
        firstByEpisode[id] ??= variant.id;
      }
    }
    final epById = <EpisodeId, EpisodeRecord>{for (final ep in episodes) ep.id: ep};
    final nowMs = _clock().toUtc().millisecondsSinceEpoch;

    // 网络请求期间可能又有进度写入，在回写事务内读取当前断点并统一通知。
    final records = _databases.userState.playbackRecords;
    var written = 0;
    _databases.userState.engine.runTransaction((tx) {
      final latest = records.findLatestByEpisodes(pulledEpisodeIds, workId: work.id);
      for (final epId in pulledEpisodeIds) {
        final ep = epById[epId];
        if (ep == null) {
          continue;
        }
        final existing = latest[epId];
        // 整部看过仅补空白记录。手动撤销或回到起点也可能留下零秒的未完播记录。
        if (existing != null && (existing.isCompleted || inferred.contains(epId))) {
          continue;
        }
        written++;
        final variantId =
            existing?.variantId ?? firstByEpisode[epId] ?? VariantId.trusted('tracker_sync_${work.id.value}');

        // 从远端回写本地完成状态时直接更新播放记录表，避免再次触发出站推送循环。
        records.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id:
                existing?.id ??
                records.availableRecordId(
                  'tracker_pull_${work.id.value}_${epId.value}',
                  workId: work.id,
                  episodeId: epId,
                ),
            canonicalKey: existing?.canonicalKey ?? ep.canonicalKey,
            workId: work.id,
            episodeId: epId,
            variantId: variantId,
            seasonNumber: ep.seasonNumber,
            episodeNumber: ep.episodeNumber,
            episodeTitle: ep.title ?? '',
            sourceKind: existing?.sourceKind ?? MediaSourceKind.local,
            playedAtMs: existing?.playedAtMs ?? nowMs,
            positionSeconds: existing?.positionSeconds ?? 0,
            durationSeconds: existing?.durationSeconds ?? 0,
            isCompleted: true,
            updatedAtMs: nowMs,
            sourceDeviceId: 'bangumi_tracker',
          ),
        );
      }
    });
    return written;
  }
}
