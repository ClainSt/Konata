part of 'audio_playback_controller.dart';

extension _AudioPlaybackControllerEvents on AudioPlaybackController {
  Future<LibMpvClient?> _ensureExclusiveClient({
    required bool isRemoteStream,
    required AudioPlaybackPrefsData prefs,
  }) async {
    final existing = _client;
    if (existing != null && !existing.isDisposed && existing.isInitialized) {
      return existing;
    }

    final lease = await _engine.acquireExclusiveNativeClient(
      stage: PlaybackStageKind.audio,
      factoryOverride: _mpvClientFactoryOverride,
      onEvicted: () async {
        await _releaseCurrentClient(fromEviction: true);
      },
    );
    if (_disposed) {
      await _engine.releaseNativeClient(lease.client);
      return null;
    }

    final client = lease.client;
    _client = client;
    _clientNativeInstanceId = lease.nativeInstanceId;

    Directory configDir;
    if (_storageRoot != null) {
      configDir = await PlaybackStoragePaths.ensureMpvConfigDir(_storageRoot);
    } else {
      configDir = Directory.systemTemp;
    }

    MpvQualityProfile.applyPreInitAudioOptions(
      client,
      config: prefs.toAudiophilePreferences().qualityConfig,
      mpvConfigDir: configDir,
      isRemoteStream: isRemoteStream,
      isWindowsOverride: _isWindowsOverride,
      desktopDelegate: _desktopMpvDelegate,
      logStore: _logPort,
    );

    final initRc = client.initialize();
    if (initRc < 0) {
      await _releaseCurrentClient();
      throw StateError('音频内核初始化失败 ($initRc: ${client.errorString(initRc)})');
    }
    if (client is LibMpvSourceAudioPrecision) {
      (client as LibMpvSourceAudioPrecision).enableSourceAudioPrecision();
    }

    _attachClientListeners(client);
    await refreshAudioDevices();
    return client;
  }

  void _attachClientListeners(LibMpvClient client) {
    unawaited(_clientEventSub?.cancel());
    _clientEventSub = null;
    _timePosObserved = false;
    _timePosObserveId = null;
    client.observeProperty(_allocateObserveId(), 'duration', MpvFormat.double_);
    client.observeProperty(_allocateObserveId(), 'core-idle', MpvFormat.flag);
    client.observeProperty(
      _allocateObserveId(),
      'audio-params/samplerate',
      MpvFormat.int64,
    );
    client.observeProperty(
      _allocateObserveId(),
      'audio-params/format',
      MpvFormat.string,
    );
    client.observeProperty(
      _allocateObserveId(),
      'audio-params/channel-count',
      MpvFormat.int64,
    );
    client.observeProperty(
      _allocateObserveId(),
      'audio-codec-name',
      MpvFormat.string,
    );
    client.observeProperty(
      _allocateObserveId(),
      'audio-bitrate',
      MpvFormat.int64,
    );

    _clientEventSub = client.events.listen(_handleMpvEvent);
    _reconcileClockObservation();
  }

  int _allocateObserveId() => _nextObserveId++;

  void _reconcileClockObservation() {
    final client = _client;
    if (client == null || client.isDisposed || !client.isInitialized) {
      _timePosObserved = false;
      _cueBoundaryTimer?.cancel();
      _cueBoundaryTimer = null;
      return;
    }
    final shouldObserve =
        _loadedPhysicalItem != null &&
        _playingNotifier.value &&
        !_progressObservationHidden;
    if (shouldObserve && !_timePosObserved) {
      final obsId = _allocateObserveId();
      _timePosObserveId = obsId;
      client.observeProperty(obsId, 'time-pos', MpvFormat.double_);
      _timePosObserved = true;
    } else if (!shouldObserve && _timePosObserved) {
      if (client is LibMpvUnobservable && _timePosObserveId != null) {
        (client as LibMpvUnobservable).unobserveProperty(_timePosObserveId!);
      }
      _timePosObserved = false;
      _timePosObserveId = null;
    }
    if (!_playingNotifier.value) {
      _cueBoundaryTimer?.cancel();
      _cueBoundaryTimer = null;
    }
  }

  Future<void> _releaseCurrentClient({bool fromEviction = false}) async {
    _mediaOpenSeq++;
    _clearPrefetchTracking(releaseBridge: true);
    _cueBoundaryTimer?.cancel();
    _cueBoundaryTimer = null;
    _microFadeDriver.cancel();
    await _clientEventSub?.cancel();
    _clientEventSub = null;
    _timePosObserved = false;
    _timePosObserveId = null;

    final client = _client;
    _client = null;
    _clientNativeInstanceId = 0;
    _removedAppendPlaylistEntryId = null;
    _pendingReplacementEntryId = null;
    _awaitingReplacementStart = false;
    _loadedPhysicalItem = null;
    _playOnLoad = null;
    if (client != null) {
      // 原生会话结束时撤销临时满幅授权，不传给后续会话。
      if (fromEviction || identical(_engine.activeNativeClient, client)) {
        _safetyCoordinator.setBackendMeterVerified(false);
      }
      if (!fromEviction) await _engine.releaseNativeClient(client);
    }
    _replaceMainStreamToken(null);
    if (fromEviction && !_disposed) {
      // 独占句柄被其他舞台接管时只清理本地状态，不重置新舞台的共享引擎。
      _playingNotifier.value = false;
      _activeNotifier.value = false;
      _updateSnapshot(
        _snapshotNotifier.value.copyWith(
          status: AudioPlaybackStatus.paused,
          isActive: false,
          isBuffering: false,
          clearVerifiedSourceBitDepth: true,
        ),
      );
      _clearLyrics();
    }
  }

  void _handleMpvEvent(MpvClientEvent event) {
    if (_disposed) return;
    if (_loadedPhysicalItem == null && event is! MpvLogMessageEvent) return;
    if (_awaitingReplacementStart &&
        event is! MpvStartFileEvent &&
        event is! MpvLogMessageEvent) {
      return;
    }
    switch (event) {
      case MpvStartFileEvent(:final playlistEntryId):
        final pendingReplacement = _pendingReplacementEntryId;
        if (playlistEntryId <= 0 ||
            (pendingReplacement != null &&
                playlistEntryId != pendingReplacement)) {
          return;
        }
        _pendingReplacementEntryId = null;
        _awaitingReplacementStart = false;
        if (playlistEntryId == _removedAppendPlaylistEntryId) {
          _removedAppendPlaylistEntryId = null;
          _rejectStaleTrack();
          return;
        }
        if (_snapshotNotifier.value.verifiedSourceBitDepth != null) {
          _updateSnapshot(
            _snapshotNotifier.value.copyWith(clearVerifiedSourceBitDepth: true),
            refresh: _StageRefresh.specification,
          );
        }
        if (_expectedAppendPlaylistEntryId != null &&
            playlistEntryId == _expectedAppendPlaylistEntryId) {
          _promotePrefetchedTrack(playlistEntryId: playlistEntryId);
        } else {
          _engine.bindPlaylistEntryId(playlistEntryId);
        }
      case MpvFileLoadedEvent():
        _engine.recordFileLoaded();
        if (snapshot.isBuffering) {
          _updateSnapshot(
            snapshot.copyWith(isBuffering: false),
            refresh: _StageRefresh.none,
          );
        }
        _syncVerifiedSourceBitDepthFromClient();
        _syncLoadedTrackMetadataFromClient();
        unawaited(_prefetchNextTrackIfPossible());
      case MpvAudioReconfigEvent():
        _refreshAudioStreamMetadataFromClient();
        _syncVerifiedSourceBitDepthFromClient();
      case MpvQueueOverflowEvent():
        if (_snapshotNotifier.value.verifiedSourceBitDepth != null) {
          _updateSnapshot(
            _snapshotNotifier.value.copyWith(clearVerifiedSourceBitDepth: true),
            refresh: _StageRefresh.specification,
          );
        }
      case MpvEndFileEvent(
        :final reason,
        :final errorCode,
        :final playlistEntryId,
      ):
        // 新流的开始事件绑定实际播放项之前，旧流的结束事件不属于当前媒体。
        if (playlistEntryId == _engine.currentPlaylistEntryId) {
          if (_snapshotNotifier.value.verifiedSourceBitDepth != null) {
            _updateSnapshot(
              _snapshotNotifier.value.copyWith(
                clearVerifiedSourceBitDepth: true,
              ),
              refresh: _StageRefresh.specification,
            );
          }
          _onMpvEndFile(reason: reason, errorCode: errorCode);
        }
      case MpvPropertyChangeEvent():
        _onMpvPropertyChange(event);
      case MpvLogMessageEvent(:final level, :final text):
        if (level == 'error' || level == 'fatal') {
          _recordLog(
            code: 'AUDIO_MPV_INTERNAL_LOG',
            message: text,
            severity: DiagnosticSeverity.warn,
          );
        }
      default:
        break;
    }
  }

  void _onMpvPropertyChange(MpvPropertyChangeEvent event) {
    final client = _client;
    if (client == null || client.isDisposed) return;

    switch (event.name) {
      case 'time-pos':
        final rawSec = event.doubleValue;
        if (rawSec != null && rawSec.isFinite) {
          _onTimePosUpdate(rawSec);
        }
      case 'duration':
        final rawDur = event.doubleValue;
        if (rawDur != null && rawDur.isFinite && rawDur > 0) {
          _rawDurationSeconds = rawDur;
          final currentItem = _snapshotNotifier.value.currentItem;
          if (currentItem != null) {
            _applyLogicalTrackDuration(currentItem, probedTotalSeconds: rawDur);
          }
        }
      case 'core-idle':
        // 远端地址尚在准备时内核也会空闲，不能据此判定首曲已就绪。
        if (snapshot.status != AudioPlaybackStatus.playing) return;
        final idle = event.boolValue;
        if (idle != null && snapshot.isBuffering != idle) {
          _updateSnapshot(
            snapshot.copyWith(isBuffering: idle),
            refresh: _StageRefresh.none,
          );
        }
      case 'audio-params/samplerate':
        final sr = event.intValue;
        if (sr != null &&
            sr > 0 &&
            sr != _snapshotNotifier.value.sampleRateHz) {
          _updateSnapshot(
            snapshot.copyWith(sampleRateHz: sr),
            refresh: _StageRefresh.specification,
          );
        }
      case 'audio-params/format':
        final fmt = event.stringValue ?? '';
        final depth = _parseAudioBitDepthFromFormat(fmt);
        if (depth > 0 && depth != _snapshotNotifier.value.bitDepth) {
          _updateSnapshot(
            snapshot.copyWith(bitDepth: depth),
            refresh: _StageRefresh.none,
          );
        }
      case 'audio-params/channel-count':
        final ch = event.intValue;
        if (ch != null &&
            ch > 0 &&
            ch != _snapshotNotifier.value.channelCount) {
          _updateSnapshot(
            snapshot.copyWith(channelCount: ch),
            refresh: _StageRefresh.none,
          );
        }
      case 'audio-codec-name':
        final codec = event.stringValue ?? '';
        if (codec.isNotEmpty &&
            codec != _snapshotNotifier.value.audioCodecName) {
          _updateSnapshot(
            _snapshotNotifier.value.copyWith(audioCodecName: codec),
            refresh: _StageRefresh.specification,
          );
        }
      case 'audio-bitrate':
        final bps = event.intValue;
        if (bps != null && bps > 0) {
          final kbps = (bps / 1000.0).round();
          if (kbps != _snapshotNotifier.value.bitrateKbps) {
            _updateSnapshot(
              _snapshotNotifier.value.copyWith(bitrateKbps: kbps),
              refresh: _StageRefresh.none,
            );
          }
        }
    }
  }

  void _onTimePosUpdate(double rawSec) {
    final deltaMs = ((rawSec - _lastConfirmedAudioPosSeconds).abs() * 1000.0)
        .round();
    if (_playingNotifier.value && deltaMs > 0) {
      _engine.recordEffectiveProgress(audioAdvancedMs: deltaMs);
      _lastConfirmedAudioPosSeconds = rawSec;
    }

    final currentItem = _snapshotNotifier.value.currentItem;
    if (currentItem == null) return;

    final relPos = math.max(0.0, rawSec - currentItem.startSeconds);
    final trackDur = currentTrackDurationSeconds;
    final clampedRel = trackDur > 0 ? relPos.clamp(0.0, trackDur) : relPos;
    _positionNotifier.value = Duration(
      milliseconds: (clampedRel * 1000.0).round(),
    );

    final endSec = currentItem.endSeconds;
    if (endSec != null &&
        _playingNotifier.value &&
        rawSec >= (endSec - 0.04) &&
        !_snapshotNotifier.value.audioTrackEndActionPending) {
      unawaited(_handleNaturalTrackCompletion(fromCueBoundary: true));
      return;
    }

    final now = DateTime.now();
    if (_lastHistoryPersistAt == null ||
        now.difference(_lastHistoryPersistAt!).inSeconds >= 10) {
      unawaited(_persistPlaybackHistory(force: false));
    }
    if (_lastMediaSessionSyncAt == null ||
        now.difference(_lastMediaSessionSyncAt!).inSeconds >= 3) {
      _syncAndroidMediaSession();
    }
  }

  void _armCueBoundaryWatchdog() {
    _cueBoundaryTimer?.cancel();
    _cueBoundaryTimer = null;
    final item = _snapshotNotifier.value.currentItem;
    if (item == null || item.endSeconds == null || !_playingNotifier.value) {
      return;
    }
    _cueBoundaryTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (_disposed || !_playingNotifier.value) {
        _cueBoundaryTimer?.cancel();
        _cueBoundaryTimer = null;
        return;
      }
      final client = _client;
      if (client == null || client.isDisposed || !_hasCurrentAudioFile) return;
      final cur = client.getPropertyDouble('time-pos');
      if (cur != null && cur.isFinite) {
        _onTimePosUpdate(cur);
      }
    });
  }

  void _onMpvEndFile({required int reason, required int errorCode}) {
    if (reason == MpvEndFileReason.stop || reason == MpvEndFileReason.quit) {
      _loadedPhysicalItem = null;
      return;
    }
    if (reason == MpvEndFileReason.error || errorCode < 0) {
      _loadedPhysicalItem = null;
      final snap = _snapshotNotifier.value;
      final item = snap.currentItem;
      final token = _engine.mainStreamLease?.leaseToken;
      final bridgeMsg = token != null
          ? _streamBridge.describeLastError(
              token: token,
              relativePath: item?.relativePath,
            )
          : null;
      unawaited(
        _handlePhysicalLoadFailure(
          message: bridgeMsg ?? '音频播放遇到解码或网络读取异常',
          error: StateError('mpv end-file errorCode=$errorCode'),
        ),
      );
      return;
    }
    if (reason == MpvEndFileReason.eof) {
      if (_expectedAppendPlaylistEntryId != null) {
        // 原生已追加确切下一项，等待 START_FILE 晋升，不再并行发起 replace。
        unawaited(_persistPlaybackHistory(force: true, markCompleted: true));
        return;
      }
      _loadedPhysicalItem = null;
      unawaited(_handleNaturalTrackCompletion(fromCueBoundary: false));
    }
  }

  /// 二次核验原生源位深回执的当前活动句柄、物理代数与条目归属，不符即清空。
  void _syncVerifiedSourceBitDepthFromClient() {
    final client = _client;
    int? verifiedBits;
    if (client != null &&
        !client.isDisposed &&
        identical(_engine.activeNativeClient, client) &&
        client is LibMpvSourceAudioPrecision) {
      final receipt =
          (client as LibMpvSourceAudioPrecision).currentSourceAudioReceipt;
      if (receipt != null &&
          receipt.physicalEpoch == _engine.physicalMediaEpoch &&
          _engine.matchesPhysicalEvent(
            physicalMediaEpoch: receipt.physicalEpoch,
            playlistEntryId: receipt.playlistEntryId,
          )) {
        verifiedBits = receipt.sourceBits;
      }
    }
    if (_snapshotNotifier.value.verifiedSourceBitDepth != verifiedBits) {
      _updateSnapshot(
        _snapshotNotifier.value.copyWith(
          verifiedSourceBitDepth: verifiedBits,
          clearVerifiedSourceBitDepth: verifiedBits == null,
        ),
        refresh: _StageRefresh.specification,
      );
    }
  }

  /// 文件装载完成后从原生解复用器补充曲目标签与时长（兼容 M4A/OPUS/OGG 等非 FLAC/ID3v2 容器）。
  void _syncLoadedTrackMetadataFromClient() {
    final client = _client;
    final current = _snapshotNotifier.value.currentItem;
    if (client == null ||
        client.isDisposed ||
        !client.isInitialized ||
        current == null) {
      return;
    }
    String? pickTag(List<String> keys) {
      for (final key in keys) {
        final raw = client.getPropertyString(key)?.trim();
        if (raw != null && raw.isNotEmpty) return raw;
      }
      return null;
    }

    final dur = client.getPropertyDouble('duration');
    if (dur != null && dur.isFinite && dur > 0) {
      _rawDurationSeconds = dur;
      _applyLogicalTrackDuration(current, probedTotalSeconds: dur);
    }
    _mergeEnrichedTrackMetadata(
      targetItem: current,
      title: pickTag(const ['metadata/by-key/title', 'metadata/by-key/TITLE']),
      artist: pickTag(const [
        'metadata/by-key/artist',
        'metadata/by-key/ARTIST',
        'metadata/by-key/album_artist',
        'metadata/by-key/ALBUMARTIST',
      ]),
      album: pickTag(const ['metadata/by-key/album', 'metadata/by-key/ALBUM']),
      durationSeconds: dur,
    );
  }
}

int _parseAudioBitDepthFromFormat(String format) {
  final lower = format.trim().toLowerCase();
  if (lower.contains('s32') || lower.contains('flt') || lower.contains('dbl')) {
    return lower.contains('dbl') ? 64 : 32;
  }
  if (lower.contains('s24')) return 24;
  if (lower.contains('s16')) return 16;
  if (lower.contains('u8') || lower.contains('s8')) return 8;
  return 0;
}
