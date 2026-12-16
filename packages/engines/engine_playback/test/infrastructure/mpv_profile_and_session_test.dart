import 'dart:async';
import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_sources/engine_sources.dart' show WorkDetailWarmupService, SubtitleDirectoryIndex;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/playback_test_fixtures.dart';

class _DelayedSurface extends FakeAndroidVideoSurfacePort {
  _DelayedSurface() : super(const AndroidSurfaceDescriptor(wid: 62, width: 1280, height: 720, hdrPeak: 0));

  final queried = Completer<void>();
  final reply = Completer<AndroidSurfaceDescriptor?>();

  @override
  Future<AndroidSurfaceDescriptor?> queryCurrent() async {
    if (current != null) return current;
    if (!queried.isCompleted) queried.complete();
    return reply.future;
  }
}

class _FailOnReleaseSurface extends FakeAndroidVideoSurfacePort {
  _FailOnReleaseSurface() : super(const AndroidSurfaceDescriptor(wid: 62, width: 1280, height: 720, hdrPeak: 0));

  final failure = StateError('模拟表面释放失败');

  @override
  Future<void> releaseSurface() async => throw failure;
}

void main() {
  group('MpvQualityProfile 与容错属性设置测试', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('konata_mpv_profile_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('四档预设正确映射滤波器与硬解选项，WASAPI 独占失败自动退回共享模式', () {
      final mpvDir = Directory(p.join(tempRoot.path, 'userdata', 'mpv'))..createSync(recursive: true);
      final client = FakeLibMpvClient()..failProps.add('audio-exclusive');
      final shaderFile = File(p.join(tempRoot.path, 'test.glsl'))..writeAsStringSync('// 模拟着色器');

      final config = PlaybackQualityConfig(
        preset: VideoQualityPreset.highFidelity,
        outputPipelineMode: VideoOutputPipelineMode.legacyTextureFallback,
        hardwareDecode: true,
        debandEnabled: true,
        exclusiveAudioOutput: true,
        audioResamplerPrecision: 28,
        activeShaderPaths: [shaderFile.path, p.join(tempRoot.path, 'missing.glsl')],
      );

      MpvQualityProfile.applyPreInitVideoOptions(
        client,
        config: config,
        mpvConfigDir: mpvDir,
        screenshotDir: tempRoot,
        isWindowsOverride: true,
        isAndroidOverride: false,
        desktopDelegate: const WindowsMpvProfileDelegate(),
      );

      expect(client.options['vo'], equals('libmpv'));
      expect(client.options['hwdec'], equals('d3d11va,d3d11va-copy,auto-safe'));
      expect(client.options['scale'], equals('ewa_lanczossharp'));
      expect(client.options['cscale'], equals('ewa_lanczos'));
      expect(client.options['fbo-format'], equals('rgb10_a2'));
      expect(client.options['hdr-compute-peak'], equals('no'));
      expect(client.options['cache-pause'], equals('no'));
      expect(client.options['deband'], equals('yes'));
      expect(client.options['audio-swresample-o'], equals('resampler=soxr,precision=28'));
      expect(client.options['glsl-shaders'], equals(shaderFile.path));

      final notices = <String>[];
      MpvQualityProfile.applyPostInitVideoProperties(
        client,
        config: config,
        isWindowsOverride: true,
        desktopDelegate: const WindowsMpvProfileDelegate(),
        onExclusiveFallbackNotice: notices.add,
      );
      expect(notices, hasLength(1));
      expect(notices.single, contains('共享'));

      expect(
        MpvQualityProfile.resolveHwdecValue(
          config: const PlaybackQualityConfig(preset: VideoQualityPreset.softwareFallback),
          isWindows: true,
          isAndroid: false,
        ),
        equals('no'),
      );

      final audioClient = FakeLibMpvClient();
      MpvQualityProfile.applyPreInitAudioOptions(
        audioClient,
        config: config,
        mpvConfigDir: mpvDir,
        isWindowsOverride: true,
      );
      expect(audioClient.options['vid'], equals('no'));
      expect(audioClient.options['vo'], equals('null'));
      expect(audioClient.options['keep-open'], equals('no'));
      expect(audioClient.options['gapless-audio'], equals('weak'));
    });

    test('远程音视频缓冲不足时暂停而非连续欠载，会话复用按媒体源复位', () {
      const config = PlaybackQualityConfig();
      for (final windows in [true, false]) {
        for (final remote in [true, false]) {
          final video = FakeLibMpvClient();
          final audio = FakeLibMpvClient();
          MpvQualityProfile.applyPreInitVideoOptions(
            video,
            config: config,
            mpvConfigDir: tempRoot,
            isRemoteStream: remote,
            isWindowsOverride: windows,
            isAndroidOverride: !windows,
          );
          MpvQualityProfile.applyPreInitAudioOptions(
            audio,
            config: config,
            mpvConfigDir: tempRoot,
            isRemoteStream: remote,
            isWindowsOverride: windows,
          );
          for (final client in [video, audio]) {
            expect(client.options['cache-pause'], remote ? 'yes' : 'no');
            expect(client.options['cache-pause-initial'], 'no');
            MpvQualityProfile.applyRuntimeStreamProfile(
              client,
              isRemoteStream: !remote,
              isAudio: identical(client, audio),
              config: config,
              isAndroidOverride: !windows,
            );
            expect(client.boolProps['cache-pause'], !remote);
          }
        }
      }
    });

    test('移动端视频与纯音频前置配置规避 soxr，字幕样式热更新精准写入属性', () {
      final mpvDir = Directory(p.join(tempRoot.path, 'android_mpv'))..createSync(recursive: true);
      final client = FakeLibMpvClient();

      MpvQualityProfile.applyPreInitVideoOptions(
        client,
        config: const PlaybackQualityConfig(),
        mpvConfigDir: mpvDir,
        screenshotDir: tempRoot,
        isWindowsOverride: false,
        isAndroidOverride: true,
      );
      expect(client.options['vo'], equals('null'));
      expect(client.options['gpu-api'], equals('opengl'));
      expect(client.options['opengl-es'], equals('yes'));
      expect(client.options['audio-swresample-o'], contains('resampler=swr'));
      expect(client.options['audio-swresample-o'], isNot(contains('soxr')));

      final audioClient = FakeLibMpvClient();
      MpvQualityProfile.applyPreInitAudioOptions(
        audioClient,
        config: const PlaybackQualityConfig(),
        mpvConfigDir: mpvDir,
        isWindowsOverride: false,
      );
      expect(audioClient.options['audio-swresample-o'], contains('resampler=swr'));
      expect(audioClient.options['audio-swresample-o'], isNot(contains('soxr')));

      MpvQualityProfile.applyLiveSubtitleStyleUpdate(
        client,
        config: const PlaybackQualityConfig(
          subOverrideMode: SubtitleAssOverrideMode.forceStyle,
          subFontSize: 60,
          subBottomMargin: 32,
        ),
      );
      expect(client.stringProps['sub-ass-override'], equals('force'));
      expect(client.doubleProps['sub-font-size'], equals(60.0));
      expect(client.intProps['sub-margin-y'], equals(32));
      expect(client.boolProps['sub-ass-force-margins'], isTrue);
    });
  });

  group('EmbeddedMpvSession 无 UI 状态流转与安全护栏', () {
    late Directory tempRoot;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('konata_mpv_session_');
    });

    tearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('Hi10P 重配置立即切软解，gpu-next 失败回落 gpu 并推送 renderBackendChanges 流', () async {
      final storage = PortableStorageRootService(overrideRootPath: tempRoot.path);
      final bridge = FakeLocalStreamBridge();
      final client = FakeLibMpvClient()
        ..failStringAssignments.add('vo=gpu-next')
        ..stringProps['video-format'] = 'h264'
        ..stringProps['video-params/profile'] = 'High 10'
        ..stringProps['video-params/pixelformat'] = 'yuv420p10le';
      final notices = <String>[];
      final backends = <String>[];

      final session = EmbeddedMpvSession(
        storageRoot: storage,
        streamBridge: bridge,
        clientFactory: () => client,
        isWindowsOverride: false,
        isAndroidOverride: true,
      )..onNotice = notices.add;
      final backendSub = session.renderBackendChanges.listen(backends.add);
      addTearDown(() async {
        await backendSub.cancel();
        await session.dispose();
      });

      final surface = FakeAndroidVideoSurfacePort(
        const AndroidSurfaceDescriptor(wid: 88, width: 1920, height: 1080, hdrPeak: 1000),
      )..rgb10A2Supported = true;
      addTearDown(surface.dispose);

      const variant = MediaVariantRecord(
        id: VariantId.trusted('v_hi10'),
        workId: WorkId.trusted('w_hi10'),
        sourceId: SourceId.trusted('s_hi10'),
        relativePath: '01_hi10p.mkv',
        fileName: '01_hi10p.mkv',
        fileSize: 2048,
      );

      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(workId: 'w_hi10', variant: variant),
        qualityConfig: const PlaybackQualityConfig(),
        androidSurfaceSupplier: () async => surface,
      );

      await Future<void>.delayed(Duration.zero);
      expect(client.options['egl-output-format'], 'rgb10_a2');
      expect(client.stringProps['vo'], equals('gpu'));
      expect(session.renderBackend, equals('gpu'));
      expect(backends, contains('gpu'));

      client.emitEvent(const MpvFileLoadedEvent());
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(client.stringProps['hwdec'], equals('no'));
      expect(client.stringProps['vd-lavc-threads'], equals('0'));
      expect(session.isUsingSoftwareFallback, isTrue);
      expect(notices.any((m) => m.contains('Hi10P')), isTrue);
      session.applyLiveQualityConfig(const PlaybackQualityConfig(debandEnabled: true));
      await Future<void>.delayed(Duration.zero);
      expect(client.boolProps['deband'], isTrue);
      expect(client.stringProps['hwdec'], 'no');
      expect(session.isUsingSoftwareFallback, isTrue);
      expect(client.commands.any((cmd) => cmd.length == 1 && cmd.first == 'video-reload'), isTrue);
    });

    for (final action in ['自动', '手动', '切集', '切轨', '失败']) {
      test('回环外挂音轨异步挂载，在回执前释放事件循环并隔离旧选择（$action）', () async {
        final client = _GatedAudioClient();
        final gateway = _AudioSidecarGateway();
        final session = EmbeddedMpvSession(
          storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
          streamBridge: _SidecarPrivacyBridge(),
          gatewayFactory: gateway,
          logStore: _SidecarPrivacyLog(),
          clientFactory: () => client,
          isWindowsOverride: true,
          isAndroidOverride: false,
        );
        addTearDown(session.dispose);
        const request = EmbeddedVideoLoadRequest(
          workId: 'synthetic-sidecar-work',
          source: MediaSourceView(
            id: SourceId.trusted('synthetic-source'),
            kind: MediaSourceKind.webdav,
            label: '合成只读源',
            location: 'https://one.invalid',
          ),
          variant: MediaVariantRecord(
            id: VariantId.trusted('synthetic-variant'),
            workId: WorkId.trusted('synthetic-sidecar-work'),
            sourceId: SourceId.trusted('synthetic-source'),
            relativePath: 'synthetic-work/episode.mkv',
            fileName: 'episode.mkv',
            fileSize: 128,
          ),
        );
        await session.initializeAndLoad(request: request, qualityConfig: const PlaybackQualityConfig());
        client.emitEvent(const MpvFileLoadedEvent());
        final command = await client.started.future.timeout(const Duration(seconds: 2));
        expect(command[1], startsWith('http://127.0.0.1:'));
        expect(command[1], endsWith('/episode.mka'));
        expect(client.commands.where((args) => args.first == 'audio-add'), isEmpty);
        expect(client.intProps['aid'], isNull);
        if (action == '切集') await session.loadMediaVariant(request);
        if (action == '切轨') session.selectAudioTrack(const AudioTrackChoice(mpvTrackId: 4, title: '内封'));
        if (action == '手动') {
          session.selectAudioTrack(AudioTrackChoice(title: '手动', externalPath: command[1], isExternal: true));
        }
        await Future<void>.delayed(Duration.zero);
        expect(client.adds, 1);
        if (action != '失败') {
          client.tracks.add(
            MpvTrackInfo(id: 2, type: MpvTrackType.audio, lang: 'jpn', isExternal: true, externalFilename: command[1]),
          );
        }
        client.reply.complete(action == '失败' ? -12 : 0);
        await Future<void>.delayed(Duration.zero);
        expect(client.intProps['aid'], switch (action) {
          '切轨' => 4,
          '切集' || '失败' => null,
          _ => 2,
        });
      });
    }

    test('预读接续第五个字幕目录，连播复用补全清单并保留字体目录，换源后重读', () async {
      final gateway = _WarmGateway();
      final warmup = WorkDetailWarmupService(gatewayFactory: gateway, directoryIndex: SubtitleDirectoryIndex());
      final client = FakeLibMpvClient();
      final bridge = _SidecarPrivacyBridge();
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: bridge,
        gatewayFactory: gateway,
        logStore: _SidecarPrivacyLog(),
        clientFactory: () => client,
        subtitleDirectoryIndex: warmup,
        isWindowsOverride: true,
        isAndroidOverride: false,
      );
      addTearDown(session.dispose);
      EmbeddedVideoLoadRequest build(String root) => EmbeddedVideoLoadRequest(
        workId: 'synthetic-sidecar-work',
        source: MediaSourceView(
          id: const SourceId.trusted('synthetic-source'),
          kind: MediaSourceKind.webdav,
          label: '合成只读源',
          location: root,
        ),
        variant: const MediaVariantRecord(
          id: VariantId.trusted('synthetic-variant'),
          workId: WorkId.trusted('synthetic-sidecar-work'),
          sourceId: SourceId.trusted('synthetic-source'),
          relativePath: 'synthetic-work/episode.mkv',
          fileName: 'episode.mkv',
          fileSize: 128,
        ),
      );
      const parent = _SidecarPrivacyGateway.directory;
      final request = build('https://one.invalid');
      final snapshot = await warmup.warmupDirectory(source: request.source!, dirRelativePath: parent);
      expect(snapshot?.unscannedSubdirs, [gateway.child(_SidecarPrivacyGateway.subdirs.last)]);
      final first = bridge.nextMaterialization();
      await session.initializeAndLoad(request: request, qualityConfig: const PlaybackQualityConfig());
      client.emitEvent(const MpvFileLoadedEvent());
      final firstPaths = await first.timeout(const Duration(seconds: 3));
      final second = bridge.nextMaterialization();
      await session.loadMediaVariant(request);
      client.emitEvent(const MpvFileLoadedEvent());
      final secondPaths = await second.timeout(const Duration(seconds: 3));
      final beforeSwitch = List.of(gateway.visited);
      final third = bridge.nextMaterialization();
      await session.loadMediaVariant(build('https://two.invalid'));
      client.emitEvent(const MpvFileLoadedEvent());
      final lastPaths = await third.timeout(const Duration(seconds: 3));
      expect(firstPaths, contains(_WarmGateway.latePath));
      expect(secondPaths, contains(_WarmGateway.latePath));
      expect(beforeSwitch.where((key) => key == gateway.child(_SidecarPrivacyGateway.subdirs.last)), hasLength(1));
      expect(beforeSwitch.where((key) => key == gateway.child('Fonts')), hasLength(2));
      expect(lastPaths, contains(_WarmGateway.newPath));
      expect(lastPaths, isNot(contains(_WarmGateway.latePath)));
      expect(bridge.resolvedScopes, bridge.materializedScopes);
      expect(bridge.resolvedScopes, hasLength(3));
      expect(bridge.resolvedScopes[0], bridge.resolvedScopes[1]);
      expect(bridge.resolvedScopes[2], isNot(bridge.resolvedScopes[0]));
      expect(bridge.resolvedScopes.join(), isNot(contains('invalid')));
      expect(gateway.visited.where((dir) => dir == parent), hasLength(2));
      expect(bridge.activeSessionCount, 1);
    });

    test('远端外挂经会话发现后只在挂载时换算定位，控制栏显隐不重挂也不改写缓存', () async {
      const source = r'''[Script Info]
PlayResX: 1280
PlayResY: 720
[V4+ Styles]
Format: Name, Alignment, MarginL, MarginR
Style: Default,2,10,10
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:01:00.00,Default,,0,0,0,,{\pos(640,688)}对白
''';
      final file = File(p.join(tempRoot.path, 'episode.sc.ass'))..writeAsStringSync(source);
      final bridge = _SidecarPrivacyBridge()..localSubtitles[_WarmGateway.newPath] = file.path;
      final client = FakeLibMpvClient();
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: bridge,
        gatewayFactory: _WarmGateway(),
        clientFactory: () => client,
        isWindowsOverride: true,
        isAndroidOverride: false,
      );
      addTearDown(session.dispose);
      final engine = SubtitleMemoryEngine(clientSupplier: () => session.activeClient);
      addTearDown(engine.dispose);
      final mounted = Completer<SubtitleMemoryApplyResult>();
      session.onMountExternalTextSubtitles = (paths, memory, preferences) async {
        mounted.complete(
          engine.mountDiscoveredExternalSubtitles(
            textSubtitlePaths: paths,
            trackMemory: memory,
            trackPreferences: preferences,
          ),
        );
      };
      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(
          workId: 'synthetic-sidecar-work',
          source: MediaSourceView(
            id: SourceId.trusted('synthetic-source'),
            kind: MediaSourceKind.webdav,
            label: '合成只读源',
            location: 'https://two.invalid',
          ),
          variant: MediaVariantRecord(
            id: VariantId.trusted('synthetic-variant'),
            workId: WorkId.trusted('synthetic-sidecar-work'),
            sourceId: SourceId.trusted('synthetic-source'),
            relativePath: 'synthetic-work/episode.mkv',
            fileName: 'episode.mkv',
            fileSize: 128,
          ),
        ),
        qualityConfig: const PlaybackQualityConfig(),
      );
      client.emitEvent(const MpvFileLoadedEvent());
      expect((await mounted.future.timeout(const Duration(seconds: 3))).applied, isTrue);
      final command = client.commands.singleWhere((cmd) => cmd.first == 'sub-add');
      expect(command[1], startsWith('memory://'));
      expect(command[1], contains('Default,,0,0,32,,'));
      expect(command[1], isNot(contains(r'\pos(640,688)')));
      final commands = client.commands.length;
      final writes = client.propWrites.length;
      session.setSubtitleHudLiftPercent(14);
      session.setSubtitleHudLiftPercent(0);
      expect(client.commands, hasLength(commands));
      expect(client.propWrites.skip(writes).map((w) => w.name), ['sub-pos', 'sub-pos']);
      expect(file.readAsStringSync(), source);
    });

    for (final resume in [false, true]) {
      final phase = resume ? '续扫' : '扫描';
      test('远程字幕子目录$phase失败不泄露路径或异常详情', () async {
        final gateway = _SidecarPrivacyGateway(resume: resume);
        final bridge = _SidecarPrivacyBridge();
        final client = FakeLibMpvClient();
        final log = _SidecarPrivacyLog();
        final session = EmbeddedMpvSession(
          storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
          streamBridge: bridge,
          gatewayFactory: gateway,
          logStore: log,
          clientFactory: () => client,
          isWindowsOverride: true,
          isAndroidOverride: false,
        );
        addTearDown(session.dispose);

        const request = EmbeddedVideoLoadRequest(
          workId: 'synthetic-sidecar-work',
          source: MediaSourceView(
            id: SourceId.trusted('synthetic-source'),
            kind: MediaSourceKind.webdav,
            label: '合成只读源',
            location: 'https://synthetic.invalid/dav',
          ),
          variant: MediaVariantRecord(
            id: VariantId.trusted('synthetic-variant'),
            workId: WorkId.trusted('synthetic-sidecar-work'),
            sourceId: SourceId.trusted('synthetic-source'),
            relativePath: 'synthetic-work/episode.mkv',
            fileName: 'episode.mkv',
            fileSize: 128,
            externalSubtitles: ['synthetic-work/episode.eng.srt'],
          ),
        );
        const quality = PlaybackQualityConfig();
        final first = bridge.nextMaterialization();
        await session.initializeAndLoad(request: request, qualityConfig: quality);
        client.emitEvent(const MpvFileLoadedEvent());
        expect(
          await first.timeout(const Duration(seconds: 3)),
          containsAll([_SidecarPrivacyGateway.discoveredSubtitle, request.variant.externalSubtitles.single]),
        );
        expect(gateway.visited, [
          _SidecarPrivacyGateway.directory,
          ..._SidecarPrivacyGateway.subdirs.take(4).map(gateway.child),
        ]);
        if (resume) {
          final second = bridge.nextMaterialization();
          await session.loadMediaVariant(request);
          client.emitEvent(const MpvFileLoadedEvent());
          expect(
            await second.timeout(const Duration(seconds: 3)),
            containsAll([_SidecarPrivacyGateway.discoveredSubtitle, request.variant.externalSubtitles.single]),
          );
          expect(gateway.visited, [
            _SidecarPrivacyGateway.directory,
            ..._SidecarPrivacyGateway.subdirs.map(gateway.child),
          ]);
        }

        expect(client.commands.where((cmd) => cmd.first == 'loadfile'), hasLength(resume ? 2 : 1));
        expect(bridge.activeSessionCount, 1);
        final warnings = log.store.snapshotEvents().where(
          (event) => event.code == 'mpv-sidecar' && event.message.startsWith('$phase远程字幕子目录'),
        );
        expect(warnings, hasLength(1));
        final warning = warnings.single;
        expect(warning.message, '$phase远程字幕子目录失败');
        expect(warning.severity, DiagnosticSeverity.info);
        expect(warning.subsystem, DiagnosticSubsystem.playback);
        expect(warning.source, 'mpv-sidecar');
        expect(warning.context, {'failureKind': resume ? '状态异常' : '格式异常'});
        expect(warning.errorType, isNull);
        expect(warning.appStackFrames, isEmpty);
        expect(log.sidecarPassedRawDetails, [false]);
        final export = await log.store.buildJsonBundle();
        for (final marker in [
          _SidecarPrivacyGateway.subdirs.first,
          _SidecarPrivacyGateway.subdirs.last,
          _SidecarPrivacyGateway.freshErrorMarker,
          _SidecarPrivacyGateway.resumeErrorMarker,
        ]) {
          expect(warning.message, isNot(contains(marker)));
          expect(export, isNot(contains(marker)));
        }
      });
    }

    test('暂停界面订阅不阻塞会话关闭，恢复后仍能收到完成信号', () async {
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: FakeLocalStreamBridge(),
        clientFactory: FakeLibMpvClient.new,
        isWindowsOverride: false,
        isAndroidOverride: false,
      );
      final errors = <Object>[];
      final completed = <String>[];
      final streams = <String, Stream<Object?>>{
        '纹理': session.textureIdChanges,
        '底层窗口': session.underlayActiveChanges,
        '后端': session.renderBackendChanges,
        '显卡': session.adapterNameChanges,
      };
      final subs = [
        for (final entry in streams.entries)
          entry.value.listen((_) {}, onDone: () => completed.add(entry.key), onError: errors.add)..pause(),
      ];
      final pending = session.dispose();
      try {
        await pending.timeout(const Duration(seconds: 2));
        expect(completed, isEmpty);
      } finally {
        for (final sub in subs) {
          sub.resume();
        }
        await pending;
      }
      await Future<void>.delayed(Duration.zero);
      expect(completed, unorderedEquals(streams.keys));
      expect(errors, isEmpty);
    });

    test('销毁同时到达必须等同一原生释放完成，并在表面报错后注销远程流', () async {
      final client = FakeLibMpvClient();
      final bridge = FakeLocalStreamBridge()..activeSessions['remote'] = '01.mkv';
      final surface = _FailOnReleaseSurface();
      final releaseStarted = Completer<void>();
      final allowRelease = Completer<void>();
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: bridge,
        clientFactory: () => client,
        nativeClientReleaser: (active) async {
          releaseStarted.complete();
          await allowRelease.future;
          await active.dispose();
        },
        isWindowsOverride: false,
        isAndroidOverride: true,
      );
      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(
          workId: 'w_release',
          variant: MediaVariantRecord(
            id: VariantId.trusted('v_release'),
            workId: WorkId.trusted('w_release'),
            sourceId: SourceId.trusted('s_release'),
            relativePath: '01.mkv',
            fileName: '01.mkv',
            fileSize: 2048,
          ),
          source: MediaSourceView(
            id: SourceId.trusted('s_release'),
            kind: MediaSourceKind.webdav,
            label: '测试源',
            location: 'https://example.invalid/dav',
          ),
          prewarmedStreamToken: 'remote',
          prewarmedMediaTarget: 'http://127.0.0.1:49152/test',
        ),
        androidSurfaceSupplier: () async => surface,
        qualityConfig: const PlaybackQualityConfig(),
      );
      var closed = false;
      session.textureIdChanges.listen((_) {}, onDone: () => closed = true);
      expect(bridge.activeSessionCount, 1);
      final first = session.dispose();
      await releaseStarted.future.timeout(const Duration(seconds: 2));
      final second = session.dispose();
      final observed = expectLater(first, throwsA(same(surface.failure)));
      final shared = identical(first, second);
      allowRelease.complete();
      await observed;
      expect(client.isDisposed, isTrue);
      expect(bridge.activeSessionCount, 0);
      expect(surface.isDisposed, isTrue);
      expect(closed, isTrue);
      expect(shared, isTrue);
    });

    test('暂停起播遇到硬解失败，自动重载仍保持暂停', () async {
      final client = FakeLibMpvClient();
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: FakeLocalStreamBridge(),
        clientFactory: () => client,
        isWindowsOverride: false,
        isAndroidOverride: true,
      );
      addTearDown(session.dispose);
      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(
          workId: 'w_pause',
          startPlaying: false,
          variant: MediaVariantRecord(
            id: VariantId.trusted('v_pause'),
            workId: WorkId.trusted('w_pause'),
            sourceId: SourceId.trusted('s_pause'),
            relativePath: '01.mkv',
            fileName: '01.mkv',
            fileSize: 2048,
          ),
        ),
        qualityConfig: const PlaybackQualityConfig(),
      );
      expect(client.boolProps['pause'], isTrue);
      client.emitEvent(const MpvStartFileEvent(1));
      client.emitEvent(const MpvEndFileEvent(reason: 4, errorCode: -16, playlistEntryId: 1));
      await Future<void>.delayed(Duration.zero);
      expect(client.commands.where((c) => c.first == 'loadfile'), hasLength(2));
      expect(client.stringProps['hwdec'], 'no');
      expect(client.boolProps['pause'], isTrue);
    });

    test('关闭时在途 Android 表面事件不得重新挂载原生输出', () async {
      final client = FakeLibMpvClient();
      final surface = FakeAndroidVideoSurfacePort(
        const AndroidSurfaceDescriptor(wid: 88, width: 1920, height: 1080, hdrPeak: 0),
      );
      addTearDown(surface.dispose);
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: FakeLocalStreamBridge(),
        clientFactory: () => client,
        isWindowsOverride: false,
        isAndroidOverride: true,
        androidSurfacePort: surface,
      );
      addTearDown(session.dispose);
      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(
          workId: 'w_close_surface',
          variant: MediaVariantRecord(
            id: VariantId.trusted('v_close_surface'),
            workId: WorkId.trusted('w_close_surface'),
            sourceId: SourceId.trusted('s_close_surface'),
            relativePath: '01.mkv',
            fileName: '01.mkv',
            fileSize: 2048,
          ),
        ),
        qualityConfig: const PlaybackQualityConfig(),
      );
      expect(client.options['egl-output-format'], 'auto');
      expect(client.stringProps['vo'], 'gpu-next');
      expect(client.stringProps['wid'], '88');
      client.propWrites.clear();
      surface.pushDescriptor(const AndroidSurfaceDescriptor(wid: 88, width: 640, height: 360, hdrPeak: 0));
      session.silenceAndDetachForClose();
      surface.pushDescriptor(const AndroidSurfaceDescriptor(wid: 99, width: 960, height: 540, hdrPeak: 0));
      await Future<void>.delayed(Duration.zero);
      expect(client.stringProps['wid'], '0');
      expect(client.stringProps['vo'], 'null');
      expect(client.boolProps['mute'], isTrue);
      await session.dispose();
      expect(client.propWrites, [
        (name: 'pause', value: true),
        (name: 'mute', value: true),
        (name: 'vid', value: 'no'),
        (name: 'vo', value: 'null'),
        (name: 'wid', value: '0'),
      ]);
    });

    test('切集后旧首帧检查返回空窗口，不得重载新分集或误切软解', () async {
      final client = FakeLibMpvClient();
      final surface = _DelayedSurface();
      addTearDown(surface.dispose);
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: FakeLocalStreamBridge(),
        clientFactory: () => client,
        isWindowsOverride: false,
        isAndroidOverride: true,
        androidSurfacePort: surface,
      );
      addTearDown(session.dispose);
      EmbeddedVideoLoadRequest episode(int n) => EmbeddedVideoLoadRequest(
        workId: 'watchdog',
        variant: MediaVariantRecord(
          id: VariantId.trusted('episode$n'),
          workId: const WorkId.trusted('watchdog'),
          sourceId: const SourceId.trusted('local'),
          relativePath: '$n.mkv',
          fileName: '$n.mkv',
          fileSize: 2048,
        ),
      );
      await session.initializeAndLoad(request: episode(1), qualityConfig: const PlaybackQualityConfig());
      surface.pushDescriptor(null);
      client.emitEvent(const MpvFileLoadedEvent());
      client.emitEvent(const MpvPlaybackRestartEvent());
      await surface.queried.future.timeout(const Duration(seconds: 4));
      await session.loadMediaVariant(episode(2));
      surface.reply.complete(null);
      await Future<void>.delayed(Duration.zero);
      expect(client.commands.where((cmd) => cmd.first == 'loadfile'), hasLength(2));
      expect(session.isUsingSoftwareFallback, isFalse);
    });

    test('原生异步尺寸请求合并、失败重试、表面替换及关闭顺序', () async {
      final client = _GatedAsyncMpvClient();
      AndroidSurfaceDescriptor descriptor(int wid, int width) =>
          AndroidSurfaceDescriptor(wid: wid, width: width, height: 360, hdrPeak: 0);
      final surface = FakeAndroidVideoSurfacePort(descriptor(88, 1920));
      final session = EmbeddedMpvSession(
        storageRoot: PortableStorageRootService(overrideRootPath: tempRoot.path),
        streamBridge: FakeLocalStreamBridge(),
        clientFactory: () => client,
        isWindowsOverride: false,
        isAndroidOverride: true,
        androidSurfacePort: surface,
      );
      addTearDown(() async {
        client.autoComplete = true;
        for (final ack in client.acks) {
          if (!ack.isCompleted) ack.complete(0);
        }
        await session.dispose();
        await surface.dispose();
      });
      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(
          workId: 'w_async_resize',
          variant: MediaVariantRecord(
            id: VariantId.trusted('v_async_resize'),
            workId: WorkId.trusted('w_async_resize'),
            sourceId: SourceId.trusted('s_async_resize'),
            relativePath: '01.mkv',
            fileName: '01.mkv',
            fileSize: 2048,
          ),
        ),
        qualityConfig: const PlaybackQualityConfig(),
      );
      Future<void> flush() => Future<void>.delayed(Duration.zero);
      surface.pushDescriptor(descriptor(88, 640));
      await flush();
      expect(client.sizes, ['640x360']);
      for (final width in [650, 660, 680]) {
        surface.pushDescriptor(descriptor(88, width));
      }
      await flush();
      expect(client.sizes, ['640x360']);
      client.acks[0].complete(0);
      await flush();
      expect(client.sizes, ['640x360', '680x360']);
      client.acks[1].complete(MpvError.propertyNotFound);
      await flush();
      surface.pushDescriptor(descriptor(88, 680));
      await flush();
      expect(client.sizes, ['640x360', '680x360', '680x360']);
      surface.pushDescriptor(null);
      surface.pushDescriptor(descriptor(99, 960));
      await flush();
      expect(client.stringProps['wid'], '88');
      client.acks[2].complete(0);
      await flush();
      expect(client.stringProps['wid'], '99');
      expect(client.stringProps['android-surface-size'], '960x360');
      expect(surface.releasedWids, contains(88));
      client.failStringAssignments.add('wid=0');
      surface.pushDescriptor(descriptor(101, 960));
      await flush();
      expect(surface.releasedWids, isNot(contains(99)));
      expect(client.stringProps['wid'], '99');
      client.failStringAssignments
        ..clear()
        ..add('wid=101');
      surface.pushDescriptor(descriptor(101, 960));
      await flush();
      expect(surface.releasedWids.where((wid) => wid == 99), hasLength(1));
      expect(client.stringProps['wid'], '0');
      client.failStringAssignments
        ..clear()
        ..addAll(['vo=gpu-next', 'vo=gpu']);
      surface.pushDescriptor(descriptor(101, 960));
      await flush();
      expect(client.stringProps['wid'], '101');
      expect(session.renderBackend, isEmpty);
      client.failStringAssignments.clear();
      surface.pushDescriptor(descriptor(101, 960));
      await flush();
      expect(session.renderBackend, 'gpu-next');
      surface.pushDescriptor(descriptor(101, 1024));
      await flush();
      expect(client.sizes.last, '1024x360');
      session.silenceAndDetachForClose();
      client.acks[3].complete(0);
      surface.pushDescriptor(descriptor(100, 1280));
      await flush();
      expect(client.stringProps['wid'], '0');
      expect(client.stringProps['vo'], 'null');
      expect(client.sizes, hasLength(4));
    });

    test('注入宿主 Android 表面端口在连续播放会话之间保持可复用', () async {
      final storage = PortableStorageRootService(overrideRootPath: tempRoot.path);
      final bridge = FakeLocalStreamBridge();
      const descriptor = AndroidSurfaceDescriptor(wid: 88, width: 1920, height: 1080, hdrPeak: 0);
      final surface = FakeAndroidVideoSurfacePort(descriptor);
      addTearDown(surface.dispose);
      const variant = MediaVariantRecord(
        id: VariantId.trusted('v_repeat'),
        workId: WorkId.trusted('w_repeat'),
        sourceId: SourceId.trusted('s_repeat'),
        relativePath: '01.mkv',
        fileName: '01.mkv',
        fileSize: 2048,
      );
      for (final evict in [false, true]) {
        surface.pushDescriptor(descriptor);
        final client = FakeLibMpvClient();
        Future<void> Function()? releaseForNextSession;
        final session = EmbeddedMpvSession(
          storageRoot: storage,
          streamBridge: bridge,
          nativeClientAcquirer: ({onEvicted}) async {
            releaseForNextSession = onEvicted;
            return client;
          },
          isWindowsOverride: false,
          isAndroidOverride: true,
          androidSurfacePort: surface,
        );
        await session.initializeAndLoad(
          request: const EmbeddedVideoLoadRequest(workId: 'w_repeat', variant: variant),
          qualityConfig: const PlaybackQualityConfig(),
        );
        expect(client.stringProps['vo'], 'gpu-next');
        client.propWrites.clear();
        if (evict) {
          await releaseForNextSession!();
          expect(client.stringProps['wid'], '0');
        }
        await session.dispose();
        expect(client.propWrites.map((entry) => entry.name), ['vid', 'vo', 'wid']);
        expect(client.stringProps['vid'], 'no');
        expect(surface.isDisposed, isFalse);
        expect(surface.current, isNull);
      }
    });
    test('双模原画截图支持桌面直存与 MediaStore 接口发布并清理临时文件', () async {
      final storage = PortableStorageRootService(overrideRootPath: tempRoot.path);
      final bridge = FakeLocalStreamBridge();
      final client = FakeLibMpvClient();
      final session = EmbeddedMpvSession(
        storageRoot: storage,
        streamBridge: bridge,
        clientFactory: () => client,
        isWindowsOverride: true,
        isAndroidOverride: false,
      );
      addTearDown(session.dispose);

      const variant = MediaVariantRecord(
        id: VariantId.trusted('v_cap'),
        workId: WorkId.trusted('w_cap'),
        sourceId: SourceId.trusted('s_cap'),
        relativePath: '01.mkv',
        fileName: '01.mkv',
        fileSize: 1024,
      );
      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(workId: 'w_cap', variant: variant),
        qualityConfig: const PlaybackQualityConfig(),
      );

      final photoDir = Directory(p.join(tempRoot.path, 'photos', 'Work [1]'));
      final pureRes = await session.captureScreenshot(
        workPhotoDir: photoDir,
        episodeTag: 'EP01',
        mode: ScreenshotCaptureMode.pureVideo,
      );
      expect(pureRes, isNotNull);
      expect(pureRes!.file, isNotNull);
      expect(pureRes.file!.existsSync(), isTrue);
      expect(client.commands.last, equals(['screenshot-to-file', pureRes.file!.path, 'video']));

      File? publishedTempFile;
      final subRes = await session.captureScreenshot(
        workPhotoDir: photoDir,
        episodeTag: 'EP01',
        mode: ScreenshotCaptureMode.withSubtitles,
        androidMediaStorePublisher: (tempFile, displayName, album) async {
          publishedTempFile = tempFile;
          expect(tempFile.existsSync(), isTrue);
          expect(album, equals('Konata'));
          return 'content://media/external/images/media/9527';
        },
      );
      expect(subRes, isNotNull);
      expect(subRes!.galleryUri, equals('content://media/external/images/media/9527'));
      expect(subRes.file, isNull);
      expect(publishedTempFile, isNotNull);
      expect(publishedTempFile!.existsSync(), isFalse);
      expect(client.commands.last[2], equals('subtitles'));
    });

    Future<EmbeddedMpvSession> startClockSession(FakeLibMpvClient client, List<double> receivedPositions) async {
      final storage = PortableStorageRootService(overrideRootPath: tempRoot.path);
      final bridge = FakeLocalStreamBridge();
      final session = EmbeddedMpvSession(
        storageRoot: storage,
        streamBridge: bridge,
        clientFactory: () => client,
        isWindowsOverride: true,
        isAndroidOverride: false,
      );
      addTearDown(session.dispose);

      session.onPositionChanged = receivedPositions.add;

      const variant = MediaVariantRecord(
        id: VariantId.trusted('v_osd'),
        workId: WorkId.trusted('w_osd'),
        sourceId: SourceId.trusted('s_osd'),
        relativePath: '01.mkv',
        fileName: '01.mkv',
        fileSize: 1024,
      );
      await session.initializeAndLoad(
        request: const EmbeddedVideoLoadRequest(workId: 'w_osd', variant: variant),
        qualityConfig: const PlaybackQualityConfig(),
      );
      return session;
    }

    for (final action in ['异常结束', '软解重载', '拒绝跳转', '新位置到达']) {
      test('跳转后原生时间缺失时，$action使用正确的位置', () async {
        final client = action == '拒绝跳转' ? _RejectSeekClient() : FakeLibMpvClient();
        final received = <double>[];
        final session = await startClockSession(client, received);
        client.emitEvent(const MpvFileLoadedEvent());
        client.emitEvent(const MpvPlaybackRestartEvent());
        await Future<void>.delayed(Duration.zero);
        session.setPositionObservationEnabled(false);
        client.doubleProps['time-pos'] = 305;
        expect(session.readPositionForPersistence(), 305);
        client.doubleProps.remove('time-pos');
        session.seekAbsolute(123);
        if (action == '拒绝跳转') {
          session.setPositionObservationEnabled(true);
          expect(received, [305]);
          return;
        }
        client.emitEvent(const MpvSeekEvent());
        client.emitEvent(const MpvPlaybackRestartEvent());
        await Future<void>.delayed(Duration.zero);
        expect(session.readPositionForPersistence(), isNull);
        if (action == '软解重载') {
          client.emitEvent(const MpvLogMessageEvent(prefix: 'vd', level: 'fatal', text: 'hwdec'));
          await Future<void>.delayed(Duration.zero);
          expect(client.doubleProps['start'], 123);
          expect(client.commands.where((command) => command.first == 'loadfile'), hasLength(2));
        } else {
          if (action == '新位置到达') {
            client.doubleProps['time-pos'] = 124.5;
            expect(session.readPositionForPersistence(), 124.5);
            client.doubleProps.remove('time-pos');
          }
          client.emitEvent(const MpvEndFileEvent(reason: MpvEndFileReason.error, errorCode: -1, playlistEntryId: 1));
          await Future<void>.delayed(Duration.zero);
          expect(session.readPositionForPersistence(), action == '新位置到达' ? 124.5 : null);
        }
        expect(received, isEmpty);
      });
    }

    test('OSD 静默期退订 time-pos 后零回调唤醒，恢复订阅即时同步最新秒数', () async {
      final client = FakeLibMpvClient();
      final receivedPositions = <double>[];
      final session = await startClockSession(client, receivedPositions);
      session.setPositionObservationEnabled(false);
      expect(client.unobservedIds, contains(201));

      client.emitEvent(
        const MpvPropertyChangeEvent(
          name: 'time-pos',
          replyUserdata: 201,
          format: MpvFormat.double_,
          doubleValue: 42.5,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(receivedPositions, isEmpty);

      client.doubleProps['time-pos'] = 58.25;
      session.setPositionObservationEnabled(true);
      expect(receivedPositions, equals([58.25]));
    });
  });
}

class _GatedAudioClient extends FakeLibMpvClient implements LibMpvAwaitableCommands {
  final started = Completer<List<String>>();
  final reply = Completer<int>();
  int adds = 0;

  @override
  Future<int> commandAndWait(List<String> args) {
    expect(args.first, 'audio-add');
    adds++;
    if (!started.isCompleted) started.complete(args);
    return reply.future;
  }
}

class _AudioSidecarGateway extends _SidecarPrivacyGateway {
  _AudioSidecarGateway() : super(resume: true);

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async => const [
    RemoteEntry(name: 'episode.mka', relativePath: 'synthetic-work/episode.mka', isDirectory: false),
  ];
}

class _RejectSeekClient extends FakeLibMpvClient {
  @override
  int commandAsync(int replyUserdata, List<String> args) =>
      args.first == 'seek' ? -1 : super.commandAsync(replyUserdata, args);
}

class _GatedAsyncMpvClient extends FakeLibMpvClient implements LibMpvAsyncProperties {
  final sizes = <String>[];
  final acks = <Completer<int>>[];
  bool autoComplete = false;

  @override
  Future<int> setPropertyStringAsync(String name, String value) async {
    sizes.add(value);
    final ack = Completer<int>();
    acks.add(ack);
    if (autoComplete) ack.complete(0);
    final rc = await ack.future;
    return rc >= 0 ? setPropertyString(name, value) : rc;
  }

  @override
  Future<String?> getPropertyStringAsync(String name) async => getPropertyString(name);
}

class _SidecarPrivacyGateway implements MediaSourceGateway, ByteRangeReadableGateway, MediaSourceGatewayFactoryPort {
  _SidecarPrivacyGateway({required this.resume});
  final bool resume;
  static const directory = 'synthetic-work';
  static const subdirs = ['Subs_83619427', 'Subs_2', 'Subs_3', 'Subs_4', 'Subs_17509327'];
  static const discoveredSubtitle = '$directory/Subs_2/episode.jpn.ass';
  final visited = <String>[];
  String child(String name) => '$directory/$name';
  String get failedDir => resume ? subdirs.last : subdirs.first;
  static const freshErrorMarker = 'SYNTHETIC-FRESH-ERROR-82541';
  static const resumeErrorMarker = 'SYNTHETIC-RESUME-ERROR-23184';
  String get errorMarker => resume ? resumeErrorMarker : freshErrorMarker;

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async => this;

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    visited.add(relativePath);
    if (relativePath == directory) {
      return [for (final name in subdirs) RemoteEntry(name: name, relativePath: child(name), isDirectory: true)];
    }
    if (relativePath == child(failedDir)) {
      if (resume) throw StateError(errorMarker);
      throw FormatException(errorMarker);
    }
    if (relativePath == child('Subs_2')) {
      return const [RemoteEntry(name: 'episode.jpn.ass', relativePath: discoveredSubtitle, isDirectory: false)];
    }
    return const [];
  }

  @override
  Future<String?> readTextFile(String relativePath, {int maxBytes = 256 * 1024}) async => null;

  @override
  Future<String?> testConnection() async => null;

  @override
  Future<int?> probeFileLength(String relativePath) async => 128;

  @override
  Future<Stream<List<int>>> openByteRange(String relativePath, {required int start, int? endInclusive}) async =>
      const Stream.empty();

  @override
  Future<void> close() async {}
}

final class _WarmGateway extends _SidecarPrivacyGateway {
  _WarmGateway() : super(resume: true);
  static const latePath = 'synthetic-work/Subs_17509327/episode.chs.ass';
  static const newPath = 'synthetic-work/episode.sc.ass';
  bool second = false;
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    second = source.location == 'https://two.invalid';
    return this;
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    if (relativePath == _SidecarPrivacyGateway.directory) {
      if (second) {
        visited.add(relativePath);
        return const [RemoteEntry(name: 'episode.sc.ass', relativePath: newPath, isDirectory: false)];
      }
      return [
        ...await super.listDirectory(relativePath),
        RemoteEntry(name: 'Fonts', relativePath: child('Fonts'), isDirectory: true),
      ];
    }
    if (relativePath == child(_SidecarPrivacyGateway.subdirs.last)) {
      visited.add(relativePath);
      return const [RemoteEntry(name: 'episode.chs.ass', relativePath: latePath, isDirectory: false)];
    }
    return super.listDirectory(relativePath);
  }
}

class _SidecarPrivacyBridge extends FakeLocalStreamBridge {
  final resolvedScopes = <String?>[];
  final materializedScopes = <String?>[];
  final localSubtitles = <String, String>{};

  @override
  Future<List<String>> resolveExistingCachedSubtitles({
    required String workId,
    required List<String> subtitleRelativePaths,
    String? sourceId,
    Map<String, String>? validatorsByPath,
  }) async {
    resolvedScopes.add(sourceId);
    return const [];
  }

  Completer<List<String>>? _pending;

  Future<List<String>> nextMaterialization() {
    final materialized = Completer<List<String>>();
    _pending = materialized;
    return materialized.future;
  }

  @override
  Future<List<String>> materializeRemoteSubtitles({
    required ByteRangeReadableGateway gateway,
    required String workId,
    required List<String> subtitleRelativePaths,
    String? sourceId,
    Map<String, String>? validatorsByPath,
  }) async {
    materializedScopes.add(sourceId);
    _pending?.complete(subtitleRelativePaths);
    _pending = null;
    return [for (final path in subtitleRelativePaths) ?localSubtitles[path]];
  }
}

class _SidecarPrivacyLog implements DiagnosticLogPort {
  final store = DiagnosticLogStore();
  final sidecarPassedRawDetails = <bool>[];

  bool _isScopedFailure(String code, String message) =>
      code == 'mpv-sidecar' && (message.startsWith('扫描远程字幕子目录') || message.startsWith('续扫远程字幕子目录'));

  @override
  void logEvent({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    DiagnosticSeverity severity = DiagnosticSeverity.info,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (_isScopedFailure(code, message)) {
      sidecarPassedRawDetails.add(error != null || stackTrace != null);
    }
    store.logEvent(
      subsystem: subsystem,
      code: code,
      message: message,
      severity: severity,
      source: source,
      context: context,
      error: error,
      stackTrace: stackTrace,
    );
  }

  @override
  void logError({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    required Object error,
    StackTrace? stackTrace,
    DiagnosticSeverity severity = DiagnosticSeverity.error,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
  }) {
    if (_isScopedFailure(code, message)) sidecarPassedRawDetails.add(true);
    store.logError(
      subsystem: subsystem,
      code: code,
      message: message,
      error: error,
      stackTrace: stackTrace,
      severity: severity,
      source: source,
      context: context,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
