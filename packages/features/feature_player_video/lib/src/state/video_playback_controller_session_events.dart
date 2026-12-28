part of 'video_playback_controller.dart';

extension _VideoPlaybackControllerSessionEvents on VideoPlaybackController {
  void _bindSessionCallbacks(EmbeddedMpvSession session) {
    unawaited(_textureIdSub?.cancel());
    unawaited(_underlayActiveSub?.cancel());
    unawaited(_renderBackendSub?.cancel());
    unawaited(_adapterNameSub?.cancel());

    _textureIdSub = session.textureIdChanges.listen((tid) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(textureId: tid, clearTextureId: tid == null));
      }
    });
    _underlayActiveSub = session.underlayActiveChanges.listen((active) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(windowsUnderlayActive: active));
      }
    });
    _renderBackendSub = session.renderBackendChanges.listen((backend) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(renderBackend: backend));
      }
    });
    _adapterNameSub = session.adapterNameChanges.listen((adapter) {
      if (!_disposed && !_closing) {
        _setState(_state.copyWith(adapterName: adapter));
      }
    });

    session.onNativeClientBound = (client) {
      env.playbackEngine.bindActiveNativeClient(client, stage: PlaybackStageKind.video);
      env.audiophileCoordinator.attachSession(
        owner: this,
        clientProvider: () => client,
        prefsProvider: () => env.preferencesStore.read().audiophilePreferences,
        onTransientMuteAndPause: _handleAudioDeviceEmergencyPause,
      );
    };
    session.onBindMainStreamLease = (token) => env.playbackEngine.bindMainStreamLease(token);
    session.onSoftwareReload = () {
      final media = _watchMedia;
      if (media == null || !_matchesWatchMedia(media)) return;
      _watchStartedPlaylistEntryId = null;
      _watchLoadedClient = null;
      _watchFirstFrame = false;
      _syncWatchTimer();
      _setState(_state.copyWith(isBuffering: true, hasFirstFrame: false));
    };
    session.onPlaylistEntryStarted = (entryId) {
      if (_state.isExternalRelayActive) return;
      env.playbackEngine.bindPlaylistEntryId(entryId);
      final media = _watchMedia;
      if (media == null || !identical(media.session, session) || !_matchesWatchMedia(media)) {
        return;
      }
      final startedEntry = _watchStartedPlaylistEntryId;
      if (startedEntry != null && startedEntry != entryId) {
        // 单次装载不接受第二个不明条目接管已经开始的计时。
        _resetWatchMedia();
      } else if (entryId > 0 && entryId != media.previousPlaylistEntryId) {
        _watchStartedPlaylistEntryId = entryId;
      }
    };
    session.onValidatePhysicalEvent = ({playlistEntryId}) => env.playbackEngine.matchesPhysicalEvent(
      physicalMediaEpoch: env.playbackEngine.physicalMediaEpoch,
      playlistEntryId: playlistEntryId,
    );
    session.onFileLoaded = () {
      env.playbackEngine.recordFileLoaded();
      final media = _watchMedia;
      if (media != null && identical(media.session, session) && _hasStartedWatchMedia(media)) {
        // 无条目标识的旧载入回调不得替代本次明确的开始事件。
        _watchLoadedClient = session.activeClient;
        // 原地换片时暂停属性可能没有变化，原生端不会重复推送相同值。
        final paused = _watchLoadedClient?.getPropertyFlag('pause');
        if (paused != null && _state.isPlaying == paused) {
          _handlePlayingChanged(!paused);
        }
      }
    };
    session.onApplyAudiophileSafetyChain = (client) {
      env.audiophileCoordinator.applyToClient(client, prefs: env.preferencesStore.read().audiophilePreferences);
    };
    session.onTriggerMicroFadeIn = (client, {required targetVolume, required isMuted}) {
      _microFadeDriver.start(
        client: client,
        plan: env.audiophileCoordinator.activePlan,
        targetVolume: targetVolume,
        isMuted: isMuted,
        isAlive: () => !_disposed && !_closing,
      );
    };
    session.onPositionChanged = handlePositionUpdate;
    session.onSeekPositionRecovered = (position) {
      if (_disposed || _closing || _externalClock || !identical(session, _session)) return;
      // 交回内置时定位命令虽已入队，仍可能异步失败。原生旧位置不能取代外部断点。
      final target = _pendingRelaySeek;
      if (target != null && (target - position).abs() > 1) {
        _pendingRelaySeek = null;
        _relayPosition = target;
        session.setPlaying(false);
        _setState(_state.copyWith(isPlaying: false));
        _syncTimersForActivity();
        return;
      }
      handlePositionUpdate(position);
      unawaited(persistProgressNow(positionSeconds: position));
    };
    session.onDurationChanged = handleDurationUpdate;
    session.onPlayingChanged = _handlePlayingChanged;
    session.onBufferingChanged = (buffering) {
      if (!_disposed && !_closing && _state.isBuffering != buffering) {
        _setState(_state.copyWith(isBuffering: buffering));
        _syncWatchTimer();
      }
    };
    session.onSpeedChanged = (spd) {
      if (!_disposed && !_closing && (_state.speed - spd).abs() > 0.005) {
        _setState(_state.copyWith(speed: spd));
      }
    };
    session.onFirstFrameRendered = () {
      env.playbackEngine.recordEffectiveProgress(firstFrameRendered: true);
      if (!_disposed && !_closing && !_state.hasFirstFrame) {
        _setState(_state.copyWith(hasFirstFrame: true, isBuffering: false));
      }
      final media = _watchMedia;
      if (media != null &&
          identical(media.session, session) &&
          _hasStartedWatchMedia(media) &&
          _watchLoadedClient != null &&
          identical(_watchLoadedClient, session.activeClient)) {
        _watchFirstFrame = true;
        _syncWatchTimer();
      }
      refreshProbeOnce();
    };
    session.onHwdecChanged = _onHwdecChanged;
    session.onMediaMetadataUpdated = _onMediaMetadataUpdated;
    session.onEndOfFile = _onEndOfFile;
    session.onNotice = showTransientNotice;
    session.onFatalError = _failPlayback;
    session.mountedSubtitleSourcePathsReader = _readMountedSubtitleSourcePaths;
    session.mountedCloudSubsetTrackIdsReader = _readMountedCloudSubsetTrackIds;
    session.onMountExternalTextSubtitles = _mountDiscoveredExternalTextSubtitles;
    session.rememberedSubtitlePaths = () => _subsetTracks()?.manuallyAdded ?? const <String>[];
  }

  void _handleAudioDeviceEmergencyPause(String reason) {
    if (_disposed || _closing) return;
    _handlePlayingChanged(false);
    showTransientNotice('检测到音频输出外设断开（$reason），已自动静音并暂停', isError: true);
  }

  void _onHwdecChanged(String hwdecCurrent) {
    if (_disposed || _closing) return;
    refreshProbeOnce();
    final safety = HwdecSafetyPolicy.evaluate(
      platform: _toHwdecPlatform(),
      videoCodec: _state.probeStats.videoCodec,
      videoProfile: _state.probeStats.videoProfile,
      pixelFormat: _state.probeStats.videoPixelFormat,
      hwPixelFormat: _state.probeStats.videoHwPixelFormat,
    );
    if (!safety.allowHardwareDecode && hwdecCurrent.trim().isNotEmpty && hwdecCurrent.trim() != 'no') {
      _setState(_state.copyWith(hwdecForcedSoftwareReason: safety.reason ?? '已自动切换多线程软解保障画面稳定'));
    }
  }

  void _onMediaMetadataUpdated({
    required List<SubtitleChoice> subtitles,
    required List<AudioTrackChoice> audioTracks,
    required List<PlaybackChapter> chapters,
    required List<MpvAudioDevice> audioDevices,
  }) {
    if (_disposed || _closing) return;
    final prior = _state.chapters;
    var chaptersChanged = prior.length != chapters.length;
    for (var i = 0; !chaptersChanged && i < chapters.length; i++) {
      final a = prior[i];
      final b = chapters[i];
      chaptersChanged =
          a.index != b.index || a.startSeconds != b.startSeconds || a.endSeconds != b.endSeconds || a.title != b.title;
    }
    // 发布轨道快照时同步恢复对应模式，避免重进或切轨时先显示上一个轨道的模式。
    final selection = subtitles.where((s) => s.selected).firstOrNull;
    final path = selection?.externalPath;
    final previous = _state.subtitles.where((s) => s.selected).firstOrNull;
    final mode = selection?.isCloudSubset == true && path != null
        ? _subsetTracks()?.modeFor(path) ?? SubtitleOpenCcMode.none
        : selection?.mpvTrackId == previous?.mpvTrackId
        ? _state.subtitleOpenCcMode
        : SubtitleOpenCcMode.none;
    _setState(
      _state.copyWith(
        subtitles: subtitles,
        subtitleOpenCcMode: mode,
        audioTracks: audioTracks,
        chapters: chapters,
        availableAudioDevices: audioDevices,
      ),
    );
    _tryAutoSubset();
    if (!chaptersChanged) return;
    _recomputeChapterSkipPlan();
    thumbnailService.updateChapters(
      chapters,
      durationSeconds: _state.durationSeconds > 0 ? _state.durationSeconds : null,
    );
  }

  void _onEndOfFile(int reason, int errorCode) {
    if (_disposed || _closing || _externalClock) return;
    if (reason == MpvEndFileReason.error) {
      env.playbackEngine.recordPhysicalMediaFailure();
      if (errorCode == -13) {
        final webDav = _videoBinding?.source.kind == MediaSourceKind.webdav;
        final token = env.playbackEngine.mainStreamLease?.leaseToken;
        final problem = token == null ? null : env.streamBridge.lastErrorKind(token: token);
        final reason = switch (problem) {
          SourceAccessProblemKind.path => '媒体源未找到当前视频路径，请检查文件位置后重试。',
          SourceAccessProblemKind.authentication => '媒体源认证失败，请检查登录信息。',
          SourceAccessProblemKind.permission => '媒体源拒绝读取当前视频，请检查访问权限。',
          SourceAccessProblemKind.timeout => '读取视频超时，请稍后重试。',
          _ => webDav ? '请检查媒体源能否读取该文件，恢复后重试。' : '请检查文件路径和读取权限后重试。',
        };
        final checkCopy =
            !_state.hasFirstFrame &&
            _state.errorMessage == null &&
            (problem == SourceAccessProblemKind.path ||
                (problem == null && _videoBinding?.source.kind == MediaSourceKind.local));
        _failPlayback('${webDav ? "WebDAV " : ""}视频加载失败（-13）。$reason');
        if (checkCopy) unawaited(_tryEquivalentCopy());
      } else {
        _failPlayback('媒体播放异常中断（错误码 $errorCode）');
      }
      return;
    }
    if (reason == MpvEndFileReason.eof && _state.durationSeconds > 0) {
      _watchFirstFrame = false;
      _syncWatchTimer();
      handlePositionUpdate(_state.durationSeconds);
      unawaited(persistProgressNow(positionSeconds: _state.durationSeconds));
      final autoNext = env.preferencesStore.read().autoPlayNextEpisode;
      if (autoNext && hasNextEpisode) {
        showTransientNotice('本集播放结束，即将自动播放下一集');
        _autoNextNoticeSeq = _noticeSeq;
        _autoNextTimer?.cancel();
        _autoNextTimer = Timer(PlaybackQualityConfig.autoNextEpisodeToastDuration, () {
          _autoNextTimer = null;
          _autoNextNoticeSeq = null;
          unawaited(playNextEpisode());
        });
      }
    }
  }
}
