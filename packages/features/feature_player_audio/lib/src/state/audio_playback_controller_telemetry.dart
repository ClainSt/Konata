part of 'audio_playback_controller.dart';

extension _AudioPlaybackControllerTelemetry on AudioPlaybackController {
  /// 仅在切歌、列表更新、曲目标签/时长补齐或初始装配（低频）时通知可选 `LyricDisplayPort` 拉取歌词与预取队列。
  void _syncLyricsForActiveTrack({bool includePrefetch = true}) {
    final lyricPort = _lyricPort;
    if (lyricPort == null) return;

    final snap = _snapshotNotifier.value;
    final item = snap.currentItem;
    if (item == null) {
      _lastSyncedLyricSignature = null;
      lyricPort.clearActive();
      return;
    }

    final resolvedDur = currentTrackDurationSeconds > 0
        ? currentTrackDurationSeconds
        : item.durationSeconds;
    final signature = (
      item.itemId,
      item.title,
      item.artist,
      item.album,
      resolvedDur > 0 ? resolvedDur.round() : 0,
      item.embeddedLrcText,
    );
    if (_lastSyncedLyricSignature != signature) {
      _lastSyncedLyricSignature = signature;
      unawaited(
        lyricPort.resolveForTrack(
          item.toLyricTrackQuery(resolvedDurationSeconds: resolvedDur),
        ),
      );
    }

    if (!includePrefetch) return;
    final upcoming = <LyricTrackQuery>[];
    if (snap.playOrder.isNotEmpty) {
      final startPos = snap.playOrderPos >= 0 ? snap.playOrderPos : 0;
      for (var step = 1; step <= 3; step++) {
        final nextPos = startPos + step;
        if (nextPos >= snap.playOrder.length) break;
        final candidate = snap.queue[snap.playOrder[nextPos]];
        if (candidate.isUnexpandedCueManifest) continue;
        upcoming.add(candidate.toLyricTrackQuery());
      }
    }
    if (upcoming.isNotEmpty) {
      unawaited(lyricPort.prefetchQueue(upcoming));
    }
  }

  /// 停播或清空会话时通知可选歌词端口清理活动上下文。
  void _clearLyrics() {
    _lastSyncedLyricSignature = null;
    _lyricPort?.clearActive();
  }

  /// 合并文件头或原生解复用器探测到的真实曲目标签与时长，若歌词检索身份要素改善则低频补发一次解析。
  void _mergeEnrichedTrackMetadata({
    required AudioQueueItem targetItem,
    String? title,
    String? artist,
    String? album,
    double? durationSeconds,
    String? extractedLyricsText,
    AudioCoverSource? cover,
    String? coverCacheKey,
  }) {
    final snap = _snapshotNotifier.value;
    final current = snap.currentItem;
    if (current == null || current.itemId != targetItem.itemId) return;

    final rawArtist = (artist ?? '').trim();
    final nextArtist = current.artist.trim().isEmpty && rawArtist.isNotEmpty
        ? rawArtist
        : current.artist;

    final rawAlbum = (album ?? '').trim();
    final nextAlbum = !current.isCueTrack && rawAlbum.isNotEmpty
        ? rawAlbum
        : current.album;

    final rawTitle = (title ?? '').trim();
    var nextTitle = current.title;
    if (!current.isCueTrack && rawTitle.isNotEmpty) {
      final lowerCurrent = current.title.trim().toLowerCase();
      final lowerArtist = nextArtist.trim().toLowerCase();
      final hasArtistPrefix =
          lowerArtist.isNotEmpty &&
          (lowerCurrent.startsWith('$lowerArtist - ') ||
              lowerCurrent.startsWith('$lowerArtist-') ||
              lowerCurrent.startsWith('$lowerArtist — ') ||
              lowerCurrent.startsWith('[$lowerArtist] '));
      if (current.title.trim().isEmpty ||
          AudioPlaybackQueueBuilder.isGenericTrackStem(current.title) ||
          hasArtistPrefix) {
        nextTitle = rawTitle;
      }
    }

    final nextDuration =
        (!current.isCueTrack &&
            current.durationSeconds <= 0 &&
            durationSeconds != null &&
            durationSeconds.isFinite &&
            durationSeconds > 0)
        ? durationSeconds
        : current.durationSeconds;

    final trimmedLyrics = extractedLyricsText?.trim();
    final hasNewLyrics =
        trimmedLyrics != null &&
        trimmedLyrics.isNotEmpty &&
        extractedLyricsText != current.embeddedLrcText;

    final metadataImproved =
        nextTitle != current.title ||
        nextArtist != current.artist ||
        nextAlbum != current.album ||
        nextDuration != current.durationSeconds ||
        hasNewLyrics;

    var nextQueue = snap.queue;
    if (metadataImproved) {
      final updatedItem = current.copyWith(
        title: nextTitle,
        artist: nextArtist,
        album: nextAlbum,
        durationSeconds: nextDuration,
        embeddedLrcText: hasNewLyrics ? extractedLyricsText : null,
      );
      nextQueue = (snap.queue as _PublishedAudioQueue).withMetadata(
        snap.currentIndex,
        updatedItem,
      );
      if (nextDuration > 0 && currentTrackDurationSeconds <= 0) {
        _applyLogicalTrackDuration(updatedItem);
      }
    }

    if (metadataImproved || cover != null || coverCacheKey != null) {
      _updateSnapshot(
        snap.copyWith(
          queue: nextQueue,
          cover: cover ?? snap.cover,
          coverVariantTag: coverCacheKey ?? snap.coverVariantTag,
        ),
      );
      _syncAndroidMediaSession();
    }

    if (metadataImproved) {
      _syncLyricsForActiveTrack(includePrefetch: false);
    }
  }

  /// 异步解析封面字节并提取内嵌或同目录 `.lrc` 文本；若探测到新歌词则补发一次低频同步。
  void _scheduleAuxiliaryLoad(AudioQueueItem item) {
    final token = _engine.acquireTaskToken(PlaybackTaskDomain.artworkColor);
    unawaited(
      _assets
          .resolveTrackAuxiliary(
            item: item,
            physicalSession: (_cueHeaderOwner, _engine.physicalMediaEpoch),
            gatewayFactory: _gatewayFactory,
            photosStorage: _photosStorage,
            artworkCacheStore: _artworkCacheStore,
            probeLyrics: true,
          )
          .then((resolved) {
            if (_disposed || !_engine.isTaskAlive(token)) return;
            _mergeEnrichedTrackMetadata(
              targetItem: item,
              title: resolved.metadataTitle,
              artist: resolved.metadataArtist,
              album: resolved.metadataAlbum,
              durationSeconds: resolved.metadataDurationSeconds,
              extractedLyricsText: resolved.extractedLyricsText,
              cover: resolved.cover,
              coverCacheKey: resolved.coverCacheKey ?? item.itemId,
            );
          })
          .catchError((Object error, StackTrace stackTrace) {
            _recordError(
              code: 'AUDIO_AUXILIARY_LOAD_FAIL',
              message: '音轨辅助封面或内嵌歌词读取失败',
              error: error,
              stackTrace: stackTrace,
            );
          }),
    );
  }

  /// 低频持久化音频播放历史至 `playback_records`，严格以 `cd::` 隔离视频续播列表。
  Future<void> _persistPlaybackHistory({
    required bool force,
    bool markCompleted = false,
  }) async {
    final dao = _playbackRecordDao;
    final snap = _snapshotNotifier.value;
    final item = snap.currentItem;
    if (dao == null || item == null) return;
    if (_binding?.accepts(item) == false) return;
    // 地址准备期间还没有新曲进度，物理曲终后也只接受该次明确的完播记录。
    if (!markCompleted && !_hasCurrentAudioFile) return;

    final posSec = currentTrackPositionSeconds.floor().clamp(0, 864000);
    final durSec = currentTrackDurationSeconds.floor().clamp(0, 864000);
    if (!force && posSec < 2) return;

    final now = DateTime.now().toUtc();
    _lastHistoryPersistAt = DateTime.now();
    final nowMs = now.millisecondsSinceEpoch;
    final completed =
        markCompleted ||
        PlaybackRecordHelper.computeCompleted(
          positionSeconds: posSec,
          durationSeconds: durSec,
          isAudio: true,
        );

    final recordId =
        '${PlaybackRecordHelper.audioEpisodePrefix}${item.workId.value}::${item.itemId}';
    // 隐藏和暂停可能连续到达。曲目没有推进时不能重新创建用户刚清除的历史。
    final saved = (recordId, posSec, durSec, completed);
    if (_lastSavedHistory == saved) return;
    final episodeId = EpisodeId(
      '${PlaybackRecordHelper.audioEpisodePrefix}${item.itemId}',
    );

    try {
      final existing = dao.findLatestByEpisode(episodeId, workId: item.workId);
      dao.upsert(
        PlaybackRecordEntity(
          id:
              existing?.id ??
              dao.availableRecordId(
                recordId,
                workId: item.workId,
                episodeId: episodeId,
              ),
          canonicalKey: existing?.canonicalKey,
          workId: item.workId,
          episodeId: episodeId,
          variantId: item.entryVariantId,
          playedAtMs: nowMs,
          seasonNumber: 1,
          episodeNumber: item.cueTrackIndex ?? (snap.currentIndex + 1),
          episodeTitle: item.title,
          sourceKind: item.source.kind,
          positionSeconds: posSec,
          durationSeconds: durSec,
          isCompleted: completed,
          updatedAtMs: nowMs,
        ),
      );
      _lastSavedHistory = saved;
    } catch (error, stackTrace) {
      _recordError(
        code: 'AUDIO_HISTORY_UPSERT_FAIL',
        message: '写入音频播放历史失败',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _bindAndroidMediaSessionCallbacks() {
    final mediaSession = _androidMediaSessionPort;
    if (mediaSession == null) return;
    mediaSession.bindCallbacks(
      onPlay: () => unawaited(setPlaying(true)),
      onPause: () => unawaited(setPlaying(false)),
      onTogglePlayPause: () => unawaited(togglePlayPause()),
      onPrevious: () => unawaited(previous()),
      onNext: () => unawaited(next(manual: true)),
      onSeekToSeconds: (sec) => unawaited(seekRelativeTrackSeconds(sec)),
      onStop: () => unawaited(stopAndClose()),
    );
  }

  void _syncAndroidMediaSession({bool forcePosition = false}) {
    final mediaSession = _androidMediaSessionPort;
    final snap = _snapshotNotifier.value;
    final item = snap.currentItem;
    if (mediaSession == null || item == null) return;

    _lastMediaSessionSyncAt = DateTime.now();
    final cover = snap.cover;
    final coverBytes = cover is MemoryAudioCover ? cover.bytes : null;
    unawaited(
      mediaSession.syncSession(
        trackId: item.itemId,
        title: item.title,
        artist: item.artist.isNotEmpty ? item.artist : item.album,
        album: item.album,
        durationSeconds: currentTrackDurationSeconds,
        positionSeconds: currentTrackPositionSeconds,
        isPlaying: _playingNotifier.value,
        coverKey: coverBytes == null || coverBytes.isEmpty
            ? ''
            : snap.coverVariantTag ?? item.itemId,
        coverBytes: coverBytes,
        forcePositionSync: forcePosition,
      ),
    );
  }

  void _recordLog({
    required String code,
    required String message,
    DiagnosticSeverity severity = DiagnosticSeverity.info,
  }) {
    _logPort?.logEvent(
      subsystem: DiagnosticSubsystem.audio,
      code: code,
      message: message,
      severity: severity,
      source: 'feature_player_audio',
    );
  }

  void _recordError({
    required String code,
    required String message,
    required Object error,
    StackTrace? stackTrace,
  }) {
    _logPort?.logError(
      subsystem: DiagnosticSubsystem.audio,
      code: code,
      message: message,
      error: error,
      stackTrace: stackTrace,
      source: 'feature_player_audio',
    );
  }
}
