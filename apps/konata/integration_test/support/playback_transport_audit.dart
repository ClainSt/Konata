import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'pcm_fidelity_audit.dart';
import 'playback_audit_webdav.dart';

Future<Map<String, Object?>> auditRemoteAudioTransport({
  required PlaybackAuditWebDav webdav,
  required KonataBootstrapContext bootstrap,
  required AudioPlaybackController audio,
  required AudioPlaybackPreferences preferences,
  required SourceId remoteSourceId,
  required WidgetTester tester,
  required Future<void> Function(bool Function(), String) until,
}) async {
  final evidence = <String, Object?>{};
  final db = bootstrap.databases.library;
  // 真正阻断合成媒体的 HTTP 字节，不通过 pause 模拟缓冲。
  final stall = webdav.installNetworkStall();
  const stallWorkId = WorkId.trusted('audit-network-stall');
  const stallVariantId = VariantId.trusted('audit-network-stall-audio');
  const stallWork = WorkRecord(id: stallWorkId, title: '隔离网络停顿');
  final stallVariant = MediaVariantRecord(
    id: stallVariantId,
    workId: stallWorkId,
    sourceId: remoteSourceId,
    relativePath: 'CD/05.wav',
    fileName: '05.wav',
    fileSize: stall.fileSize,
    assetKind: AssetKind.cdAlbum,
  );
  db.works.upsert(stallWork);
  db.mediaVariants.upsert(stallVariant);
  try {
    await audio.playCdCollection(
      work: stallWork,
      variants: [stallVariant],
      sources: [
        MediaSourceView(
          id: remoteSourceId,
          kind: MediaSourceKind.webdav,
          label: '隔离回环 WebDAV',
          location: webdav.rootUri.toString(),
        ),
      ],
    );
    audio.setLoopMode(AudioLoopMode.sequence);
    final stallClient = bootstrap.playbackEngine.activeNativeClient!;
    await until(
      () => (stallClient.getPropertyDouble('time-pos') ?? 0) > 0.3,
      '停顿夹具首段未真实播放',
    );
    await until(
      () =>
          stall.blockedRequests > 0 &&
          stallClient.getPropertyFlag('paused-for-cache') == true,
      '实际网络停顿未触发原生缓冲',
    );
    await until(() => audio.snapshot.isBuffering, '原生缓冲未反映至音频状态');
    final stoppedAt = stallClient.getPropertyDouble('time-pos')!;
    final logicalStoppedAt = audio.currentTrackPositionSeconds;
    await tester.pump(const Duration(milliseconds: 1000));
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    expect(stallClient.getPropertyFlag('paused-for-cache'), isTrue);
    final heldAt = stallClient.getPropertyDouble('time-pos')!;
    expect(heldAt, closeTo(stoppedAt, 0.25));
    expect(audio.currentTrackPositionSeconds, closeTo(logicalStoppedAt, 0.25));
    expect(audio.playingListenable.value, isTrue);
    expect(audio.snapshot.currentItem?.variantId, stallVariantId);
    expect(audio.snapshot.errorMessage, isNull);
    expect(audio.snapshot.audioTrackEndActionPending, isFalse);
    expect(bootstrap.playbackEngine.activeNativeClient, same(stallClient));
    final blockedCount = stall.blockedRequests;
    stall.resume();
    await until(
      () =>
          stallClient.getPropertyFlag('paused-for-cache') == false &&
          !audio.snapshot.isBuffering &&
          (stallClient.getPropertyDouble('time-pos') ?? 0) > heldAt + 0.5,
      '网络恢复后未恢复同一音频时钟',
    );
    expect(bootstrap.playbackEngine.activeNativeClient, same(stallClient));
    expect(stallClient.getPropertyInt64('playlist-count'), 1);
    expect(audio.snapshot.currentItem?.variantId, stallVariantId);
    expect(audio.playingListenable.value, isTrue);
    expect(audio.snapshot.errorMessage, isNull);
    final resumedAt = stallClient.getPropertyDouble('time-pos')!;
    await audio.stopAndClose();
    await until(
      () => bootstrap.streamBridge.activeSessionCount == 0,
      '停顿恢复后网桥会话未释放',
    );
    expect(stallClient.isDisposed, isTrue);
    final history = bootstrap.databases.userState.playbackRecords
        .findLatestByWork(stallWorkId);
    expect(history, isNotNull);
    expect(history!.isCompleted, isFalse);
    expect(history.positionSeconds, lessThan(history.durationSeconds));
    expect(webdav.methods.difference({'GET', 'HEAD', 'PROPFIND'}), isEmpty);
    evidence['webdav_network_stall'] = {
      'blockedRequests': blockedCount,
      'pausedAt': stoppedAt,
      'heldAt': heldAt,
      'resumedAt': resumedAt,
      'sameNativeClient': true,
      'completed': history.isCompleted,
      'sessionsAfterClose': bootstrap.streamBridge.activeSessionCount,
    };
  } finally {
    stall.resume();
  }
  // 同一文件的逻辑分轨不得重新装载物理流或创建第二个解码实例。
  final cue = MediaVariantRecord(
    id: const VariantId.trusted('audit-network-cue'),
    workId: stallWorkId,
    sourceId: remoteSourceId,
    relativePath: 'CD/05.cue',
    fileName: '05.cue',
    fileSize: webdav.installCueSheet(),
    assetKind: AssetKind.cdAlbum,
  );
  db.mediaVariants.upsert(cue);
  await audio.playCdCollection(
    work: stallWork,
    variants: [stallVariant, cue],
    sources: [
      MediaSourceView(
        id: remoteSourceId,
        kind: MediaSourceKind.webdav,
        label: '隔离回环 WebDAV',
        location: webdav.rootUri.toString(),
      ),
    ],
    initialVariant: cue,
    initialCueTrackIndex: 1,
    startPositionSeconds: 3,
  );
  audio.setLoopMode(AudioLoopMode.sequence);
  expect(audio.snapshot.queue.length, 3);
  expect(audio.snapshot.currentItem?.cueTrackIndex, 1);
  final engine = bootstrap.playbackEngine;
  final cueClient = engine.activeNativeClient!;
  await until(
    () =>
        !audio.snapshot.isBuffering &&
        (cueClient.getPropertyDouble('time-pos') ?? 0) >= 3 &&
        audio.snapshot.currentItem?.cueTrackIndex == 1,
    'CUE 首轨未从实际物理断点启动',
  );
  final physicalEpoch = engine.physicalMediaEpoch;
  final logicalEpoch = engine.logicalTrackEpoch;
  final lease = engine.mainStreamLease!.leaseToken;
  final playlistEntry = engine.currentPlaylistEntryId;
  expect(playlistEntry, isNotNull);

  void expectSamePhysicalStream() {
    expect(engine.activeNativeClient, same(cueClient));
    expect(cueClient.isDisposed, isFalse);
    expect(engine.physicalMediaEpoch, physicalEpoch);
    expect(engine.mainStreamLease?.leaseToken, lease);
    expect(engine.currentPlaylistEntryId, playlistEntry);
    expect(cueClient.getPropertyInt64('playlist-count'), 1);
    expect(audio.snapshot.errorMessage, isNull);
  }

  await until(
    () =>
        audio.snapshot.currentItem?.cueTrackIndex == 2 &&
        audio.currentTrackPositionSeconds > 0.2,
    '原生时钟跨越边界后未连续进入第二轨',
  );
  final naturalSecondAt = cueClient.getPropertyDouble('time-pos')!;
  expect(naturalSecondAt, inInclusiveRange(5.0, 8.0));
  expect(engine.logicalTrackEpoch, logicalEpoch + 1);
  expectSamePhysicalStream();
  final firstTrack = bootstrap.databases.userState.playbackRecords
      .listRecent()
      .where((r) => r.workId == stallWorkId && r.episodeNumber == 1)
      .firstWhere((r) => r.isCompleted);
  expect(firstTrack.durationSeconds, 5);

  await audio.playQueueIndex(2);
  await until(
    () =>
        audio.snapshot.currentItem?.cueTrackIndex == 3 &&
        (cueClient.getPropertyDouble('time-pos') ?? 0) > 10.2 &&
        audio.currentTrackPositionSeconds > 0.2,
    '手动切换第三轨未定位实际物理时间',
  );
  final thirdAt = cueClient.getPropertyDouble('time-pos')!;
  expect(thirdAt, lessThan(14));
  expectSamePhysicalStream();
  expect(engine.logicalTrackEpoch, logicalEpoch + 2);

  await audio.playQueueIndex(0);
  await until(
    () =>
        audio.snapshot.currentItem?.cueTrackIndex == 1 &&
        (cueClient.getPropertyDouble('time-pos') ?? 0) > 0.2 &&
        (cueClient.getPropertyDouble('time-pos') ?? 0) < 3 &&
        audio.currentTrackPositionSeconds > 0.2,
    '跨轨回退未到首轨，或迟到的旧时钟触发了误完播',
  );
  final returnedAt = cueClient.getPropertyDouble('time-pos')!;
  expectSamePhysicalStream();
  expect(engine.logicalTrackEpoch, logicalEpoch + 3);
  expect(audio.playingListenable.value, isTrue);
  expect(audio.snapshot.audioTrackEndActionPending, isFalse);
  await audio.stopAndClose();
  await until(
    () => bootstrap.streamBridge.activeSessionCount == 0,
    'CUE 退出后网桥未释放',
  );
  expect(cueClient.isDisposed, isTrue);
  expect(webdav.methods.difference({'GET', 'HEAD', 'PROPFIND'}), isEmpty);
  evidence['webdav_cue_transport'] = {
    'naturalSecondAt': naturalSecondAt,
    'manualThirdAt': thirdAt,
    'manualReturnAt': returnedAt,
    'sameNativeClient': true,
    'samePhysicalEpochAndLease': true,
    'logicalEpochDelta': 3,
    'sessionsAfterClose': bootstrap.streamBridge.activeSessionCount,
  };
  evidence['wasapi_exclusive_route'] = await _auditExclusiveRoute(
    audio: audio,
    preferences: preferences,
    bootstrap: bootstrap,
    work: stallWork,
    variant: stallVariant,
    source: MediaSourceView(
      id: remoteSourceId,
      kind: MediaSourceKind.webdav,
      label: '隔离回环 WebDAV',
      location: webdav.rootUri.toString(),
    ),
    until: until,
  );
  return evidence;
}

/// 仅用低电平合成信号核验真实 WASAPI 路由，绝不执行满幅解锁。
Future<Map<String, Object?>> _auditExclusiveRoute({
  required AudioPlaybackController audio,
  required AudioPlaybackPreferences preferences,
  required KonataBootstrapContext bootstrap,
  required WorkRecord work,
  required MediaVariantRecord variant,
  required MediaSourceView source,
  required Future<void> Function(bool Function(), String) until,
}) async {
  final original = preferences.read();
  StreamSubscription<MpvClientEvent>? logs;
  try {
    final configured = preferences.update(
      (p) => p.copyWith(
        exclusiveAudioOutput: true,
        audioDevice: 'auto',
        bitstreamPassthrough: false,
        replayGainMode: AudioReplayGainMode.none,
        replayGainPreampDb: 0,
        audiophileSafetyLimiterEnabled: true,
        loopMode: AudioLoopMode.sequence,
      ),
    );
    await audio.syncPreferencesFromStore(overridePrefs: configured);
    await audio.playCdCollection(
      work: work,
      variants: [variant],
      sources: [source],
    );
    final engine = bootstrap.playbackEngine;
    final client = engine.activeNativeClient!;
    await until(
      () =>
          !audio.snapshot.isBuffering &&
          (client.getPropertyDouble('time-pos') ?? 0) > 0.3 &&
          client.getPropertyInt64('audio-out-params/samplerate') != null,
      'WASAPI 独占测试未取得实际播放与输出参数',
    );
    final initialRoute = captureAudioRouteEvidence(client);
    expect(initialRoute['backend'], 'wasapi');
    expect(initialRoute['exclusiveRequested'], isTrue);
    expect(initialRoute['inputRate'], 96000);
    expect(audio.snapshot.audiophilePlan.safetyLimiterEngaged, isTrue);
    expect(audio.snapshot.audiophileSafetyState.allowFullScaleBypass, isFalse);
    expect(engine.liveNativeClientCount, 1);
    final physicalEpoch = engine.physicalMediaEpoch;
    final leaseToken = engine.mainStreamLease?.leaseToken;
    final devices = (await audio.refreshAudioDevices())
        .where((d) => d.name.startsWith('wasapi/'))
        .toList();
    final evidence = <String, Object?>{
      'initial': initialRoute,
      'wasapiEndpointCount': devices.length,
      'safetyLimiterEngaged': true,
      'fullScaleUnlocked': false,
    };
    if (devices.isNotEmpty) {
      final target = devices.first;
      final outputMessages = <String>[];
      logs = client.events.listen((event) {
        if (event is MpvLogMessageEvent &&
            event.prefix.startsWith('ao/wasapi')) {
          final line = event.text.trim();
          if (RegExp(
            r'exclusive|shared|format|samplerate|initializ',
            caseSensitive: false,
          ).hasMatch(line)) {
            outputMessages.add(line);
          }
        }
      });
      client.requestLogMessages('debug');
      final beforeSwitch = client.getPropertyDouble('time-pos')!;
      await audio.selectAudioDevice(target.name);
      await until(
        () =>
            client.getPropertyString('audio-device') == target.name &&
            client.getPropertyString('current-ao') == 'wasapi' &&
            client.getPropertyInt64('audio-out-params/samplerate') != null &&
            (client.getPropertyDouble('time-pos') ?? 0) > beforeSwitch + 0.5,
        '显式 WASAPI 端点切换后未恢复真实播放',
      );
      expect(engine.activeNativeClient, same(client));
      expect(engine.physicalMediaEpoch, physicalEpoch);
      expect(engine.mainStreamLease?.leaseToken, leaseToken);
      expect(audio.snapshot.audiophilePlan.safetyLimiterEngaged, isTrue);
      expect(
        audio.snapshot.audiophileSafetyState.allowFullScaleBypass,
        isFalse,
      );
      final switched = captureAudioRouteEvidence(client);
      // 仅记录设备序号，避免日志外泄系统端点 GUID。
      switched['device'] = 'explicit-wasapi-endpoint-1';
      evidence['switched'] = switched;
      evidence['nativeWasapiMessageCount'] = outputMessages.length;
      evidence['nativeExclusiveMessageCount'] = outputMessages
          .where((line) => line.toLowerCase().contains('exclusive'))
          .length;
      evidence['sameNativeClientAndLease'] = true;
      await audio.selectAudioDevice('auto');
      final beforeRestore = client.getPropertyDouble('time-pos')!;
      await until(
        () =>
            client.getPropertyString('audio-device') == 'auto' &&
            client.getPropertyString('current-ao') == 'wasapi' &&
            (client.getPropertyDouble('time-pos') ?? 0) > beforeRestore + 0.5,
        '恢复默认音频端点后未恢复播放',
      );
      evidence['restored'] = captureAudioRouteEvidence(client);
    } else {
      evidence['endpointSwitchBlocked'] = '未枚举到显式 WASAPI 端点';
    }
    await audio.stopAndClose();
    await until(
      () => bootstrap.streamBridge.activeSessionCount == 0,
      '独占播放退出后远程租约未释放',
    );
    expect(client.isDisposed, isTrue);
    evidence['sessionsAfterClose'] = bootstrap.streamBridge.activeSessionCount;
    return evidence;
  } finally {
    await logs?.cancel();
    if (audio.activeListenable.value) await audio.stopAndClose();
    final restored = preferences.update((_) => original);
    await audio.syncPreferencesFromStore(overridePrefs: restored);
  }
}
