import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/video_test_harness.dart';

const _ass = '''
[Script Info]
ScriptType: v4.00+

[V4+ Styles]
Format: Name, Fontname, Fontsize
Style: Default,TestFont,40

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,本地测试
''';

/// 仅模拟 MPV 执行 sub-add 后可读到的新轨道。选中哪一轨仍由播放器写入 sid。
void _mountMemoryTrack(FakeLibMpvClient client, List<String> args) {
  if (args.first != 'sub-add' || !args[1].startsWith('memory://')) return;
  client.trackList = [
    ...client.trackList,
    MpvTrackInfo(
      id: 7 + client.trackList.length,
      type: MpvTrackType.subtitle,
      title: args[3],
      codec: 'ass',
      lang: 'chs',
      isExternal: true,
      externalFilename: args[1],
    ),
  ];
}

/// 真实外挂发现与内存入轨是异步的，等选轨结果发布后再断言，不依赖磁盘速度。
Future<void> _waitForTracks(VideoPlaybackController controller, int count) async {
  final ready = Completer<void>();
  void inspect() {
    final subs = controller.state.subtitles;
    if (!ready.isCompleted && subs.where((s) => s.mpvTrackId != null).length >= count && subs.any((s) => s.selected)) {
      ready.complete();
    }
  }

  controller.addListener(inspect);
  try {
    inspect();
    await ready.future.timeout(const Duration(seconds: 5));
  } finally {
    controller.removeListener(inspect);
  }
}

void main() {
  late VideoTestHarness harness;
  late VideoLaunchRequest request;
  late CloudSubsetCoordinator coordinator;
  late File subtitle;
  late Uri endpoint;
  late List<String> uploads;

  Future<VideoPlaybackController> openEpisode({required int tracks}) async {
    final controller = harness.createController(
      cloudSubsetCoordinator: coordinator,
      libMpvClientFactory: () => FakeLibMpvClient(onCommand: _mountMemoryTrack),
      enablePeriodicTimers: false,
    );
    await controller.initialize(request);
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    client.emitEvent(const MpvStartFileEvent(1));
    client.emitEvent(const MpvFileLoadedEvent());
    client.emitEvent(const MpvPlaybackRestartEvent());
    await _waitForTracks(controller, tracks);
    return controller;
  }

  void expectTracks(VideoPlaybackController controller, {required bool cached, required bool selectedSubset}) {
    final subs = controller.state.subtitles;
    expect(subs.map((s) => s.isCloudSubset), [false, if (cached) true]);
    final selected = subs.singleWhere((s) => s.selected);
    expect(selected.isCloudSubset, selectedSubset);
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    expect(client.getPropertyString('sid'), selected.mpvTrackId.toString());
    expect(client.trackList, hasLength(subs.length));
    expect(client.trackList.first.externalFilename, isNot(contains('[Fonts]')));
    if (cached) {
      expect(subs.last.externalPath, subs.first.externalPath);
      expect(client.trackList.last.externalFilename, contains('[Fonts]'));
    }
  }

  setUp(() async {
    final fixture = await seedVideoTest();
    harness = fixture.harness;
    request = VideoLaunchRequest(workId: fixture.seeded.work.id, episodeId: fixture.seeded.ep1.id);
    subtitle = File('${harness.tempDir.path}/01.chs.ass')..writeAsStringSync(_ass);

    // 回环服务只返回合成字幕和用于校验格式的 SFNT 文件头，不读取系统字库。
    final font = AssUueFontDecoder.encode(Uint8List(12)..[1] = 1);
    final response = _ass.replaceFirst('[Events]', '[Fonts]\nfontname: TestFont.ttf\n$font\n\n[Events]');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    uploads = [];
    server.listen((req) async {
      uploads.add(await utf8.decoder.bind(req).join());
      req.response.add(utf8.encode(response));
      await req.response.close();
    });
    endpoint = Uri.parse('http://127.0.0.1:${server.port}/subset');
    coordinator = CloudSubsetCoordinator(
      playbackEngine: harness.engine,
      cloudClient: FontInAssCloudClient(
        authorizationStore: CloudSubsetAuthorizationStore(),
        storageRoot: harness.storageRoot,
      ),
    );
    addTearDown(coordinator.cloudClient.disposeSessionCache);
    await coordinator.cloudClient.initializeSessionCache();
    final origin = coordinator.authorizeOrigin(endpoint);
    harness.preferencesStore
      ..updateCloudSubsetSettings(enabled: true, endpointUrl: endpoint.toString())
      ..authorizeCloudSubsetOrigin(origin.key);

    final first = await openEpisode(tracks: 1);
    expectTracks(first, cached: false, selectedSubset: false);
    expect(uploads, isEmpty);
    await first.applyCloudSubsetToCurrentSubtitle();
    expectTracks(first, cached: true, selectedSubset: true);
    expect(uploads, [_ass]);
    await first.closeSession();
  });

  test('重进同一集自动选中子集轨，手动切回原轨后再次进入保留选择与对比轨', () async {
    final second = await openEpisode(tracks: 2);
    expectTracks(second, cached: true, selectedSubset: true);
    await second.selectSubtitleChoice(second.state.subtitles.first);
    expectTracks(second, cached: true, selectedSubset: false);
    await second.closeSession();

    final third = await openEpisode(tracks: 2);
    expectTracks(third, cached: true, selectedSubset: false);
    expect(uploads, [_ass]);
    await third.closeSession();
  });

  test('暂停时重复选择当前子集轨不重绑、不跳转也不重新上传', () async {
    final controller = await openEpisode(tracks: 2);
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    client.properties['pause'] = true;
    client.stringWrites.clear();
    final commands = client.commands.length;
    await controller.selectSubtitleChoice(controller.state.subtitles.singleWhere((s) => s.selected));
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(client.commands.length, commands);
    expect(client.stringWrites.where((w) => w.$1 == 'sid'), isEmpty);
    expect(uploads, [_ass]);
    await controller.closeSession();
  });

  test('同一路径字幕正文改变后只挂载新原轨，不自动上传', () async {
    subtitle.writeAsStringSync(_ass.replaceFirst('本地测试', '新版文本'));
    final second = await openEpisode(tracks: 1);
    expectTracks(second, cached: false, selectedSubset: false);
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    expect(client.trackList.single.externalFilename, contains('新版文本'));
    expect(uploads, [_ass]);
    await second.closeSession();
  });

  test('本机撤权后即使偏好中仍有来源也不恢复子集轨或上传', () async {
    coordinator.revokeOriginAndCancel(endpoint);
    final second = await openEpisode(tracks: 1);
    expectTracks(second, cached: false, selectedSubset: false);
    expect(uploads, [_ass]);
    await second.closeSession();
  });
}
