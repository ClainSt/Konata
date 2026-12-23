part of 'lyrics_resolver.dart';

extension _LyricsResolverCache on LyricsResolver {
  void _logWarn(String code, String message, {Object? error, StackTrace? stackTrace}) {
    logPort?.logEvent(
      subsystem: DiagnosticSubsystem.audio,
      code: code,
      message: message,
      severity: DiagnosticSeverity.warn,
      source: 'LyricsResolver',
      error: error,
      stackTrace: stackTrace,
    );
  }

  void _rememberCandidates(String trackKey, List<ScoredLyricCandidate> candidates) {
    _candidatesByTrackKey.remove(trackKey);
    _candidatesByTrackKey[trackKey] = List<ScoredLyricCandidate>.unmodifiable(candidates);
    while (_candidatesByTrackKey.length > LyricsResolver._maxCandidateCacheTracks) {
      _candidatesByTrackKey.remove(_candidatesByTrackKey.keys.first);
    }
  }

  Future<LyricCacheEntry?> _safeFindByTrackKey(String trackKey) async {
    final repo = cacheRepository;
    if (repo == null) return null;
    try {
      return await repo.findByTrackKey(trackKey);
    } on Object catch (e) {
      _logWarn('LYRIC_READ_TRACK', '读取单曲缓存降级忽略', error: e);
      return null;
    }
  }

  Future<LyricCacheEntry?> _readCache(
    String trackKey,
    String? songKey, {
    required LyricCacheEntry? existingByTrack,
  }) async {
    final repo = cacheRepository;
    if (repo == null) return null;
    try {
      final byTrack = existingByTrack;
      if (byTrack != null) {
        // 用户手动选定或编辑锁定条目永不因引擎版本更新失效。
        if (byTrack.userEdited && byTrack.status == LyricCacheStatus.found) {
          return byTrack;
        }
        if (byTrack.engineVersion == LyricLookupConfig.engineVersion && (byTrack.songKey ?? '') == (songKey ?? '')) {
          if (byTrack.status == LyricCacheStatus.found) return byTrack;
          final age = _now().difference(byTrack.updatedAt);
          if (age < LyricLookupConfig.notFoundRetryAfter) return byTrack;
        }
      }
      if (songKey == null) return null;
      final bySong = await repo.findFoundBySongKey(songKey);
      if (bySong == null || bySong.userEdited || bySong.engineVersion != LyricLookupConfig.engineVersion) {
        return null;
      }
      final preservedOffset = byTrack?.userOffsetLocked == true ? byTrack!.offsetMillis : 0;
      final preservedLock = byTrack?.userOffsetLocked ?? false;
      await repo.save(
        LyricCacheEntry(
          trackKey: trackKey,
          songKey: songKey,
          status: LyricCacheStatus.found,
          source: bySong.source,
          sourceId: bySong.sourceId,
          lrcContent: bySong.lrcContent,
          score: bySong.score,
          engineVersion: LyricLookupConfig.engineVersion,
          updatedAt: _now(),
          offsetMillis: preservedOffset,
          userOffsetLocked: preservedLock,
          userEdited: false,
        ),
      );
      return bySong.copyWith(offsetMillis: preservedOffset, userOffsetLocked: preservedLock, userEdited: false);
    } on Object catch (e) {
      _logWarn('LYRIC_READ_CACHE', '歌词缓存读取降级忽略', error: e);
      return null;
    }
  }

  Future<void> _persistSettlement(
    LyricResolveRequest request,
    LyricSearchQuery resolvedQuery,
    LyricRaceSettlement settlement, {
    bool allowOverwriteUserEdited = false,
    bool Function()? stillCurrent,
  }) async {
    final repo = cacheRepository;
    if (repo == null) return;
    final existing = await _safeFindByTrackKey(request.trackKey);
    if (stillCurrent != null && !stillCurrent()) return;
    // 严格保护用户手动选定与编辑：自动检索与后台预取绝不覆盖已锁定条目。
    if (!allowOverwriteUserEdited && existing != null && existing.userEdited) {
      return;
    }
    final preservedOffset = existing?.userOffsetLocked == true ? existing!.offsetMillis : 0;
    final preservedLock = existing?.userOffsetLocked ?? false;

    final best = settlement.best;
    final LyricCacheEntry entry;
    if (best != null) {
      if (LyricsResolver._buildOutcome(best.candidate.lrcContent, best.candidate.source) == null) {
        return;
      }
      entry = LyricCacheEntry(
        trackKey: request.trackKey,
        songKey: resolvedQuery.songKey,
        status: LyricCacheStatus.found,
        source: best.candidate.source,
        sourceId: best.candidate.sourceId,
        lrcContent: best.candidate.lrcContent,
        score: best.score,
        engineVersion: LyricLookupConfig.engineVersion,
        updatedAt: _now(),
        offsetMillis: preservedOffset,
        userOffsetLocked: preservedLock,
        userEdited: false,
      );
    } else if (settlement.isConfirmedNotFound &&
        resolvedQuery.durationSeconds != null &&
        resolvedQuery.durationSeconds! > 0) {
      entry = LyricCacheEntry(
        trackKey: request.trackKey,
        songKey: resolvedQuery.songKey,
        status: LyricCacheStatus.notFound,
        engineVersion: LyricLookupConfig.engineVersion,
        updatedAt: _now(),
        offsetMillis: preservedOffset,
        userOffsetLocked: preservedLock,
        userEdited: false,
      );
    } else {
      return;
    }
    try {
      await repo.save(entry);
    } on Object catch (e) {
      _logWarn('LYRIC_WRITE_CACHE', '歌词缓存写入降级忽略', error: e);
    }
  }
}
