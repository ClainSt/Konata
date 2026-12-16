import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:engine_playback/engine_playback.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/playback_test_fixtures.dart';

class _RetryNativeClient extends FakeLibMpvClient {
  final failure = StateError('模拟原生销毁未开始');
  final retryStarted = Completer<void>();
  final allowDispose = Completer<void>();
  int calls = 0;

  @override
  Future<void> dispose() async {
    if (++calls == 1) throw failure;
    retryStarted.complete();
    await allowDispose.future;
    await super.dispose();
  }
}

class _ClosingNativeClient extends FakeLibMpvClient {
  final started = Completer<void>();
  final finish = Completer<void>();
  Future<void>? closing;

  @override
  Future<void> dispose() => closing ??= _terminate();

  Future<void> _terminate() async {
    await super.dispose();
    started.complete();
    await finish.future;
  }
}

void main() {
  group('UnifiedPlaybackEngine 四维代数隔离、租约与熔断器', () {
    test('CUE 跨轨与音频路由重载均不中断物理媒体代数与主流租约', () {
      final engine = UnifiedPlaybackEngine();
      final instId = engine.attachNativeInstance();
      final mediaEpoch = engine.beginPhysicalMedia(nativeInstanceId: instId);
      engine.bindPlaylistEntryId(7);
      engine.bindMainStreamLease('lease-main-1');
      engine.bindPrefetchStreamLease('lease-prefetch-2', playlistEntryId: 8);

      final subToken = engine.acquireTaskToken(PlaybackTaskDomain.rawSubtitleFetch);
      final cloudToken = engine.acquireTaskToken(PlaybackTaskDomain.cloudSubset);
      final lyricToken = engine.acquireTaskToken(PlaybackTaskDomain.lyricLookup);
      final colorToken = engine.acquireTaskToken(PlaybackTaskDomain.artworkColor);

      engine.cancelTaskDomain(PlaybackTaskDomain.cloudSubset);
      expect(engine.isTaskAlive(cloudToken), isFalse);
      expect(engine.isTaskAlive(subToken), isTrue);
      expect(engine.isTaskAlive(lyricToken), isTrue);
      expect(engine.isTaskAlive(colorToken), isTrue);

      final prevAo = engine.audioOutputEpoch;
      engine.advanceAudioOutputRoute();
      expect(engine.audioOutputEpoch, prevAo + 1);
      expect(engine.physicalMediaEpoch, mediaEpoch);
      expect(engine.mainStreamLease?.leaseToken, 'lease-main-1');
      expect(engine.prefetchStreamLease?.leaseToken, 'lease-prefetch-2');

      final prevLogical = engine.logicalTrackEpoch;
      engine.advanceLogicalTrack();
      expect(engine.logicalTrackEpoch, prevLogical + 1);
      expect(engine.physicalMediaEpoch, mediaEpoch);
      expect(engine.mainStreamLease?.leaseToken, 'lease-main-1');
      expect(engine.isTaskAlive(lyricToken), isFalse);
      expect(engine.isTaskAlive(subToken), isTrue);

      final retiredMain = engine.promotePrefetchLeaseToMain(playlistEntryId: 8);
      expect(retiredMain, 'lease-main-1');
      expect(engine.mainStreamLease?.leaseToken, 'lease-prefetch-2');
      expect(engine.prefetchStreamLease, isNull);
      expect(
        engine.matchesPhysicalEvent(physicalMediaEpoch: mediaEpoch, nativeInstanceId: instId, playlistEntryId: 7),
        isFalse,
      );
    });

    test('连续 3 个物理坏文件熔断：FILE_LOADED 不清零，仅手动点选或有效进展清零', () {
      final engine = UnifiedPlaybackEngine();
      engine.beginPhysicalMedia();

      engine.recordFileLoaded();
      expect(engine.recordPhysicalMediaFailure(), isFalse);
      expect(engine.consecutiveBadFiles, 1);

      engine.beginPhysicalMedia();
      engine.recordFileLoaded();
      expect(engine.recordEffectiveProgress(audioAdvancedMs: 300), isFalse);
      expect(engine.recordPhysicalMediaFailure(), isFalse);
      expect(engine.consecutiveBadFiles, 2);

      engine.beginPhysicalMedia();
      engine.recordFileLoaded();
      expect(engine.recordPhysicalMediaFailure(), isTrue);
      expect(engine.isCircuitBreakerTripped, isTrue);

      expect(engine.recordEffectiveProgress(audioAdvancedMs: 500), isTrue);
      expect(engine.consecutiveBadFiles, 0);
      expect(engine.isCircuitBreakerTripped, isFalse);

      engine.recordPhysicalMediaFailure();
      engine.recordPhysicalMediaFailure();
      engine.recordPhysicalMediaFailure();
      expect(engine.isCircuitBreakerTripped, isTrue);
      engine.recordManualSelection();
      expect(engine.consecutiveBadFiles, 0);
      expect(engine.isCircuitBreakerTripped, isFalse);
    });

    for (final fail in [false, true]) {
      test('已停止接收指令的客户端仍须等到原生销毁结束，终止失败为$fail', () async {
        final engine = UnifiedPlaybackEngine();
        final previous = _ClosingNativeClient();
        await engine.acquireExclusiveNativeClient(stage: PlaybackStageKind.video, factoryOverride: () => previous);
        final closing = previous.dispose();
        await previous.started.future;
        expect(previous.isDisposed, isTrue);
        var created = false;
        final pending = engine.acquireExclusiveNativeClient(
          stage: PlaybackStageKind.audio,
          factoryOverride: () {
            created = true;
            return FakeLibMpvClient();
          },
        );
        await Future<void>.delayed(Duration.zero);
        expect(created, isFalse);
        expect(engine.activeNativeClient, same(previous));
        if (fail) {
          final error = StateError('后台终止失败');
          final first = expectLater(closing, throwsA(same(error)));
          final second = expectLater(pending, throwsA(same(error)));
          previous.finish.completeError(error);
          await Future.wait([first, second]);
          await expectLater(engine.releaseNativeClient(previous), throwsA(same(error)));
          expect(created, isFalse);
          expect(engine.activeNativeClient, same(previous));
        } else {
          previous.finish.complete();
          await closing;
          final acquired = await pending;
          expect(created, isTrue);
          await engine.releaseNativeClient(acquired.client);
        }
      });
    }

    test('驱逐失败后必须重试解绑，后续排队申请不得绕过原生独占', () async {
      final engine = UnifiedPlaybackEngine();
      final first = FakeLibMpvClient();
      final second = FakeLibMpvClient();
      final failure = StateError('解绑失败');
      final order = <String>[];
      var attempts = 0;
      await engine.acquireExclusiveNativeClient(
        stage: PlaybackStageKind.video,
        factoryOverride: () => first,
        onEvicted: () async {
          order.add('解绑');
          if (++attempts == 1) throw failure;
        },
      );
      Future<void> replace() async {
        await engine.acquireExclusiveNativeClient(
          stage: PlaybackStageKind.audio,
          factoryOverride: () {
            order.add(first.isDisposed ? '已释放' : '旧客户端仍在');
            return second;
          },
        );
      }

      final rejected = expectLater(replace(), throwsA(same(failure)));
      final retry = replace();
      await rejected;
      await retry;
      expect(order, ['解绑', '解绑', '已释放']);
      expect(engine.activeNativeClient, same(second));
      await engine.releaseNativeClient(second);
      expect(engine.liveNativeClientCount, 0);
    });

    for (final direct in [true, false]) {
      test('原生销毁报错保留所有权并等待重试完成，显式关闭为$direct', () async {
        final engine = UnifiedPlaybackEngine();
        final original = _RetryNativeClient();
        final next = FakeLibMpvClient();
        var evictions = 0;
        await engine.acquireExclusiveNativeClient(
          stage: PlaybackStageKind.video,
          factoryOverride: () => original,
          onEvicted: () async {
            evictions++;
          },
        );
        Future<void> replace() async {
          await engine.acquireExclusiveNativeClient(
            stage: PlaybackStageKind.audio,
            factoryOverride: () {
              expect(original.isDisposed, isTrue);
              return next;
            },
          );
        }

        await expectLater(direct ? engine.releaseNativeClient(original) : replace(), throwsA(same(original.failure)));
        expect(engine.liveNativeClientCount, 1);
        expect(engine.activeNativeClient, same(original));
        final retry = replace();
        await original.retryStarted.future.timeout(const Duration(seconds: 2));
        expect(engine.liveNativeClientCount, 1);
        original.allowDispose.complete();
        await retry;
        expect(original.calls, 2);
        expect(evictions, 1);
        await engine.releaseNativeClient(original);
        expect(engine.activeNativeClient, same(next));
        await engine.releaseNativeClient(next);
      });
    }

    for (final mode in ['重置', '解绑', '迟到的绑定']) {
      test('逻辑$mode不能丢失独占托管的客户端', () async {
        final engine = UnifiedPlaybackEngine();
        final first = FakeLibMpvClient();
        final lateClient = FakeLibMpvClient();
        await engine.acquireExclusiveNativeClient(stage: PlaybackStageKind.video, factoryOverride: () => first);
        if (mode == '重置') {
          engine.resetSession();
        } else {
          engine.bindActiveNativeClient(mode == '解绑' ? null : lateClient, stage: PlaybackStageKind.video);
        }
        final replacement = await engine.acquireExclusiveNativeClient(
          stage: PlaybackStageKind.audio,
          factoryOverride: FakeLibMpvClient.new,
        );
        expect(first.isDisposed, isTrue);
        expect(lateClient.isDisposed, isFalse);
        await engine.releaseNativeClient(replacement.client);
        await lateClient.dispose();
      });
    }

    test('同一播放阶段的旧实例迟到关闭不改变新实例代数和流租约', () {
      final engine = UnifiedPlaybackEngine();
      final first = engine.attachNativeInstance(stage: PlaybackStageKind.video);
      final next = engine.attachNativeInstance(stage: PlaybackStageKind.video);
      final epoch = engine.beginPhysicalMedia(nativeInstanceId: next);
      engine.bindMainStreamLease('new');
      final token = engine.acquireTaskToken(PlaybackTaskDomain.rawSubtitleFetch);
      expect(engine.resetSession(stage: PlaybackStageKind.video, nativeInstanceId: first), isEmpty);
      expect(engine.physicalMediaEpoch, epoch);
      expect(engine.isTaskAlive(token), isTrue);
      expect(engine.resetSession(stage: PlaybackStageKind.video, nativeInstanceId: next), ['new']);
      expect(engine.isTaskAlive(token), isFalse);
    });

    test('挂起后恢复旧编号不会给后续创建的句柄重复发号', () {
      final engine = UnifiedPlaybackEngine();
      final video = engine.attachNativeInstance(stage: PlaybackStageKind.video);
      final audio = engine.attachNativeInstance(stage: PlaybackStageKind.audio);
      engine.resumeOrRebindStage(PlaybackStageKind.video, nativeInstanceId: video);
      expect(engine.nativeInstanceId, video);
      expect(engine.attachNativeInstance(stage: PlaybackStageKind.audio), greaterThan(audio));
    });

    test('重绑或登记其他客户端不得覆盖尚未销毁的原生句柄', () async {
      final engine = UnifiedPlaybackEngine();
      final lease = await engine.acquireExclusiveNativeClient(
        stage: PlaybackStageKind.video,
        factoryOverride: FakeLibMpvClient.new,
      );
      final late = FakeLibMpvClient();
      addTearDown(late.dispose);
      addTearDown(() => engine.releaseNativeClient(lease.client));
      expect(() => engine.attachNativeInstance(stage: PlaybackStageKind.audio, client: late), throwsStateError);
      expect(
        () => engine.resumeOrRebindStage(PlaybackStageKind.audio, nativeInstanceId: 33, client: late),
        throwsStateError,
      );
      expect(engine.activeStage, PlaybackStageKind.video);
      expect(engine.nativeInstanceId, lease.nativeInstanceId);
      expect(engine.activeNativeClient, same(lease.client));
    });

    test('独占唯一 LibMpvClient 互斥托管与暂挂会话重绑隔离', () async {
      final first = FakeLibMpvClient();
      final second = FakeLibMpvClient();
      var evictedFirst = false;

      final engine = UnifiedPlaybackEngine(defaultClientFactory: ({preferredLibraryPath}) => FakeLibMpvClient());

      final lease1 = await engine.acquireExclusiveNativeClient(
        stage: PlaybackStageKind.video,
        factoryOverride: () => first,
        onEvicted: () async {
          evictedFirst = true;
        },
      );
      expect(identical(lease1.client, first), isTrue);
      engine.bindMainStreamLease('video-main-lease');

      final lease2 = await engine.acquireExclusiveNativeClient(
        stage: PlaybackStageKind.audio,
        factoryOverride: () => second,
      );
      expect(evictedFirst, isTrue);
      expect(first.isDisposed, isTrue);
      expect(identical(lease2.client, second), isTrue);
      expect(engine.liveNativeClientCount, equals(1));

      // 视频重新拉起恢复暂挂租约，并验证安全释放后计数清零
      engine.resumeOrRebindStage(PlaybackStageKind.video, nativeInstanceId: lease1.nativeInstanceId);
      expect(engine.mainStreamLease?.leaseToken, equals('video-main-lease'));

      await engine.releaseNativeClient(lease2.client);
      expect(second.isDisposed, isTrue);
      expect(engine.liveNativeClientCount, equals(0));
    });
  });

  group('AudiophileSafetyCoordinator -12 dBFS 安全链与外设热拔出保护', () {
    test('Windows 无活动会话或缺少实际 WASAPI 反馈时不得核验解锁', () async {
      final coordinator = AudiophileSafetyCoordinator(
        engine: UnifiedPlaybackEngine(),
        isWindowsOverride: true,
        isAndroidOverride: false,
      );
      addTearDown(coordinator.dispose);
      const prefs = AudiophileAudioPreferences(qualityConfig: PlaybackQualityConfig(exclusiveAudioOutput: true));
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isFalse);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isFalse);
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      coordinator.attachSession(
        owner: 'video',
        clientProvider: () => client,
        prefsProvider: () => prefs,
        onTransientMuteAndPause: (_) {},
      );
      coordinator.applyToClient(client, prefs: prefs);
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isFalse);
      client.setPropertyFlag('audio-exclusive', true);
      client.setPropertyString('current-ao', 'wasapi');
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isFalse);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isFalse);
      coordinator.setBackendMeterVerified(true, deviceFingerprint: 'win:wasapi-exclusive');
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isTrue);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isTrue);
      coordinator.detachSession('video');
      expect(coordinator.deviceSafetyState.allowFullScaleBypass, isFalse);
    });
    test('非活动会话预览不覆盖正在播放的独占安全计划', () async {
      final coordinator = AudiophileSafetyCoordinator(
        engine: UnifiedPlaybackEngine(),
        isWindowsOverride: true,
        isAndroidOverride: false,
      );
      addTearDown(coordinator.dispose);
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      const active = AudiophileAudioPreferences(qualityConfig: PlaybackQualityConfig(exclusiveAudioOutput: true));
      const idle = AudiophileAudioPreferences();
      AudioSafetyChainPlan? idlePlan;
      coordinator.attachSession(
        owner: 'playing',
        clientProvider: () => client,
        prefsProvider: () => active,
        onTransientMuteAndPause: (_) {},
      );
      coordinator.attachSession(
        owner: 'idle',
        clientProvider: () => null,
        prefsProvider: () => idle,
        onTransientMuteAndPause: (_) {},
        onPlanApplied: (plan) => idlePlan = plan,
      );
      coordinator.applyToClient(client, prefs: active);
      client.setPropertyFlag('audio-exclusive', true);
      client.setPropertyString('current-ao', 'wasapi');
      expect((await coordinator.verifyActiveHardwareRoute(active)).verified, isFalse);
      expect(await coordinator.confirmSessionFullScaleUnlock(active), isFalse);
      coordinator.setBackendMeterVerified(true, deviceFingerprint: 'win:wasapi-exclusive');
      expect((await coordinator.verifyActiveHardwareRoute(active)).verified, isTrue);
      expect(await coordinator.confirmSessionFullScaleUnlock(active), isTrue);
      expect(coordinator.activePlan.routeMode, AudioOutputRouteMode.exclusiveAudioOutput);
      expect(idlePlan?.routeMode, AudioOutputRouteMode.sharedResampled);
      expect(coordinator.compilePlan(idle).routeMode, AudioOutputRouteMode.sharedResampled);
      expect(coordinator.deviceSafetyState.allowFullScaleBypass, isTrue);
      expect(coordinator.activePlan.routeMode, AudioOutputRouteMode.exclusiveAudioOutput);
      await coordinator.reapplyAll(idle);
      expect(coordinator.deviceSafetyState.allowFullScaleBypass, isTrue);
      expect(coordinator.activePlan.routeMode, AudioOutputRouteMode.exclusiveAudioOutput);
      expect(client.stringProps['af'], isEmpty);
    });

    test('Android 无会话、过期核验及撤销失败均不能保留满幅解锁', () async {
      final engine = UnifiedPlaybackEngine();
      final route = FakeAndroidAudioRoutePort();
      final coordinator = AudiophileSafetyCoordinator(
        engine: engine,
        androidRouteBridge: route,
        isWindowsOverride: false,
        isAndroidOverride: true,
      );
      addTearDown(coordinator.dispose);
      addTearDown(route.dispose);
      var prefs = const AudiophileAudioPreferences(androidBitPerfectUsb: true);
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isFalse);
      expect(route.negotiateCallCount, 0);
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      final reasons = <String>[];
      coordinator.attachSession(
        owner: 'audio',
        clientProvider: () => client,
        prefsProvider: () => prefs,
        onTransientMuteAndPause: reasons.add,
      );
      coordinator.applyToClient(client, prefs: prefs);
      final pending = Completer<AndroidBitPerfectNegotiationResult>();
      route.onNegotiate = (enable) => enable
          ? pending.future
          : Future.value(
              const AndroidBitPerfectNegotiationResult(supported: true, engaged: false, operationSucceeded: true),
            );
      final verification = coordinator.verifyActiveHardwareRoute(prefs);
      prefs = const AudiophileAudioPreferences();
      await coordinator.reapplyAll(prefs);
      pending.complete(
        const AndroidBitPerfectNegotiationResult(supported: true, engaged: true, operationSucceeded: true),
      );
      expect((await verification).verified, isFalse);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isFalse);
      route.onNegotiate = null;
      prefs = const AudiophileAudioPreferences(androidBitPerfectUsb: true);
      coordinator.applyToClient(client, prefs: prefs);
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isFalse);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isFalse);
      coordinator.setBackendMeterVerified(true, deviceFingerprint: 'android-usb:Mock USB DAC');
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isTrue);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isTrue);
      prefs = const AudiophileAudioPreferences();
      route.nextNegotiationResult = const AndroidBitPerfectNegotiationResult(
        supported: true,
        engaged: false,
        detail: '系统拒绝撤销',
      );
      await coordinator.reapplyAll(prefs);
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.deviceSafetyState.allowFullScaleBypass, isFalse);
      expect(client.boolProps['mute'], isTrue);
      expect(client.boolProps['pause'], isTrue);
      expect(reasons, contains('android_usb_route_unconfirmed'));
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isFalse);
    });
    test('控制器仍登记但解码实例已释放时撤销 USB 路由，不等待旧协商', () async {
      final engine = UnifiedPlaybackEngine();
      final route = FakeAndroidAudioRoutePort();
      final coordinator = AudiophileSafetyCoordinator(
        engine: engine,
        androidRouteBridge: route,
        isWindowsOverride: false,
        isAndroidOverride: true,
      );
      addTearDown(route.dispose);
      addTearDown(coordinator.dispose);
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      LibMpvClient? activeClient = client;
      const prefs = AudiophileAudioPreferences(androidBitPerfectUsb: true);
      coordinator.attachSession(
        owner: 'audio',
        clientProvider: () => activeClient,
        prefsProvider: () => prefs,
        onTransientMuteAndPause: (_) {},
      );
      coordinator.applyToClient(client, prefs: prefs);
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isFalse);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isFalse);
      coordinator.setBackendMeterVerified(true, deviceFingerprint: 'android-usb:Mock USB DAC');
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isTrue);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isTrue);

      final pending = Completer<AndroidBitPerfectNegotiationResult>();
      route.onNegotiate = (enable) => enable
          ? pending.future
          : Future.value(
              const AndroidBitPerfectNegotiationResult(supported: true, engaged: false, operationSucceeded: true),
            );
      final oldVerification = coordinator.verifyActiveHardwareRoute(prefs);
      activeClient = null;
      try {
        await coordinator.reapplyAll(prefs).timeout(const Duration(seconds: 2));
        expect(route.lastNegotiateEnable, isFalse);
        expect(coordinator.deviceSafetyState.allowFullScaleBypass, isFalse);
        expect(coordinator.activePlan.safetyLimiterEngaged, isTrue);
      } finally {
        pending.complete(
          const AndroidBitPerfectNegotiationResult(supported: true, engaged: true, operationSucceeded: true),
        );
      }
      expect((await oldVerification).verified, isFalse);
      expect(coordinator.deviceSafetyState.allowFullScaleBypass, isFalse);
    });

    test('未实证后端锁定 -12 dBFS 安全限幅、拔出瞬间静音暂停、重连复归安全上限', () async {
      final engine = UnifiedPlaybackEngine();
      final routePort = FakeAndroidAudioRoutePort();
      var rev = 0;
      final coordinator = AudiophileSafetyCoordinator(
        engine: engine,
        androidRouteBridge: routePort,
        onRevisionChanged: () => rev += 1,
        isWindowsOverride: false,
        isAndroidOverride: true,
      );
      addTearDown(() {
        coordinator.dispose();
        routePort.dispose();
      });

      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      final mutedReasons = <String>[];
      const prefs = AudiophileAudioPreferences(androidBitPerfectUsb: true);

      coordinator.attachSession(
        owner: 'audio-stage',
        clientProvider: () => client,
        prefsProvider: () => prefs,
        onTransientMuteAndPause: mutedReasons.add,
        sampleRateProvider: () => 96000,
      );

      final lockedPlan = coordinator.applyToClient(client, prefs: prefs);
      expect(lockedPlan.safetyLimiterEngaged, isTrue);
      expect(client.stringProps['af'], equals(AudiophileSafetyPolicy.postDspSafetyLimiterFilter));

      // 未获实证前拒绝强行解锁满幅
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isFalse);

      // 完成 Android USB DAC 实证并二次确认解锁
      expect((await coordinator.verifyActiveHardwareRoute(prefs)).verified, isFalse);
      coordinator.setBackendMeterVerified(true, deviceFingerprint: 'android-usb:Mock USB DAC');
      final verifyRes = await coordinator.verifyActiveHardwareRoute(prefs);
      expect(verifyRes.verified, isTrue);
      expect(await coordinator.confirmSessionFullScaleUnlock(prefs), isTrue);
      expect(coordinator.activePlan.safetyLimiterEngaged, isFalse);
      expect(client.stringProps['af'], isEmpty);

      // 模拟耳机/DAC 拔出瞬间静音并暂停，且随后插入新设备恢复安全门锁
      routePort.triggerRemoved('usb_unplugged');
      expect(client.boolProps['mute'], isTrue);
      expect(client.boolProps['pause'], isTrue);
      expect(mutedReasons, equals(['usb_unplugged']));

      routePort.triggerAdded('new_usb_dac');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(coordinator.deviceSafetyState.allowFullScaleBypass, isFalse);
      expect(rev, greaterThanOrEqualTo(2));
    });
  });

  group('SubtitleMemoryEngine 并发零反写、SHA-1 去重与 OpenCC 回收', () {
    late Directory tempRoot;
    const positionedAss = r'''[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080
[V4+ Styles]
Format: Name, Fontname, Alignment, MarginL, MarginR, MarginV
Style: Default,Arial,2,10,10,20
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\pos(960,1032)}這個動畫真好看
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\pos(100,80)}看板
''';

    void verifyMounted(String command) {
      expect(command, startsWith('memory://[Script Info]'));
      expect(command, contains('Default,,0,0,48,,'));
      expect(command, isNot(contains(r'\pos(960,1032)')));
      expect(command, contains(r'{\pos(100,80)}看板'));
    }

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('konata_sub_mem_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('大字幕经繁转简和离线调轴后才换算定位，摘要对应最终内存轨，反复选择不重挂', () async {
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      final engine = SubtitleMemoryEngine(clientSupplier: () => client);
      addTearDown(engine.dispose);
      final source = utf8.encode('$positionedAss;${'x' * (65 * 1024)}\n');
      final intent = AuthoritativeSubtitleIntent(
        primary: SubtitleSlotRequest.memory(
          loadBytes: () async => source,
          fileName: 'episode.ass',
          openCcMode: SubtitleOpenCcMode.toSimplified,
          timelineTransform: const SubtitleTimelineTransform(offsetSeconds: 2),
        ),
      );
      final result = await engine.applyIntent(intent);
      expect(result.applied, isTrue);
      final command = client.commands.singleWhere((cmd) => cmd.first == 'sub-add')[1];
      verifyMounted(command);
      expect(command, contains('这个动画真好看'));
      expect(command, contains('0:00:03.00,0:00:05.00'));
      expect(result.primaryContentSha1, sha1.convert(utf8.encode(command.substring('memory://'.length))).toString());
      expect((await engine.applyIntent(intent)).usedCachedMemoryTrack, isTrue);
      expect(client.commands.where((cmd) => cmd.first == 'sub-add'), hasLength(1));
    });

    test('原文和子集轨仅在内存换算定位，上传、字库提取、查缓存和原文件不受影响', () async {
      final file = File(p.join(tempRoot.path, 'episode.ass'))..writeAsStringSync(positionedAss);
      final subset = '$positionedAss[Fonts]\nfontname: font.ttf\n${'A' * (65 * 1024)}\n';
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      String? uploaded;
      String? ingested;
      String? lookup;
      final engine = SubtitleMemoryEngine(
        clientSupplier: () => client,
        cloudSubsetTransform: (text) async {
          uploaded = text;
          return subset;
        },
        onAssContentPrepared: (text) async => ingested = text,
      );
      addTearDown(engine.dispose);
      final result = await engine.mountDiscoveredExternalSubtitles(
        textSubtitlePaths: [file.path],
        trackMemory: const CrossEpisodeTrackMemory(),
        trackPreferences: const TrackPreferences(),
        readCachedSubset: (path, text) async {
          lookup = text;
          return (content: subset, fontsDir: null, selected: true, isValid: () => true);
        },
      );
      expect(result.applied, isTrue);
      expect(lookup, positionedAss);
      expect(uploaded, isNull);
      expect(engine.isCloudSubsetTrackId(result.primaryTrackId!), isTrue);
      final originalId = engine.lookupOriginalTrackIdForSourcePath(file.path);
      expect(originalId, isNotNull);
      expect(originalId, isNot(result.primaryTrackId));
      final mounted = client.commands.where((cmd) => cmd.first == 'sub-add').toList();
      expect(mounted, hasLength(2));
      verifyMounted(mounted.first[1]);
      verifyMounted(mounted.last[1]);
      expect(mounted.last[1], endsWith(subset.substring(positionedAss.length)));

      final online = await engine.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(localFilePath: file.path, enableCloudSubset: true),
        ),
      );
      expect(uploaded, positionedAss);
      expect(ingested, subset);
      expect(online.cloudSubsetApplied, isTrue);
      expect(online.usedCachedMemoryTrack, isTrue);
      expect(online.primaryTrackId, result.primaryTrackId);
      expect(client.commands.where((cmd) => cmd.first == 'sub-add'), hasLength(2));
      expect(file.readAsStringSync(), positionedAss);
    });

    test('后台解码大外挂后仍用原文查缓存，期间切集不再挂载旧轨', () async {
      final source = '$positionedAss;${'x' * (65 * 1024)}\n';
      final file = File(p.join(tempRoot.path, 'large.ass'))..writeAsStringSync(source);
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      final engine = SubtitleMemoryEngine(clientSupplier: () => client);
      addTearDown(engine.dispose);
      String? lookup;
      final result = await engine.mountDiscoveredExternalSubtitles(
        textSubtitlePaths: [file.path],
        trackMemory: const CrossEpisodeTrackMemory(),
        trackPreferences: const TrackPreferences(),
        readCachedSubset: (path, text) async {
          lookup = text;
          engine.resetForPhysicalMediaEpoch();
          return null;
        },
      );
      expect(lookup, source);
      expect(result.staleAborted, isTrue);
      expect(client.commands, isEmpty);
      expect(client.propWrites, isEmpty);
    });

    test('非 ASS 文本即使包含完整定位示例也保持原文', () async {
      final client = FakeLibMpvClient()..initialize();
      addTearDown(client.dispose);
      final engine = SubtitleMemoryEngine(clientSupplier: () => client);
      addTearDown(engine.dispose);
      const text = 'WEBVTT\n\n00:00:01.000 --> 00:00:04.000\n$positionedAss';
      final result = await engine.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(fileName: 'example.vtt', loadBytes: () async => utf8.encode(text)),
        ),
      );
      expect(result.applied, isTrue);
      expect(client.commands.singleWhere((cmd) => cmd.first == 'sub-add')[1], 'memory://$text');
    });

    test('换轨在途关字幕、改延迟或切集时 0 反写，正常注入零改 sub-codepage 并原子归零 sub-delay', () async {
      final fakeClient = FakeLibMpvClient()..initialize();
      addTearDown(fakeClient.dispose);
      final unifiedEngine = UnifiedPlaybackEngine();
      unifiedEngine.beginPhysicalMedia();
      final memEngine = SubtitleMemoryEngine(clientSupplier: () => fakeClient, playbackEngine: unifiedEngine);

      final sampleAssBytes = Uint8List.fromList(
        utf8.encode('''
[Script Info]
ScriptType: v4.00+
[Events]
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,這個動畫真好看
'''),
      );

      // 场景 A：换轨在途关闭字幕 -> 过时任务 0 写回
      final gateA = Completer<Uint8List>();
      final inflightA = memEngine.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(
            loadBytes: () => gateA.future,
            fileName: 'ep01.ass',
            openCcMode: SubtitleOpenCcMode.toSimplified,
          ),
        ),
      );
      final disableRes = await memEngine.applyIntent(const AuthoritativeSubtitleIntent.disable());
      expect(disableRes.applied, isTrue);
      expect(fakeClient.stringProps['sid'], equals('no'));

      final cmdCountAfterDisable = fakeClient.commands.length;
      final writeCountAfterDisable = fakeClient.propWrites.length;
      gateA.complete(sampleAssBytes);
      final staleResA = await inflightA;
      expect(staleResA.applied, isFalse);
      expect(staleResA.staleAborted, isTrue);
      expect(fakeClient.commands.length, equals(cmdCountAfterDisable));
      expect(fakeClient.propWrites.length, equals(writeCountAfterDisable));

      // 场景 B：正常离线调轴 + 繁转简直注
      fakeClient.doubleProps['sub-delay'] = 2.4;
      final okRes = await memEngine.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(
            loadBytes: () async => sampleAssBytes,
            fileName: 'ep02.ass',
            displayTitle: 'EP02 简中重映射',
            openCcMode: SubtitleOpenCcMode.toSimplified,
            timelineTransform: const SubtitleTimelineTransform(offsetSeconds: 2.0),
          ),
        ),
      );
      expect(okRes.applied, isTrue);
      expect(okRes.zeroedInstantSubDelay, isTrue);
      expect(fakeClient.doubleProps['sub-delay'], equals(0.0));
      expect(fakeClient.propWrites.any((w) => w.name == 'sub-codepage'), isFalse);
      final subAddCmd = fakeClient.commands.last;
      expect(subAddCmd[0], equals('sub-add'));
      expect(subAddCmd[1], startsWith('memory://'));
      expect(subAddCmd[1], contains('这个动画真好看'));
      expect(subAddCmd[1], contains('0:00:03.00,0:00:05.00'));

      // 同内容二次提交命中 SHA-1 去重
      final cmdBeforeReuse = fakeClient.commands.length;
      final reuseRes = await memEngine.applyIntent(
        AuthoritativeSubtitleIntent(
          primary: SubtitleSlotRequest.memory(
            loadBytes: () async => sampleAssBytes,
            fileName: 'ep02.ass',
            displayTitle: 'EP02 简中重映射',
            openCcMode: SubtitleOpenCcMode.toSimplified,
            timelineTransform: const SubtitleTimelineTransform(offsetSeconds: 2.0),
          ),
        ),
      );
      expect(reuseRes.usedCachedMemoryTrack, isTrue);
      expect(fakeClient.commands.length, equals(cmdBeforeReuse));
    });

    test('反复切换 OpenCC 模式自动回收旧派生轨，轨道列表恒定无重复', () async {
      final chsFile = File(p.join(tempRoot.path, 'Ep01.chs.ass'))
        ..writeAsStringSync('''
[Script Info]
ScriptType: v4.00+
[Events]
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,我穿越了，这个动画真好看
''');
      final fakeClient = FakeLibMpvClient()..initialize();
      addTearDown(fakeClient.dispose);
      final unifiedEngine = UnifiedPlaybackEngine();
      unifiedEngine.beginPhysicalMedia();
      final memEngine = SubtitleMemoryEngine(clientSupplier: () => fakeClient, playbackEngine: unifiedEngine);

      final mountRes = await memEngine.mountDiscoveredExternalSubtitles(
        textSubtitlePaths: [chsFile.path],
        trackMemory: const CrossEpisodeTrackMemory(),
        trackPreferences: const TrackPreferences(),
      );
      expect(mountRes.applied, isTrue);

      for (var i = 0; i < 3; i++) {
        await memEngine.applyIntent(
          AuthoritativeSubtitleIntent(
            primary: SubtitleSlotRequest.memory(
              localFilePath: chsFile.path,
              fileName: p.basename(chsFile.path),
              displayTitle: 'Ep01 [繁]',
              openCcMode: SubtitleOpenCcMode.toTraditional,
            ),
          ),
        );
        await memEngine.applyIntent(
          AuthoritativeSubtitleIntent(
            primary: SubtitleSlotRequest.memory(
              localFilePath: chsFile.path,
              fileName: p.basename(chsFile.path),
              displayTitle: 'Ep01 [原]',
              openCcMode: SubtitleOpenCcMode.none,
            ),
          ),
        );
      }

      // 派生轨经过清理后保持有界不无限累加
      expect(fakeClient.tracks.length, lessThanOrEqualTo(2));
    });
  });
}
