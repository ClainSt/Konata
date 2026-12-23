part of 'tracker_sync_coordinator.dart';

extension _TrackerSyncCoordinatorQueue on TrackerSyncCoordinator {
  void _onEpisodeCompletionEvent(EpisodeCompletionChangedEvent event) {
    if (_disposed) return;
    final entry = TrackerCompletion.capture(_databases, event);
    if (entry == null) return;
    final current = _openCompletions;
    if (current != null) {
      current.add(entry);
      return;
    }
    final batch = [entry];
    _waitingCompletions.add(batch);
    final task = _enqueueSerial(() => _handleCompletionBatch(batch));
    _openCompletions = batch;
    unawaited(
      task.whenComplete(() => _sealCompletions(batch)).catchError((Object error, StackTrace stack) {
        if (_disposed) return;
        _diagnosticLog.logError(
          subsystem: DiagnosticSubsystem.tracker,
          code: 'TRACKER_EVENT_QUEUE_FAILED',
          message: '完播事件入队或自动补推失败',
          error: error.runtimeType.toString(),
          stackTrace: stack,
          source: 'TrackerSyncCoordinator',
        );
        _statusMessage = '完播同步中断，请检查待推队列并手动同步';
        _safeNotify();
      }),
    );
  }

  void _sealCompletions(List<TrackerCompletion> batch) {
    if (identical(_openCompletions, batch)) _openCompletions = null;
    _waitingCompletions.remove(batch);
  }

  void _onConfigUpdated(BangumiSyncConfig next) {
    _config = next;
    _scheduleAutoFlush();
    _safeNotify();
  }

  void _onBangumiQueueUpdated(List<TrackerSyncQueueItem> items) {
    _pendingBangumiItems = items;
    _scheduleAutoFlush();
    _safeNotify();
  }

  bool get _automaticSyncEnabled => !_disposed && _config.enabled && _config.autoSyncOnEpisodeComplete;

  // 默认只在最早一条记录到期时唤醒。显式提供轮询周期时仍兼顾其他平台。
  void _scheduleAutoFlush() {
    _autoFlushTimer?.cancel();
    if (!_automaticSyncEnabled || _autoFlushPending) return;
    var delay = _autoFlushInterval;
    if (delay == null || _providers.length == 1) {
      if ((delay == null && !_autoFlushOnEvent) ||
          isTrackerAuthInvalid(BangumiTrackerProvider.trackerKey) ||
          (!_hasToken && !_localCredentialUnavailable)) {
        return;
      }
      var earliest = TrackerSyncCoordinator.nonRetryableNextRetryAtMs;
      for (final item in _pendingBangumiItems) {
        earliest = math.min(earliest, item.nextRetryAtMs);
        if (earliest == 0) break;
      }
      if (earliest == TrackerSyncCoordinator.nonRetryableNextRetryAtMs) return;
      // 安全存储暂不可用时不消耗队列重试次数，也不能反复立即调度。
      final remaining = earliest - _clock().millisecondsSinceEpoch;
      final minimum = _localCredentialUnavailable ? TrackerSyncCoordinator.backoffDelaySeconds.first * 1000 : 1000;
      delay ??= Duration(milliseconds: math.max(minimum, remaining));
    }
    _autoFlushTimer = Timer(delay, () => unawaited(_runAutoFlush()));
  }

  Future<void> _runAutoFlush() async {
    _autoFlushPending = true;
    try {
      await _enqueueSerial(() async {
        // 排队期间可能已关闭同步，或已有手动补推完成。
        if (!_automaticSyncEnabled) return;
        await _flushDueQueueInternal(
          trackerId: _autoFlushInterval == null ? BangumiTrackerProvider.trackerKey : null,
          automatic: true,
        );
      });
    } catch (error, stack) {
      if (!_disposed) {
        _diagnosticLog.logError(
          subsystem: DiagnosticSubsystem.tracker,
          code: 'TRACKER_AUTO_FLUSH_FAILED',
          message: '自动补推中断，保留待同步记录',
          error: error.runtimeType.toString(),
          stackTrace: stack,
          source: 'TrackerSyncCoordinator',
        );
      }
    } finally {
      _autoFlushPending = false;
      _scheduleAutoFlush();
    }
  }

  Future<void> _handleCompletionBatch(List<TrackerCompletion> events) async {
    _config = _configStore.readConfig();
    final discardOnly = !_automaticSyncEnabled;
    final configured = <ProgressTrackerProvider>[];
    if (discardOnly) {
      // 关闭自动同步后不发起请求，但不能让旧队列在恢复同步时推翻用户的新操作。
      final provider = _providers[BangumiTrackerProvider.trackerKey];
      if (_disposed || provider is! BangumiTrackerProvider || !_hasQueuedBangumiItems()) return;
      configured.add(provider);
    } else {
      for (final provider in _providers.values.toList()) {
        if (await _checkProviderConfigured(provider, retainOfflineIntent: true)) {
          configured.add(provider);
        }
      }
    }
    // 详情页逐集落盘并发送事件。关闭自动同步时不会等待凭据读取，也要先收齐本轮微任务。
    if ((discardOnly || events.length > 1) && identical(_openCompletions, events)) {
      await Future<void>.delayed(Duration.zero);
    }
    _sealCompletions(events);
    if (_disposed || configured.isEmpty) return;
    final removeObsolete = discardOnly || !_automaticSyncEnabled;
    if (removeObsolete) {
      final owner = _configStore.readQueueAccountId();
      if (owner == null ? !_hasToken : owner <= 0 || owner != _config.verifiedProfile?.id) return;
    }
    final nowMs = _clock().toUtc().millisecondsSinceEpoch;
    final items = prepareTrackerCompletions(
      databases: _databases,
      events: events,
      providers: configured,
      resolveSubject: _subjectResolver,
      nowMs: nowMs,
      pausedAtMs: TrackerSyncCoordinator.nonRetryableNextRetryAtMs,
      isPaused: isTrackerAuthInvalid,
      authError: (id) => _authMessageByTracker[id],
    );
    if (items.isEmpty) return;
    enqueueTrackerProgressBatch(_databases, items, discardOppositeOnly: removeObsolete);

    _pendingBangumiItems = _databases.userState.trackerSyncQueue.listDueForTracker(
      BangumiTrackerProvider.trackerKey,
      nowMs: TrackerSyncCoordinator.nonRetryableNextRetryAtMs,
      limit: -1,
    );
    _safeNotify();

    if (_autoFlushOnEvent && !removeObsolete) {
      await _flushDueQueueInternal(
        automatic: true,
        nowOverride: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
      );
    }
  }

  Future<int> _flushDueQueueInternal({
    String? trackerId,
    bool includeBackoffScheduled = false,
    bool automatic = false,
    DateTime? nowOverride,
  }) async {
    final nowMs = (nowOverride ?? _clock()).toUtc().millisecondsSinceEpoch;
    bool canContinue() => automatic ? _automaticSyncEnabled : !_disposed;
    final targetTrackers = trackerId != null ? <String>[trackerId] : _providers.keys.toList();

    var succeededCount = 0;
    for (final id in targetTrackers) {
      if (!canContinue()) break;
      final provider = _providers[id];
      if (provider == null) {
        continue;
      }

      if (isTrackerAuthInvalid(id)) {
        if (id == BangumiTrackerProvider.trackerKey) {
          _statusMessage = _authMessageByTracker[id] ?? 'Bangumi PAT 已失效，请先重新绑定后再补推';
          _safeNotify();
        }
        continue;
      }

      if (!await _checkProviderConfigured(provider, retainOfflineIntent: false)) {
        continue;
      }

      final queue = _databases.userState.trackerSyncQueue;
      // 手动补推处理点击时的完整快照，定时补推仍限制单轮工作量。
      final candidates = queue.listDueForTracker(
        id,
        nowMs: includeBackoffScheduled ? TrackerSyncCoordinator.nonRetryableNextRetryAtMs : nowMs,
        limit: includeBackoffScheduled ? -1 : 200,
      );
      final snapshotRevision = _databases.userState.engine.changeBus.revision;
      final batches = <List<TrackerSyncQueueItem>>[];
      final latest = <String, List<TrackerSyncQueueItem>>{};
      final payloads = <String, TrackerProgressPayload>{};
      for (final item in candidates) {
        if (includeBackoffScheduled
            ? !_canManuallyRetry(item)
            : item.nextRetryAtMs >= TrackerSyncCoordinator.nonRetryableNextRetryAtMs) {
          continue;
        }
        final decoded = decodeQueueMetadata(item.payloadJson);
        if (provider is BangumiTrackerProvider && (decoded == null || !validBangumiProgress(item, decoded))) {
          batches.add([item]);
          continue;
        }
        final meta = decoded ?? const <String, Object?>{};
        final completed = meta['completed'] is bool
            ? meta['completed'] as bool
            : item.targetStatus == BangumiEpisodeWatchStatus.watched.apiValue;
        payloads[item.queueKey] = TrackerProgressPayload(
          trackerId: item.trackerId,
          externalSubjectId: item.externalSubjectId,
          seasonNumber: item.seasonNumber,
          episodeNumber: item.episodeNumber,
          completed: completed,
          extraMetadata: meta,
        );
        // 同一作品发生正反状态切换时分批，确保写入顺序。
        final prev = latest[item.externalSubjectId];
        if (provider is BangumiTrackerProvider &&
            prev != null &&
            payloads[prev.first.queueKey]!.completed == completed) {
          prev.add(item);
        } else {
          batches.add(latest[item.externalSubjectId] = [item]);
        }
      }

      for (final batch in batches) {
        if (!canContinue()) break;
        final epoch = _tokenPresenceEpoch;
        final List<TrackerSyncResult?> results;
        try {
          results = provider is BangumiTrackerProvider
              ? await pushBangumiQueueBatch(
                  databases: _databases,
                  provider: provider,
                  items: batch,
                  payloads: payloads,
                  snapshotRevision: snapshotRevision,
                  canContinue: () =>
                      canContinue() &&
                      !_pendingCompletionEvents.any(
                        (event) =>
                            batch.any((item) => payloads[item.queueKey]?.extraMetadata['workId'] == event.workId.value),
                      ),
                  resolveSubject: _subjectResolver,
                )
              : [await provider.pushProgress(payloads[batch.single.queueKey]!)];
        } on BangumiPushInterrupted {
          break;
        } on BangumiLocalCredentialUnavailable catch (error, stack) {
          // 凭据可能在探测后变为不可读，当前条目保持原状。
          _recordLocalCredentialFailure(error, stack, epoch);
          break;
        }

        if (_disposed) return succeededCount;
        final succeeded = <String>[];
        final failed = <String, ({int retryCount, int nextRetryAtMs, String lastError})>{};
        var stopTracker = false;
        for (var index = 0; index < batch.length; index++) {
          final item = batch[index];
          final result = results[index];
          if (result == null ||
              (snapshotRevision != _databases.userState.engine.changeBus.revision && !queue.isCurrent(item))) {
            continue;
          }
          if (result.success) {
            succeeded.add(item.queueKey);
            continue;
          }

          final safeError = _sanitizeError(result.errorMessage ?? '推送追番进度失败');
          final nextRetryCount = item.retryCount + 1;

          final authFailed = provider is BangumiTrackerProvider
              ? BangumiTrackerProvider.isAuthFailure(result)
              : TrackerSyncCoordinator._looksLikeAuthFailure(safeError);
          if (!result.retryable && authFailed) {
            _authInvalidByTracker[id] = true;
            _authMessageByTracker[id] = safeError;
            if (id == BangumiTrackerProvider.trackerKey) {
              _configStore.writeAuthState(authInvalid: true, authError: safeError, updatedAtMs: nowMs);
            }
            failed[item.queueKey] = (
              retryCount: nextRetryCount,
              nextRetryAtMs: TrackerSyncCoordinator.nonRetryableNextRetryAtMs,
              lastError: safeError,
            );
            _statusMessage = safeError;
            _diagnosticLog.logEvent(
              subsystem: DiagnosticSubsystem.tracker,
              code: 'TRACKER_QUEUE_PAUSED_AUTH',
              message: '检测到鉴权失效，已暂停追番队列自动重试',
              severity: DiagnosticSeverity.warn,
              source: 'TrackerSyncCoordinator',
              context: <String, Object?>{'trackerId': id, 'queueKey': item.queueKey},
            );
            stopTracker = true;
            break;
          }

          final delayIndex = math.min(item.retryCount, TrackerSyncCoordinator.backoffDelaySeconds.length - 1);
          failed[item.queueKey] = (
            retryCount: nextRetryCount,
            nextRetryAtMs: !result.retryable || nextRetryCount >= TrackerSyncCoordinator.maxRetryAttempts
                ? TrackerSyncCoordinator.nonRetryableNextRetryAtMs
                : nowMs + TrackerSyncCoordinator.backoffDelaySeconds[delayIndex] * 1000,
            lastError: safeError,
          );
          _statusMessage = safeError;
        }
        queue.applyFlushResults(succeeded: succeeded, failed: failed);
        succeededCount += succeeded.length;
        if (stopTracker) break;
      }
    }
    if (_disposed) return succeededCount;
    _pendingBangumiItems = _databases.userState.trackerSyncQueue.listDueForTracker(
      BangumiTrackerProvider.trackerKey,
      nowMs: TrackerSyncCoordinator.nonRetryableNextRetryAtMs,
      limit: -1,
    );
    if (succeededCount > 0 && _authInvalidByTracker[BangumiTrackerProvider.trackerKey] != true) {
      _statusMessage = '已成功补推 $succeededCount 条追番进度';
    }
    _safeNotify();
    return succeededCount;
  }

  Map<String, List<TrackerSyncQueueItem>> _pendingUnwatchedBySubject() {
    final result = <String, List<TrackerSyncQueueItem>>{};
    for (final item in _databases.userState.trackerSyncQueue.listDueForTracker(
      BangumiTrackerProvider.trackerKey,
      nowMs: TrackerSyncCoordinator.nonRetryableNextRetryAtMs,
      limit: -1,
    )) {
      if (item.targetStatus == BangumiEpisodeWatchStatus.unwatched.apiValue) {
        (result[item.externalSubjectId] ??= []).add(item);
      }
    }
    return result;
  }
}
