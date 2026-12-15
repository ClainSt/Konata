import 'dart:convert';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'test_fakes.dart';

void main() {
  late KonataDatabaseBundle db;
  late ScopedPrefsStore store;
  late AudioPlaybackPreferences prefsRepo;
  late UnifiedPlaybackEngine engine;
  late AudiophileSafetyCoordinator safetyCoordinator;
  late List<FakeLibMpvClient> spawnedClients;

  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    final source = makeTestSource();
    db.library.mediaSources.upsert(
      MediaSourceRecord(
        id: source.id,
        kind: source.kind,
        label: source.label,
        location: source.location,
      ),
    );
    db.library.works.upsert(makeTestWork());
    db.library.works.upsert(makeTestWork(id: 'other'));
    db.library.mediaVariants.upsert(
      makeTestCdVariant(id: 'v1', relativePath: 'CD/01. Track A.flac'),
    );
    db.library.mediaVariants.upsert(
      makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Track B.flac'),
    );
    db.library.mediaVariants.upsert(
      makeTestCdVariant(
        id: 'v3',
        workId: 'other',
        relativePath: 'CD/02. Track B.flac',
      ),
    );
    store = ScopedPrefsStore(db.userState);
    prefsRepo = AudioPlaybackPreferences(store: store);
    engine = UnifiedPlaybackEngine();
    safetyCoordinator = AudiophileSafetyCoordinator(
      engine: engine,
      isWindowsOverride: true,
    );
    spawnedClients = <FakeLibMpvClient>[];
  });

  tearDown(() async {
    await db.close();
  });

  AudioPlaybackController createController({
    LyricDisplayPort? lyricPort,
    PlaybackHostWindowPort windowPort = const NoopPlaybackHostWindowPort(),
  }) {
    final files = <String, Uint8List>{
      'CD/01. Track A.flac': Uint8List.fromList([1, 2, 3]),
      'CD/02. Track B.flac': Uint8List.fromList([4, 5, 6]),
    };
    return AudioPlaybackController(
      preferences: prefsRepo,
      assets: AudioPlaybackAssets(),
      engine: engine,
      safetyCoordinator: safetyCoordinator,
      gatewayFactory: FakeGatewayFactory(files),
      streamBridge: FakeStreamBridge(),
      windowPort: windowPort,
      lyricPort: lyricPort,
      database: db,
      isWindowsOverride: true,
      mpvClientFactoryOverride: () {
        final client = FakeLibMpvClient();
        spawnedClients.add(client);
        return client;
      },
    );
  }

  Future<AudioPlaybackController> startTwoTracks() async {
    final controller = createController();
    addTearDown(controller.dispose);
    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. Track A.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Track B.flac'),
      ],
      sources: [makeTestSource()],
    );
    final mpv = spawnedClients.single;
    mpv.emitDuration(200);
    mpv.emitTimePos(12);
    await pumpEventQueue();
    mpv.emitTimePos(18);
    await pumpEventQueue();
    expect(controller.currentTrackPositionSeconds, 18);
    return controller;
  }

  for (final replaceAlbum in [false, true]) {
    test('手动切换曲目或专辑在定时器间隔内保留上一曲的最新位置，更换专辑 $replaceAlbum', () async {
      final controller = await startTwoTracks();
      final dao = db.userState.playbackRecords;
      expect(dao.listRecent().single.positionSeconds, 12);
      if (replaceAlbum) {
        await controller.playCdCollection(
          work: makeTestWork(id: 'other'),
          variants: [
            makeTestCdVariant(
              id: 'v3',
              workId: 'other',
              relativePath: 'CD/02. Track B.flac',
            ),
          ],
          sources: [makeTestSource()],
        );
      } else {
        await controller.next();
      }
      final previous = dao.listRecent().single;
      expect(previous.variantId, VariantId('v1'));
      expect(previous.positionSeconds, 18);
      expect(previous.isCompleted, isFalse);
      expect(
        controller.snapshot.currentItem!.variantId,
        VariantId(replaceAlbum ? 'v3' : 'v2'),
      );
    });
  }

  test('同步导入的音频断点继续播放后保留原主键和规范键，不额外产生一条历史', () async {
    final dao = db.userState.playbackRecords;
    dao.upsert(
      PlaybackRecordEntity(
        id: 'imported',
        canonicalKey: 'playback::music::audio::tracka::t1',
        workId: makeTestWork().id,
        episodeId: EpisodeId('cd::v1'),
        variantId: VariantId('v1'),
        playedAtMs: 200,
        durationSeconds: 200,
        positionSeconds: 10,
      ),
    );
    final controller = await startTwoTracks();
    await controller.setPlaying(false);
    final record = dao.listRecent().single;
    expect(record.id, 'imported');
    expect(record.canonicalKey, 'playback::music::audio::tracka::t1');
    expect(record.positionSeconds, 18);
  });

  test('空专辑不能让旧曲在播放器已消失后继续出声', () async {
    final controller = await startTwoTracks();
    final mpv = spawnedClients.single;
    await controller.playCdCollection(
      work: makeTestWork(id: 'other'),
      variants: const [],
      sources: [makeTestSource()],
    );
    expect(controller.activeListenable.value, isTrue);
    expect(controller.snapshot.errorMessage, contains('保留当前曲目'));
    expect(controller.snapshot.currentItem!.variantId, VariantId('v1'));
    await controller.setPlaying(false);
    expect(mpv.getPropertyFlag('pause'), isTrue);
    expect(
      db.userState.playbackRecords.listRecent().single.positionSeconds,
      18,
    );
  });

  test('系统闪避不写入音量偏好、不解除静音，恢复采用最新用户音量', () async {
    final controller = createController();
    addTearDown(controller.dispose);
    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. Track A.flac'),
      ],
      sources: [makeTestSource()],
    );
    final mpv = spawnedClients.single;
    await controller.setVolume(40);
    controller.setAudioFocusDucked(true);
    expect(mpv.getPropertyDouble('volume'), 12);
    expect(prefsRepo.read().defaultVolume, 40);
    expect(controller.snapshot.volume, 40);
    await controller.setVolume(20);
    expect(mpv.getPropertyDouble('volume'), 6);
    await controller.toggleMute();
    controller.setAudioFocusDucked(false);
    expect(mpv.getPropertyFlag('mute'), isTrue);
    expect(prefsRepo.read().isMuted, isTrue);
    await controller.toggleMute();
    expect(mpv.getPropertyDouble('volume'), 20);
  });

  test('独占直通默认强制开启 -12 dBFS 限幅链，仅经实证与会话二次解锁后才旁路且支持随时重锁', () async {
    prefsRepo.update(
      (p) => p.copyWith(
        exclusiveAudioOutput: true,
        audiophileSafetyLimiterEnabled: true,
      ),
    );
    final controller = createController();
    addTearDown(controller.dispose);

    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. Track A.flac'),
      ],
      sources: [makeTestSource()],
    );

    final mpv = spawnedClients.single;
    expect(controller.snapshot.audiophilePlan.safetyLimiterEngaged, isTrue);
    expect(
      mpv.currentAf,
      contains(AudiophileSafetyPolicy.postDspSafetyLimiterFilter),
    );

    // 未检测前不可借解锁操作隐式通过核验或修改持久化门锁。
    final denied = await controller.confirmFullScaleUnlock();
    expect(denied.safetyLimiterEngaged, isTrue);
    expect(
      controller.snapshot.audiophileSafetyState.allowFullScaleBypass,
      isFalse,
    );
    expect(prefsRepo.read().audiophileSafetyLimiterEnabled, isTrue);
    // 执行硬件实证并用户显式确认解锁当次会话满幅直通。
    final detected = await controller.verifyAudiophileHardwareRoute();
    expect(detected.verified, isFalse);
    safetyCoordinator.setBackendMeterVerified(
      true,
      deviceFingerprint: detected.deviceFingerprint,
    );
    final verifyResult = await controller.verifyAudiophileHardwareRoute();
    expect(verifyResult.verified, isTrue);
    final unlockedPlan = await controller.confirmFullScaleUnlock();
    expect(unlockedPlan.safetyLimiterEngaged, isFalse);
    expect(mpv.currentAf, isEmpty);
    expect(
      controller.snapshot.audiophileSafetyState.allowFullScaleBypass,
      isTrue,
    );
    expect(prefsRepo.read().audiophileSafetyLimiterEnabled, isTrue);

    // 重新开启安全限幅或发生外设拔出热插拔时，应立即恢复 -12 dBFS 上限。
    await controller.setAudiophileSafetyLimiterEnabled(true);
    expect(controller.snapshot.audiophilePlan.safetyLimiterEngaged, isTrue);
    expect(
      mpv.currentAf,
      contains(AudiophileSafetyPolicy.postDspSafetyLimiterFilter),
    );

    safetyCoordinator.handleExternalDeviceRemoved('usb_unplugged');
    await pumpEventQueue();
    expect(controller.playingListenable.value, isFalse);
    expect(mpv.getPropertyFlag('mute'), isTrue);
    expect(mpv.getPropertyFlag('pause'), isTrue);
  });

  test('存在正向回放增益 DSP 时，-12 dBFS 限幅器必须位于滤镜链最末端且透传下发参数', () async {
    prefsRepo.update(
      (p) => p.copyWith(
        replayGainMode: AudioReplayGainMode.track,
        replayGainPreampDb: 4.5,
      ),
    );
    final controller = createController();
    addTearDown(controller.dispose);

    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. Track A.flac'),
      ],
      sources: [makeTestSource()],
    );

    final mpv = spawnedClients.single;
    expect(mpv.getPropertyString('replaygain'), 'track');
    expect(mpv.getPropertyDouble('replaygain-preamp'), closeTo(4.5, 0.01));
    final originalFilters = mpv.currentAf;
    expect(originalFilters, contains('volume=4.5dB'));
    await safetyCoordinator.reapplyAll(
      prefsRepo.read().toAudiophilePreferences(),
    );
    expect(mpv.currentAf, originalFilters);
    safetyCoordinator.handleExternalDeviceChanged('new-output');
    expect(mpv.currentAf, originalFilters);
    safetyCoordinator.handleExternalDeviceRemoved('unplugged');
    expect(mpv.currentAf, originalFilters);
    expect(mpv.getPropertyFlag('mute'), isTrue);
    expect(mpv.getPropertyFlag('pause'), isTrue);
    expect(controller.snapshot.audiophilePlan.safetyLimiterEngaged, isTrue);
    expect(
      mpv.currentAf,
      endsWith(AudiophileSafetyPolicy.postDspSafetyLimiterFilter),
    );
  });

  test('接入 LyricDisplayPort 时仅在切歌/停播低频同步且暂停或隐藏时释放高频位置监听', () async {
    final spyLyrics = SpyLyricDisplayPort();
    final spyWindow = SpyHostWindowPort();
    final controller = createController(
      lyricPort: spyLyrics,
      windowPort: spyWindow,
    );
    addTearDown(controller.dispose);

    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. Track A.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Track B.flac'),
      ],
      sources: [makeTestSource()],
    );

    final mpv = spawnedClients.single;
    expect(spyLyrics.resolvedQueries.length, 1);
    expect(spyLyrics.resolvedQueries.single.title, 'Track A');
    expect(spyLyrics.prefetchedBatches.length, 1);
    expect(spyLyrics.prefetchedBatches.single.single.title, 'Track B');
    expect(mpv.isObserving('time-pos'), isTrue);

    // 连续推送多次播放进度仅触发叶子 ValueNotifier，严禁再次调用歌词端口 resolveForTrack。
    mpv.emitDuration(200.0);
    for (var s = 1; s <= 10; s++) {
      mpv.emitTimePos(s.toDouble());
    }
    await pumpEventQueue();
    expect(spyLyrics.resolvedQueries.length, 1);
    expect(controller.positionListenable.value.inSeconds, 10);
    expect(spyLyrics.lyricPosition.inSeconds, 10);
    await controller.seekToTrackPosition(const Duration(seconds: 19));
    expect(spyLyrics.lyricPosition.inSeconds, 19);
    await controller.seekToTrackPosition(const Duration(seconds: 3));
    expect(spyLyrics.lyricPosition.inSeconds, 3);

    // 暂停或舞台隐藏时立刻退订底层 `time-pos` 观察。
    await controller.setPlaying(false);
    expect(mpv.isObserving('time-pos'), isFalse);
    expect(spyLyrics.lyricPlaying, isFalse);

    // 切换至下一曲时再次低频触发歌词解析。
    await controller.next();
    expect(spyLyrics.resolvedQueries.length, 2);
    expect(spyLyrics.resolvedQueries.last.title, 'Track B');

    // 切换桌面迷你置顶窗应通过窗口抽象端口调用。
    await controller.setDesktopMiniWindow(true);
    expect(spyWindow.enterMiniCount, 1);

    // 结束会话应清理歌词端口、写回 cd:: 历史记录并退出桌面小窗。
    await controller.stopAndClose();
    expect(spyLyrics.clearCount, greaterThanOrEqualTo(1));
    expect(spyWindow.exitMiniCount, 1);

    final latestHistory = db.userState.playbackRecords.findLatestByWork(
      WorkId('work_cd_1'),
    );
    expect(latestHistory, isNotNull);
    expect(latestHistory!.isAudioRecord, isTrue);
  });

  test('lyricPort 为 null 时全流程启播、切歌、定位与停播优雅降级零报错', () async {
    final controller = createController(lyricPort: null);
    addTearDown(controller.dispose);

    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. Track A.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Track B.flac'),
      ],
      sources: [makeTestSource()],
    );

    expect(controller.snapshot.isActive, isTrue);
    await controller.seekRelativeTrackSeconds(15.0);
    await controller.next();
    await controller.setPlaying(false);
    await controller.stopAndClose();
    expect(controller.snapshot.isActive, isFalse);
  });

  test('普通 FLAC 与 mpv 解复用标签补全曲目歌手/专辑/时长并重新触发歌词匹配', () async {
    final out = BytesBuilder();
    out.add(ascii.encode('fLaC'));
    final streamInfo = Uint8List(34);
    const sr = 96000;
    const totalSamples = sr * 193;
    streamInfo[10] = (sr >> 12) & 0xFF;
    streamInfo[11] = (sr >> 4) & 0xFF;
    streamInfo[12] = ((sr & 0x0F) << 4) | 0x02;
    streamInfo[13] = ((totalSamples >> 32) & 0x0F) | (23 << 4);
    streamInfo[14] = (totalSamples >> 24) & 0xFF;
    streamInfo[15] = (totalSamples >> 16) & 0xFF;
    streamInfo[16] = (totalSamples >> 8) & 0xFF;
    streamInfo[17] = totalSamples & 0xFF;
    out.add(<int>[0x00, 0x00, 0x00, 34]);
    out.add(streamInfo);

    final vc = BytesBuilder();
    void u32(int v) => vc.add(<int>[
      v & 0xFF,
      (v >> 8) & 0xFF,
      (v >> 16) & 0xFF,
      (v >> 24) & 0xFF,
    ]);
    final vendor = utf8.encode('konata');
    u32(vendor.length);
    vc.add(vendor);
    const comments = ['TITLE=65535', 'ARTIST=中川翔子', 'ALBUM=65535'];
    u32(comments.length);
    for (final c in comments) {
      final b = utf8.encode(c);
      u32(b.length);
      vc.add(b);
    }
    final vcBytes = vc.takeBytes();
    out.add(<int>[
      0x84,
      (vcBytes.length >> 16) & 0xFF,
      (vcBytes.length >> 8) & 0xFF,
      vcBytes.length & 0xFF,
    ]);
    out.add(vcBytes);

    final spyLyrics = SpyLyricDisplayPort();
    final files = <String, Uint8List>{
      'CD/01. 65535.flac': out.takeBytes(),
      'CD/02. Other.m4a': Uint8List.fromList([0, 0, 0, 8]),
    };
    db.library.mediaVariants.upsert(
      makeTestCdVariant(id: 'v1', relativePath: 'CD/01. 65535.flac'),
    );
    db.library.mediaVariants.upsert(
      makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Other.m4a'),
    );
    final controller = AudioPlaybackController(
      preferences: prefsRepo,
      assets: AudioPlaybackAssets(),
      engine: engine,
      safetyCoordinator: safetyCoordinator,
      gatewayFactory: FakeGatewayFactory(files),
      streamBridge: FakeStreamBridge(),
      windowPort: const NoopPlaybackHostWindowPort(),
      lyricPort: spyLyrics,
      database: db,
      isWindowsOverride: true,
      mpvClientFactoryOverride: () {
        final client = FakeLibMpvClient();
        spawnedClients.add(client);
        return client;
      },
    );
    addTearDown(controller.dispose);

    await controller.playCdCollection(
      work: makeTestWork(),
      variants: [
        makeTestCdVariant(id: 'v1', relativePath: 'CD/01. 65535.flac'),
        makeTestCdVariant(id: 'v2', relativePath: 'CD/02. Other.m4a'),
      ],
      sources: [makeTestSource()],
    );
    await pumpEventQueue();

    expect(controller.snapshot.currentItem?.artist, '中川翔子');
    expect(controller.snapshot.currentItem?.album, '65535');
    expect(controller.currentTrackDurationSeconds, closeTo(193.0, 0.1));
    expect(spyLyrics.resolvedQueries.last.title, '65535');
    expect(spyLyrics.resolvedQueries.last.artist, '中川翔子');
    expect(spyLyrics.resolvedQueries.last.album, '65535');
    expect(spyLyrics.resolvedQueries.last.durationSeconds, closeTo(193.0, 0.1));

    await controller.next();
    final mpv = spawnedClients.single;
    mpv.properties['duration'] = 240.0;
    mpv.properties['metadata/by-key/artist'] = 'ClariS';
    mpv.properties['metadata/by-key/album'] = 'Connect';
    mpv.emitEvent(const MpvFileLoadedEvent());
    await pumpEventQueue();

    expect(controller.snapshot.currentItem?.artist, 'ClariS');
    expect(controller.snapshot.currentItem?.album, 'Connect');
    expect(spyLyrics.resolvedQueries.last.artist, 'ClariS');
    expect(spyLyrics.resolvedQueries.last.durationSeconds, closeTo(240.0, 0.1));
  });
}
