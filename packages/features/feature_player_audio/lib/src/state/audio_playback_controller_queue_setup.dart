part of 'audio_playback_controller.dart';

extension _AudioPlaybackControllerQueueSetup on AudioPlaybackController {
  /// 内置与直接外部播放共用队列构建，准备期间不启动解码器。
  Future<List<AudioQueueItem>> _prepareCdQueue({
    required WorkRecord work,
    required List<MediaVariantRecord> variants,
    required List<MediaSourceView> sources,
    required _AudioPlaybackBinding? binding,
    required bool Function() isCurrent,
    MediaVariantRecord? initialVariant,
    int? initialCueTrackIndex,
    String? activeAlbumKey,
    bool expandSelectedCue = false,
  }) async {
    final sourceById = <String, MediaSourceView>{for (final s in sources) s.id.value: s};

    final queue = AudioPlaybackQueueBuilder.buildInitialQueue(
      work: work,
      variants: variants,
      sourceById: sourceById,
      activeAlbumKey: activeAlbumKey,
    );
    if (initialVariant == null ||
        (initialCueTrackIndex == null &&
            !expandSelectedCue &&
            !AudioPlaybackQueueBuilder.isCueManifestPath(initialVariant.relativePath))) {
      return queue;
    }

    // 先在有效版本里定位清单，再按该清单自己的路径和长度读取。
    final index = AudioPlaybackQueueBuilder.findTargetQueueIndex(queue: queue, initialVariant: initialVariant);
    if (index < 0) return queue;
    final target = queue[index];
    if (binding != null && !binding.accepts(target)) return queue;
    final path = target.cueSheetPath;
    if (path == null) return queue;
    final cuePath = AudioPlaybackQueueBuilder.normalizeQueuePath(path);
    final cue = variants
        .where(
          (v) =>
              v.sourceId == target.sourceId &&
              !v.isDeleted &&
              v.assetKind == AssetKind.cdAlbum &&
              AudioPlaybackQueueBuilder.normalizeQueuePath(v.relativePath) == cuePath,
        )
        .firstOrNull;
    if (cue == null) return queue;
    CueSheet? sheet;
    try {
      sheet = await _assets.loadCueSheet(
        source: target.source,
        cueRelativePath: path,
        gatewayFactory: _gatewayFactory,
        knownFileSize: cue.fileSize,
      );
    } catch (error, stackTrace) {
      _recordError(
        code: 'AUDIO_CUE_INITIAL_LOAD_FAIL',
        message: '初始 .cue 分轨清单解析失败',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (!isCurrent()) return const [];
    if (sheet == null) return queue;
    if (AudioPlaybackQueueBuilder.isCueManifestPath(target.relativePath)) {
      return AudioPlaybackQueueBuilder.expandCueTracksInQueue(
        queue: queue,
        targetIndex: index,
        work: work,
        resolvedAudioHost: target,
        sheet: sheet,
        cueRelativePath: path,
      ).queue;
    }
    return AudioPlaybackQueueBuilder.expandInitialCue(
      work: work,
      queue: queue,
      initialVariant: initialVariant,
      sheet: sheet,
    );
  }

  bool _applyLoopMode(AudioLoopMode mode) {
    final snap = _snapshotNotifier.value;
    if (snap.loopMode == mode) return false;
    final shuffleChanged = (snap.loopMode == AudioLoopMode.shuffle) != (mode == AudioLoopMode.shuffle);
    final order = shuffleChanged
        ? AudioPlaybackQueueBuilder.buildPlayOrder(
            length: snap.queue.length,
            currentIndex: snap.currentIndex,
            shuffle: mode == AudioLoopMode.shuffle,
          )
        : snap.playOrder;
    final client = _client;
    if (client != null && !client.isDisposed && client.isInitialized) {
      client.command(<String>['playlist-clear']);
    }
    _clearPrefetchTracking(releaseBridge: true);
    _updateSnapshot(
      snap.copyWith(
        loopMode: mode,
        playOrder: order,
        playOrderPos: AudioPlaybackQueueBuilder.playOrderPosition(order, snap.currentIndex, hint: snap.playOrderPos),
      ),
    );
    if (snap.isActive && !snap.isBuffering) {
      unawaited(_prefetchNextTrackIfPossible());
    }
    return true;
  }
}
