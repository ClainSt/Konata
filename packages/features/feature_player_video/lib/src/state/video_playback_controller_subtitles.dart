part of 'video_playback_controller.dart';

/// 每次处理独立保存授权目标和字库，防止快速切换模式时旧请求覆盖新轨道。
final class _CloudSubtitleRequest {
  _CloudSubtitleRequest(this.media, this.endpoint, this.automatic);
  final bool automatic;

  final _WatchMedia media;
  final Uri endpoint;
  String? fontsDir;
  String? failure;
}

/// 视频控制器内存字幕引擎、音轨选择、着色器热更新与原画截图扩展。
extension VideoPlaybackControllerSubtitles on VideoPlaybackController {
  /// 计算底部播控胶囊显隐对应的常规字幕上抬百分比（隐藏或无效视口返回 `0.0`）。
  static double computeSubtitleHudLiftPercent({
    required bool hudVisible,
    required double bottomCapsuleOccupiedHeight,
    required double viewportHeight,
  }) {
    if (!hudVisible ||
        !bottomCapsuleOccupiedHeight.isFinite ||
        !viewportHeight.isFinite ||
        bottomCapsuleOccupiedHeight <= 0 ||
        viewportHeight <= 0) {
      return 0.0;
    }
    return ((bottomCapsuleOccupiedHeight / viewportHeight) * 100.0).clamp(0.0, 45.0).toDouble();
  }

  /// 按底部播控胶囊真实占高同步 `libmpv` 字幕垂直上抬比例，隐藏瞬间立即归零复原。
  ///
  /// 保真模式全程使用等倍率，仅移动常规字幕，保留 ASS 显式定位。
  double updateHudSubtitleLift({
    required bool hudVisible,
    required double bottomCapsuleOccupiedHeight,
    required double viewportHeight,
  }) {
    if (_disposed) return 0.0;
    final targetPercent = _closing
        ? 0.0
        : computeSubtitleHudLiftPercent(
            hudVisible: hudVisible,
            bottomCapsuleOccupiedHeight: bottomCapsuleOccupiedHeight,
            viewportHeight: viewportHeight,
          );
    final changed =
        (_currentSubtitleHudLiftPercent - targetPercent).abs() >= 0.05 ||
        (targetPercent == 0.0 && _currentSubtitleHudLiftPercent != 0.0);
    if (changed) {
      _currentSubtitleHudLiftPercent = targetPercent;
      _session?.setSubtitleHudLiftPercent(targetPercent);
    }
    return _currentSubtitleHudLiftPercent;
  }

  SubtitleMemoryEngine _ensureSubtitleMemoryEngine() {
    return _subtitleMemoryEngine ??= SubtitleMemoryEngine(
      clientSupplier: () => _session?.activeClient,
      playbackEngine: env.playbackEngine,
      legacyCodePageDecoder: env.legacyCodePageDecoder,
      cloudSubsetTransform: _tryCloudSubsetAssContent,
      onAssContentPrepared: _ingestAssEmbeddedFontsIfPresent,
      onTrackStateChanged: () => _session?.refreshMetadata(),
    );
  }

  bool _cloudSubtitleAuthorized(Uri uri) {
    return env.preferencesStore.read().configuredSubsetEndpoint == uri &&
        env.cloudSubsetCoordinator?.cloudClient.authorizationStore.isAuthorized(uri) == true;
  }

  Future<Uri?> _resolveAuthorizedCloudSubsetEndpoint() async {
    final coordinator = env.cloudSubsetCoordinator;
    final uri = env.preferencesStore.read().configuredSubsetEndpoint;
    if (uri == null || coordinator == null) return null;
    await coordinator.cloudClient.authorizationStore.ensureHydrated();
    return _cloudSubtitleAuthorized(uri) ? uri : null;
  }

  void _cancelCloudSubtitleRequest() {
    _pendingAutoTrackId = null;
    final request = _pendingCloudSubtitle;
    if (request == null) return;
    _pendingCloudSubtitle = null;
    if (env.playbackEngine.physicalMediaEpoch == request.media.physicalEpoch) {
      _subtitleMemoryEngine?.invalidatePendingIntents();
      env.cloudSubsetCoordinator?.cancelAllCloudSubsetTasks();
    }
    if (!_disposed && !_closing) _setState(_state.copyWith(isApplyingCloudSubset: false));
  }

  Future<String?> _tryCloudSubsetAssContent(String originalAssContent) async {
    final request = _pendingCloudSubtitle;
    if (request == null) return null;
    final endpointUri = request.endpoint;
    final coordinator = env.cloudSubsetCoordinator;
    if (coordinator == null || !_cloudSubtitleAuthorized(endpointUri) || !_matchesWatchMedia(request.media)) {
      return null;
    }
    try {
      final result = await coordinator.runCloudSubset(
        endpointUri: endpointUri,
        originalAssContent: originalAssContent,
        automatic: request.automatic,
      );
      if (result.verification.verifiedEmbeddedFontCount == 0) return null;
      PlaybackLogHelper.record(
        env.diagnosticLog,
        'mpv-cloud-subset',
        '云端字体子集化命中 ${result.origin.key}（缓存复用=${result.fromLocalCache}）',
      );
      if (!_cloudSubtitleAuthorized(endpointUri) ||
          _pendingCloudSubtitle != request ||
          !_matchesWatchMedia(request.media)) {
        return null;
      }
      return result.subsettedAssContent;
    } on CloudSubsetCancelledException {
      return null;
    } on Object catch (error) {
      if (error is CloudSubsetSemanticRejectedException && error.reason == SubtitleContentProcessor.missingGlyphs) {
        rethrow;
      }
      request.failure = switch (error) {
        TimeoutException() => '子集化服务响应超时，已保留当前字幕',
        SocketException() || HttpException() => '子集化服务暂时不可用，已保留当前字幕',
        CloudSubsetSemanticRejectedException() => '服务返回的字幕或字库未通过校验，已保留当前字幕',
        _ => null,
      };
      PlaybackLogHelper.record(env.diagnosticLog, 'mpv-cloud-subset', '云端字体子集化失败，保留当前轨道：$error');
      return null;
    }
  }

  CloudSubsetTrackMemory? _subsetTracks({bool create = false}) {
    final media = _watchMedia;
    if (media == null || !_matchesWatchMedia(media)) return null;
    return env.cloudSubsetCoordinator?.tracksFor(media.episodeId, media.variantId, create: create);
  }

  Future<CachedSubtitleVariant?> _readCachedSubtitle(String path, String text) async {
    final media = _watchMedia;
    final tracks = _subsetTracks();
    final client = env.cloudSubsetCoordinator?.cloudClient;
    if (media == null || tracks == null || client == null || !tracks.contains(path)) return null;
    final uri = await _resolveAuthorizedCloudSubsetEndpoint();
    if (uri == null || !_matchesWatchMedia(media)) return null;
    bool valid() => _matchesWatchMedia(media) && _cloudSubtitleAuthorized(uri);

    final cached = await client.readCachedSubset(endpointUri: uri, originalAssContent: text);
    if (cached == null || cached.verification.verifiedEmbeddedFontCount == 0 || !valid()) return null;
    final content = cached.subsettedAssContent;
    final dir = await _extractAssFonts(content);
    if (!valid() || dir == null) return null;
    _subsetEndpoints[p.normalize(path)] = uri;
    return (content: content, fontsDir: dir, selected: tracks.selected(path), isValid: valid);
  }

  Future<String?> _extractAssFonts(String assContent) async {
    try {
      final pool =
          env.fontPoolManager ?? (_ownedFontPoolManager ??= SubtitleFontPoolManager(storageRoot: env.storageRoot));
      final resolved = await pool.ingestAssEmbeddedFonts(assContent);
      if (resolved != null && !_disposed && !_closing) {
        PlaybackLogHelper.record(
          env.diagnosticLog,
          'mpv-fonts',
          '字幕内嵌字库入池成功（${resolved.fontCount} 个字体，复用=${resolved.reusedFromLease}）',
        );
        return resolved.directoryPath;
      }
    } on Object catch (error) {
      PlaybackLogHelper.record(env.diagnosticLog, 'mpv-fonts', '提取内嵌字库忽略：$error');
    }
    return null;
  }

  Future<void> _ingestAssEmbeddedFontsIfPresent(String assContent) async {
    final media = _watchMedia;
    final request = _pendingCloudSubtitle;
    final engine = _subtitleMemoryEngine;
    final intent = engine?.latestIntentVersion;
    final dir = await _extractAssFonts(assContent);
    if (media == null ||
        !_matchesWatchMedia(media) ||
        engine == null ||
        engine != _subtitleMemoryEngine ||
        engine.latestIntentVersion != intent ||
        _pendingCloudSubtitle != request) {
      return;
    }
    if (request != null) {
      if (dir == null) throw StateError('子集字库未能写入本地字体池');
      request.fontsDir = dir;
    } else if (dir != null) {
      _session?.applySubFontsDir(dir, isCloudSubsetOverride: false);
    }
  }

  // 同一回调也负责选轨失败后的回滚，旧轨必须使用自己的字库。
  void _bindSubtitleFonts(int? trackId, {String? newFontsDir}) {
    final engine = _subtitleMemoryEngine;
    final session = _session;
    if (trackId == null || engine == null || !engine.isCloudSubsetTrackId(trackId)) {
      session?.restoreBaselineSubFontsDir();
      return;
    }
    final dir = engine.lookupCloudSubsetFontsDirForTrackId(trackId) ?? newFontsDir;
    if (dir == null || session == null) throw StateError('子集轨缺少对应的字库目录');
    session.applySubFontsDir(dir, isCloudSubsetOverride: true);
    if (session.activeSubFontsDir != dir) throw StateError('播放器未能切换子集字库目录');
    engine.registerCloudSubsetFontsDir(trackId, dir);
  }

  Map<int, String> _readMountedSubtitleSourcePaths() =>
      _subtitleMemoryEngine?.mountedSourcePathsSnapshot ?? const <int, String>{};

  Set<int> _readMountedCloudSubsetTrackIds() => _subtitleMemoryEngine?.cloudSubsetTrackIdsSnapshot ?? const <int>{};

  Future<void> _mountDiscoveredExternalTextSubtitles(
    List<String> textSubtitlePaths,
    CrossEpisodeTrackMemory trackMemory,
    TrackPreferences trackPreferences,
  ) async {
    if (_disposed || _closing || textSubtitlePaths.isEmpty) return;
    final engine = _ensureSubtitleMemoryEngine();
    final media = _watchMedia;
    final tracks = _subsetTracks();
    final res = await engine.mountDiscoveredExternalSubtitles(
      textSubtitlePaths: textSubtitlePaths,
      trackMemory: trackMemory,
      trackPreferences: trackPreferences,
      readCachedSubset: tracks == null ? null : _readCachedSubtitle,
      cachedSubsetMode: tracks?.modeFor,
      applyCachedFonts: (dir) => _session?.applySubFontsDir(dir, isCloudSubsetOverride: true),
    );
    if (media == null || !_matchesWatchMedia(media) || !res.applied || res.staleAborted) return;
    _setState(
      _state.copyWith(
        activeSubtitleSubsetState: res.primarySubsetState,
        clearActiveSubtitleSubsetState: res.primarySubsetState == null,
      ),
    );
    _queueAutoSubset(res.primaryTrackId);
  }

  void _queueAutoSubset(int? trackId) {
    if (!env.preferencesStore.read().autoCloudSubset || _state.isApplyingCloudSubset) return;
    _pendingAutoTrackId = trackId;
    _tryAutoSubset();
  }

  // MPV 的选中快照可能晚于挂载完成。只消费指定轨道一次，切集或手动操作时清除。
  void _tryAutoSubset() {
    final id = _pendingAutoTrackId;
    if (id == null) return;
    final source = _state.subtitles.where((s) => s.selected && s.mpvTrackId == id).firstOrNull;
    if (source == null) return;
    _pendingAutoTrackId = null;
    final prefs = env.preferencesStore.read();
    if (!prefs.autoCloudSubset ||
        !prefs.enableCloudSubset ||
        _state.isApplyingCloudSubset ||
        _pendingLocalOpenCc != null ||
        !source.isExternal ||
        source.isCloudSubset) {
      return;
    }
    final path = _subtitleMemoryEngine?.lookupSourcePathForTrackId(id) ?? source.externalPath;
    if (path == null || path.startsWith('memory://') || p.extension(path).toLowerCase() != '.ass') return;
    final tracks = _subsetTracks();
    // 手动切回原轨时尊重用户选择；曾选中的子集缓存失效则按当前正文重新处理。
    if (tracks != null && tracks.contains(path) && !tracks.selected(path)) return;
    unawaited(_applyCloudSubtitle(source, path, _state.subtitleOpenCcMode, automatic: true));
  }

  /// 切换主字幕轨道或关闭主字幕显示。
  Future<void> selectSubtitleChoice(SubtitleChoice? choice) async {
    if (_disposed || _closing) return;
    _cancelCloudSubtitleRequest();
    final engine = _ensureSubtitleMemoryEngine();

    if (choice == null) {
      final res = await engine.applyIntent(
        AuthoritativeSubtitleIntent.disable(
          beforeSelectPrimary: (_) {
            _session?.restoreBaselineSubFontsDir();
          },
        ),
      );
      if (_disposed || _closing || !res.applied || res.staleAborted) return;
      _subsetTracks()?.select(null);
      _setState(
        _state.copyWith(
          trackMemory: CrossEpisodeTrackMemory(
            audioLang: _state.trackMemory.audioLang,
            audioTitle: _state.trackMemory.audioTitle,
            audioCodec: _state.trackMemory.audioCodec,
            audioExternal: _state.trackMemory.audioExternal,
            subtitleDisabled: true,
          ),
          subtitleOpenCcMode: SubtitleOpenCcMode.none,
          clearActiveSubtitleSubsetState: true,
        ),
      );
      return;
    }

    final memoryTarget = choice.mpvTrackId != null
        ? SubtitleSlotRequest.existingTrack(choice.mpvTrackId!, displayTitle: choice.title)
        : (choice.externalPath != null
              ? SubtitleSlotRequest.memory(
                  localFilePath: choice.externalPath,
                  fileName: p.basename(choice.externalPath!),
                  displayTitle: choice.title,
                )
              : null);
    if (memoryTarget == null) return;

    final nextMemory = CrossEpisodeTrackMemory(
      audioLang: _state.trackMemory.audioLang,
      audioTitle: _state.trackMemory.audioTitle,
      audioCodec: _state.trackMemory.audioCodec,
      audioExternal: _state.trackMemory.audioExternal,
      subtitleDisabled: false,
      subLang: choice.language.trim().toLowerCase(),
      subTitle: choice.title.trim(),
      subCodec: choice.codec.trim().toLowerCase(),
      subExternal: choice.isExternal,
    );
    final res = await engine.applyIntent(
      AuthoritativeSubtitleIntent(primary: memoryTarget, beforeSelectPrimary: _bindSubtitleFonts),
    );
    if (_disposed || _closing || !res.applied || res.staleAborted) return;
    final trackId = res.primaryTrackId;
    final path = trackId != null && engine.isCloudSubsetTrackId(trackId)
        ? engine.lookupSourcePathForTrackId(trackId)
        : null;
    _subsetTracks()?.select(path, mode: _state.subtitleOpenCcMode);
    _setState(
      _state.copyWith(
        trackMemory: nextMemory,
        activeSubtitleSubsetState: res.primarySubsetState,
        clearActiveSubtitleSubsetState: res.primarySubsetState == null,
      ),
    );
    if (choice.isExternal && !choice.isCloudSubset && !choice.selected) _queueAutoSubset(trackId);
  }

  /// 切换当前主字幕的内存即时繁简转换模式。
  Future<void> setSubtitleOpenCcMode(SubtitleOpenCcMode mode) async {
    if (_disposed || _closing) return;
    _cancelCloudSubtitleRequest();
    final currentPrimary = _state.subtitles.cast<SubtitleChoice?>().firstWhere(
      (s) => s?.selected ?? false,
      orElse: () => null,
    );
    if (currentPrimary == null) {
      _setState(_state.copyWith(subtitleOpenCcMode: mode));
      return;
    }

    final trackId = currentPrimary.mpvTrackId;
    final rawSourcePath =
        (trackId != null ? _ensureSubtitleMemoryEngine().lookupSourcePathForTrackId(trackId) : null) ??
        currentPrimary.externalPath;
    if (rawSourcePath == null || rawSourcePath.trim().isEmpty) {
      showTransientNotice('仅外挂文本字幕支持即时繁简转换');
      return;
    }

    final engine = _ensureSubtitleMemoryEngine();
    if (currentPrimary.isCloudSubset) {
      if (mode == _state.subtitleOpenCcMode) return;
      await _applyCloudSubtitle(currentPrimary, rawSourcePath, mode);
      return;
    }
    final pending = _pendingLocalOpenCc = engine.applyIntent(
      AuthoritativeSubtitleIntent(
        primary: SubtitleSlotRequest.memory(
          localFilePath: rawSourcePath,
          fileName: p.basename(rawSourcePath),
          displayTitle: currentPrimary.title,
          openCcMode: mode,
        ),
        beforeSelectPrimary: _bindSubtitleFonts,
      ),
    );
    final res = await pending;
    if (_pendingLocalOpenCc != pending) return;
    _pendingLocalOpenCc = null;
    if (_disposed || _closing || res.staleAborted) return;
    if (!res.applied) {
      _showSubtitleFailure(res);
      return;
    }
    _subsetTracks()?.select(null);
    _setState(
      _state.copyWith(
        subtitleOpenCcMode: res.primaryOpenCcSkipReason == null ? mode : SubtitleOpenCcMode.none,
        activeSubtitleSubsetState: res.primarySubsetState,
        clearActiveSubtitleSubsetState: res.primarySubsetState == null,
      ),
    );
    if (res.primaryOpenCcSkipReason != null) _showSubtitleFailure(res);
  }

  void _showSubtitleFailure(SubtitleMemoryApplyResult result, {bool cloud = false}) {
    final message = switch (result.primaryOpenCcSkipReason) {
      SubtitleContentProcessor.missingGlyphs => '子集字库缺少转换所需的字形，已保留当前字幕',
      'opaque_obfuscated_subset_protected' => '字幕字形使用特殊编码，已跳过简繁转换',
      _ => cloud ? '子集化未完成，未切换到新字幕。请检查服务授权和本地字库' : '简繁转换失败，已保留当前字幕',
    };
    showTransientNotice(message, isError: true);
  }

  /// 对当前外挂字幕应用离线分段线性时间轴重映射并归零瞬时延迟。
  Future<void> applySubtitleTimelineRemap(SubtitleTimelineTransform transform) async {
    if (_disposed || _closing) return;
    _cancelCloudSubtitleRequest();
    final currentPrimary = _state.subtitles.cast<SubtitleChoice?>().firstWhere(
      (s) => s?.selected ?? false,
      orElse: () => null,
    );
    final trackId = currentPrimary?.mpvTrackId;
    final rawSourcePath =
        (trackId != null ? _ensureSubtitleMemoryEngine().lookupSourcePathForTrackId(trackId) : null) ??
        currentPrimary?.externalPath;
    if (currentPrimary == null || rawSourcePath == null || rawSourcePath.trim().isEmpty) {
      showTransientNotice('请先选中外挂文本字幕再应用离线调轴');
      return;
    }

    final engine = _ensureSubtitleMemoryEngine();
    final mode = _state.subtitleOpenCcMode;
    final res = await engine.applyIntent(
      AuthoritativeSubtitleIntent(
        primary: SubtitleSlotRequest.memory(
          localFilePath: rawSourcePath,
          fileName: p.basename(rawSourcePath),
          displayTitle: currentPrimary.title,
          openCcMode: mode,
          timelineTransform: transform,
        ),
        beforeSelectPrimary: _bindSubtitleFonts,
      ),
    );
    if (_disposed || _closing || res.staleAborted) return;
    if (!res.applied) {
      if (res.primaryOpenCcSkipReason != null) _showSubtitleFailure(res);
      return;
    }
    _subsetTracks()?.select(null);
    _setState(
      _state.copyWith(
        subtitleOpenCcMode: res.primaryOpenCcSkipReason == null ? mode : SubtitleOpenCcMode.none,
        subtitleDelaySeconds: res.zeroedInstantSubDelay ? 0.0 : _state.subtitleDelaySeconds,
      ),
    );
    showTransientNotice('已生成时间轴校准后的内存字幕');
  }

  /// 对当前选中的 ASS 外挂字幕主动触发按域云端字体子集化对比轨道挂载。
  Future<void> applyCloudSubsetToCurrentSubtitle() async {
    if (_disposed || _closing || _state.isApplyingCloudSubset) return;
    // 连续点击转换和子集化时，先等待用户选定的转换完成，失败或切轨后不得上传旧正文。
    final pending = _pendingLocalOpenCc;
    if (pending != null) {
      final media = _watchMedia;
      final prefs = env.preferencesStore.read();
      final result = await pending;
      if (media == null ||
          !_matchesWatchMedia(media) ||
          _state.isApplyingCloudSubset ||
          _pendingLocalOpenCc != null ||
          !result.applied ||
          result.staleAborted ||
          result.primaryOpenCcSkipReason != null ||
          !_state.subtitles.any((s) => s.selected && s.mpvTrackId == result.primaryTrackId)) {
        return;
      }
      if (!prefs.enableCloudSubset || prefs.fontInAssEndpoint != env.preferencesStore.read().fontInAssEndpoint) {
        showTransientNotice('子集化服务已变更，请重新操作', isError: true);
        return;
      }
    }
    final currentPrimary = _state.subtitles.cast<SubtitleChoice?>().firstWhere(
      (s) => s?.selected ?? false,
      orElse: () => null,
    );
    final trackId = currentPrimary?.mpvTrackId;
    final rawSourcePath =
        (trackId != null ? _ensureSubtitleMemoryEngine().lookupSourcePathForTrackId(trackId) : null) ??
        currentPrimary?.externalPath;
    if (currentPrimary == null || rawSourcePath == null || rawSourcePath.trim().isEmpty) {
      showTransientNotice('当前仅支持对外挂 ASS 字幕执行云端字体子集化');
      return;
    }

    await _applyCloudSubtitle(currentPrimary, rawSourcePath, _state.subtitleOpenCcMode);
  }

  Future<void> _applyCloudSubtitle(
    SubtitleChoice source,
    String path,
    SubtitleOpenCcMode mode, {
    bool automatic = false,
  }) async {
    final media = _watchMedia;
    if (media == null || !_matchesWatchMedia(media)) return;
    final endpoint = Uri.tryParse(env.preferencesStore.read().fontInAssEndpoint.trim());
    // 已挂载轨只可向原服务提交，地址变更后须从原轨重新明确发起。
    if (endpoint == null || (source.isCloudSubset && _subsetEndpoints[p.normalize(path)] != endpoint)) {
      showTransientNotice('子集化服务地址已变更，请切回原字幕轨重新操作', isError: true);
      return;
    }
    _pendingAutoTrackId = null;
    final request = _pendingCloudSubtitle = _CloudSubtitleRequest(media, endpoint, automatic);
    _setState(_state.copyWith(isApplyingCloudSubset: true));
    try {
      final authorized = await _resolveAuthorizedCloudSubsetEndpoint();
      if (_pendingCloudSubtitle != request || !_matchesWatchMedia(media)) return;
      if (authorized != endpoint) {
        showTransientNotice('子集化服务未启用或未授权，已保留当前字幕', isError: true);
        return;
      }
      final engine = _ensureSubtitleMemoryEngine();
      final res = await engine.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(
            localFilePath: path,
            fileName: p.basename(path),
            displayTitle: source.title,
            openCcMode: mode,
            enableCloudSubset: true,
            requireCloudSubset: true,
          ),
          forceRebindPrimaryDecoder: true,
          canCommit: () =>
              _pendingCloudSubtitle == request && _matchesWatchMedia(media) && _cloudSubtitleAuthorized(endpoint),
          beforeSelectPrimary: (trackId) => _bindSubtitleFonts(trackId, newFontsDir: request.fontsDir),
        ),
        onCloudTrackCommitted: () {
          _subsetEndpoints[p.normalize(path)] = endpoint;
          _subsetTracks(create: true)?.select(path, mode: mode);
        },
      );
      if (_pendingCloudSubtitle != request || !_matchesWatchMedia(media)) return;
      if (res.staleAborted) {
        if (!_cloudSubtitleAuthorized(endpoint)) showTransientNotice('服务或授权已变更，已保留当前字幕', isError: true);
        return;
      }
      if (!res.applied || !res.cloudSubsetApplied) {
        if (request.failure case final failure?) {
          showTransientNotice(failure, isError: true);
        } else {
          _showSubtitleFailure(res, cloud: true);
        }
        return;
      }
      _setState(
        _state.copyWith(
          subtitleOpenCcMode: mode,
          activeSubtitleSubsetState: res.primarySubsetState,
          clearActiveSubtitleSubsetState: res.primarySubsetState == null,
        ),
      );
      if (!automatic && !source.isCloudSubset) {
        showTransientNotice('云端字体子集化轨道已挂载并激活');
      }
    } finally {
      if (_pendingCloudSubtitle == request) {
        _pendingCloudSubtitle = null;
        if (!_disposed && !_closing) _setState(_state.copyWith(isApplyingCloudSubset: false));
      }
    }
  }

  /// 通过注入的跨平台文件选择端口选取本地外挂字幕并直注挂载。
  Future<void> pickAndAddExternalSubtitle() async {
    final media = _watchMedia;
    if (media == null || !_matchesWatchMedia(media)) return;
    bool stillCurrent() => _watchMedia == media && _matchesWatchMedia(media);

    final pickedPath = await env.filePicker.pickSubtitleFile(dialogTitle: '选择外挂字幕文件');
    final trimmed = pickedPath?.trim();
    if (trimmed == null || trimmed.isEmpty || !stillCurrent()) return;
    _cancelCloudSubtitleRequest();
    final engine = _ensureSubtitleMemoryEngine();
    // 新导入文件必须先挂原轨，确保后续切换子集时仍有可选的原文对照。
    final res = await engine.applyIntent(
      AuthoritativeSubtitleIntent(
        primary: SubtitleSlotRequest.memory(
          localFilePath: trimmed,
          fileName: p.basename(trimmed),
          displayTitle: p.basename(trimmed),
        ),
        beforeSelectPrimary: _bindSubtitleFonts,
      ),
    );
    // 切集或后续选轨会作废在途读取，按路径回退会绕过字幕引擎的取消判定。
    if (res.staleAborted || !stillCurrent()) return;
    if (res.applied) {
      _subsetTracks(create: true)
        ?..markManual(trimmed)
        ..select(null);
      _setState(_state.copyWith(subtitleOpenCcMode: SubtitleOpenCcMode.none));
      _queueAutoSubset(res.primaryTrackId);
      showTransientNotice('已载入外挂字幕：${p.basename(trimmed)}');
    } else {
      media.session.addExternalSubtitleFile(trimmed);
    }
  }

  /// 设定字幕瞬时时间偏移（秒）。
  void setSubtitleDelay(double delaySeconds) {
    final clamped = delaySeconds.clamp(-60.0, 60.0).toDouble();
    _ensureSubtitleMemoryEngine().setInstantSubtitleDelay(clamped);
    _setState(_state.copyWith(subtitleDelaySeconds: clamped));
  }

  /// 步进微调字幕瞬时时间偏移（秒）。
  void adjustSubtitleDelay(double deltaSeconds) {
    setSubtitleDelay(_state.subtitleDelaySeconds + deltaSeconds);
  }

  /// 切换音频轨道并记录跨集语言记忆偏好。
  Future<void> selectAudioTrack(AudioTrackChoice choice) async {
    if (_disposed || _closing) return;
    _session?.selectAudioTrack(choice);
    if (choice.mpvTrackId != null) {
      _setState(
        _state.copyWith(
          trackMemory: CrossEpisodeTrackMemory(
            audioLang: choice.language.trim().toLowerCase(),
            audioTitle: choice.title.trim(),
            audioCodec: choice.codec.trim().toLowerCase(),
            audioExternal: choice.isExternal,
            subtitleDisabled: _state.trackMemory.subtitleDisabled,
            subLang: _state.trackMemory.subLang,
            subTitle: _state.trackMemory.subTitle,
            subCodec: _state.trackMemory.subCodec,
            subExternal: _state.trackMemory.subExternal,
          ),
        ),
      );
    }
  }

  /// 设定音频延迟（秒）。
  void setAudioDelay(double delaySeconds) {
    final clamped = delaySeconds.clamp(-10.0, 10.0).toDouble();
    _session?.setAudioDelay(clamped);
    _setState(_state.copyWith(audioDelaySeconds: clamped));
  }

  /// 热切换桌面音频输出设备并持久化写入偏好切片。
  Future<void> selectAudioDevice(String deviceName) async {
    final trimmed = deviceName.trim();
    if (trimmed.isEmpty || trimmed == env.preferencesStore.read().qualityConfig.audioDevice) return;
    env.preferencesStore.updateQualityConfig((q) => q.copyWith(audioDevice: trimmed));
    // 偏好订阅负责向当前会话下发新设备及保护链。
    env.playbackEngine.advanceAudioOutputRoute();
  }

  /// 切换视频画面填充与比例模式。
  void setAspectMode(VideoAspectMode mode) {
    if (_state.aspectMode == mode) return;
    _session?.applyAspectMode(mode);
    _setState(_state.copyWith(aspectMode: mode));
  }

  /// 切换仅听声音熄屏省电模式。
  void toggleAudioOnlyMode() {
    final next = !_state.audioOnlyMode;
    _session?.setVideoTrackEnabled(!next);
    _setState(_state.copyWith(audioOnlyMode: next));
    showTransientNotice(next ? '已开启纯音频模式' : '已恢复视频画面输出');
  }

  /// 热切换单个自定义着色器脚本的启用状态并即时生效。
  void toggleShaderPath(String shaderPath, bool enabled) {
    env.preferencesStore.toggleShaderPath(shaderPath, enabled);
  }

  /// 触发当前播放画面无界面原画截图落盘。
  Future<ScreenshotCaptureResult?> captureScreenshot({
    ScreenshotCaptureMode mode = ScreenshotCaptureMode.pureVideo,
  }) async {
    final session = _session;
    final work = _state.currentWork;
    if (_disposed || _closing || session == null || work == null) {
      return null;
    }
    final workPhotoDir = await PlaybackStoragePaths.resolveWorkScreenshotDir(env.storageRoot, work.id.value);
    final result = await session.captureScreenshot(
      workPhotoDir: workPhotoDir,
      episodeTag: PlaybackRecordHelper.formatEpisodeTag(
        _state.currentEpisode.seasonNumber,
        _state.currentEpisode.episodeNumber,
      ),
      mode: mode,
    );
    if (result != null) {
      showTransientNotice('截图已保存：${result.displayLabel}');
    } else {
      showTransientNotice('原画截图失败或当前画面尚未就绪', isError: true);
    }
    return result;
  }
}
