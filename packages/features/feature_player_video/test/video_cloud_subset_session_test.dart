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

/// 仅构造测试所需的字体目录和格式 12 字符映射，不依赖宿主字库。
String _withSubsetFont(String ass, {bool omitTraditional = false}) {
  final characters = omitTraditional
      ? '本地测试'
      : const LineSplitter()
            .convert(ass)
            .where((s) => s.startsWith('Dialogue:'))
            .map((s) => s.split(',,0,0,0,,').last)
            .join();
  final codes = characters.runes.toSet().toList()..sort();
  const start = 28;
  final cmapLength = 28 + codes.length * 12;
  final font = ByteData(start + cmapLength)
    ..setUint32(0, 0x00010000)
    ..setUint16(4, 1)
    ..setUint16(6, 16)
    ..setUint32(12, 0x636d6170)
    ..setUint32(20, start)
    ..setUint32(24, cmapLength)
    ..setUint16(start + 2, 1)
    ..setUint16(start + 4, 3)
    ..setUint16(start + 6, 10)
    ..setUint32(start + 8, 12)
    ..setUint16(start + 12, 12)
    ..setUint32(start + 16, cmapLength - 12)
    ..setUint32(start + 24, codes.length);
  for (var i = 0; i < codes.length; i++) {
    final offset = start + 28 + i * 12;
    font
      ..setUint32(offset, codes[i])
      ..setUint32(offset + 4, codes[i])
      ..setUint32(offset + 8, i + 1);
  }
  final payload = AssUueFontDecoder.encode(font.buffer.asUint8List());
  final fonts = [
    'TestFont',
    if (ass.contains(',EDCN-CHS,,')) '华康翩翩体W5P',
    if (ass.contains(',EDCN-CHT,,')) '華康翩翩體W5P',
  ].map((name) => 'fontname: $name.ttf\n$payload\n').join('\n');
  return ass.replaceFirst('[Events]', '[Fonts]\n$fonts\n[Events]');
}

/// 模拟 MPV 增删轨道，选中哪一轨仍由播放器写入 sid。
void _mountMemoryTrack(FakeLibMpvClient client, List<String> args) {
  if (args.first == 'sub-remove') {
    client.trackList = client.trackList.where((t) => t.id.toString() != args[1]).toList();
    return;
  }
  if (args.first != 'sub-add' || !args[1].startsWith('memory://')) return;
  client.trackList = [
    ...client.trackList,
    MpvTrackInfo(
      id: 7 + client.commands.where((c) => c.first == 'sub-add').length,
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
  late VideoLaunchRequest second;
  late CloudSubsetCoordinator coordinator;
  late File subtitle;
  late Uri endpoint;
  late List<String> uploads;
  late bool failUpload;
  var transientFailures = 0;
  late bool omitTraditional;
  late bool echoOnly;
  late bool suppressMount;
  var throwOnMount = false;
  Completer<void>? requestStarted;
  Completer<void>? finishResponse;

  Future<VideoPlaybackController> openEpisode({required int tracks, bool delayedSelection = false}) async {
    final controller = harness.createController(
      cloudSubsetCoordinator: coordinator,
      libMpvClientFactory: () => FakeLibMpvClient(
        onCommand: (client, args) {
          if (throwOnMount && args.first == 'sub-add') throw StateError('挂载失败');
          if (suppressMount && args.first == 'sub-add') return;
          _mountMemoryTrack(client, args);
        },
      ),
      enablePeriodicTimers: false,
    );
    await controller.initialize(request);
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    client.deferSubtitleSelection = delayedSelection;
    client.emitEvent(const MpvStartFileEvent(1));
    client.emitEvent(const MpvFileLoadedEvent());
    client.emitEvent(const MpvPlaybackRestartEvent());
    if (delayedSelection) {
      final mounted = Completer<void>();
      void inspect() {
        if (!mounted.isCompleted && controller.state.subtitles.any((s) => s.mpvTrackId != null)) mounted.complete();
      }

      controller.addListener(inspect);
      inspect();
      await mounted.future.timeout(const Duration(seconds: 5));
      controller.removeListener(inspect);
      await Future<void>.delayed(Duration.zero);
      expect(uploads, [_ass]);
      client.deferSubtitleSelection = false;
      controller.setSubtitleDelay(0);
      controller.setSubtitleDelay(0);
    }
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
    second = VideoLaunchRequest(workId: fixture.seeded.work.id, episodeId: fixture.seeded.ep2.id);
    request = VideoLaunchRequest(workId: fixture.seeded.work.id, episodeId: fixture.seeded.ep1.id);
    subtitle = File('${harness.tempDir.path}/01.chs.ass')..writeAsStringSync(_ass);

    // 回环服务只返回请求中的合成字幕和对应的测试字形映射。
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    uploads = [];
    failUpload = false;
    transientFailures = 0;
    omitTraditional = false;
    echoOnly = false;
    suppressMount = false;
    requestStarted = null;
    finishResponse = null;
    server.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      uploads.add(text);
      if (requestStarted case final started? when !started.isCompleted) {
        started.complete();
        await finishResponse!.future;
      }
      if (transientFailures > 0) {
        transientFailures--;
        req.response.statusCode = HttpStatus.badGateway;
      } else if (failUpload) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
      } else if (echoOnly) {
        req.response.add(utf8.encode(text));
      } else {
        req.response.add(utf8.encode(_withSubsetFont(text, omitTraditional: omitTraditional)));
      }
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

  test('播放器挂载异常后结束等待，保留原轨且重试复用字库', () async {
    request = second;
    subtitle = File('${harness.tempDir.path}/02.chs.ass')..writeAsStringSync(_ass.replaceAll('本地测试', '本地测试本地'));
    final controller = await openEpisode(tracks: 1);
    throwOnMount = true;
    try {
      await controller.applyCloudSubsetToCurrentSubtitle().timeout(const Duration(seconds: 5));
    } finally {
      throwOnMount = false;
    }
    expect(controller.state.isApplyingCloudSubset, isFalse);
    expectTracks(controller, cached: false, selectedSubset: false);
    await controller.applyCloudSubsetToCurrentSubtitle();
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(uploads, [_ass, subtitle.readAsStringSync()]);
    await controller.closeSession();
  });

  test('开启自动处理后仅上传新选中的外挂字幕并保留原轨', () async {
    request = second;
    subtitle = File('${harness.tempDir.path}/02.chs.ass')..writeAsStringSync(_ass.replaceAll('本地测试', '本地测试本地'));
    harness.preferencesStore.update((prefs) => prefs.copyWith(autoCloudSubset: true));
    final controller = await openEpisode(tracks: 2);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(uploads, [_ass, subtitle.readAsStringSync()]);
    await controller.closeSession();
  });

  test('原轨挂载后选中状态延迟到达，多次刷新只启动一个自动任务', () async {
    request = second;
    final text = _ass.replaceAll('本地测试', '本地测试本地');
    File('${harness.tempDir.path}/02.chs.ass').writeAsStringSync(text);
    harness.preferencesStore.update((prefs) => prefs.copyWith(autoCloudSubset: true));
    final controller = await openEpisode(tracks: 2, delayedSelection: true);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(uploads, [_ass, text]);
    await controller.closeSession();
  });

  test('播放中开启自动子集化立即处理当前外挂，短暂网关故障只重试一次', () async {
    request = second;
    final text = _ass.replaceAll('本地测试', '本地测试本地');
    File('${harness.tempDir.path}/02.chs.ass').writeAsStringSync(text);
    final controller = await openEpisode(tracks: 1);
    transientFailures = 1;
    harness.preferencesStore.update((prefs) => prefs.copyWith(autoCloudSubset: true));
    await _waitForTracks(controller, 2);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(uploads, [_ass, text, text]);
    await controller.selectSubtitleChoice(controller.state.subtitles.first);
    expectTracks(controller, cached: true, selectedSubset: false);
    await controller.closeSession();
    final reopened = await openEpisode(tracks: 2);
    expectTracks(reopened, cached: true, selectedSubset: false);
    expect(uploads, hasLength(3));
    await reopened.closeSession();
  });

  test('自动任务退避中关闭开关，不再上传且保留原轨', () async {
    request = second;
    File('${harness.tempDir.path}/02.chs.ass').writeAsStringSync(_ass.replaceAll('本地测试', '本地测试本地'));
    transientFailures = 1;
    requestStarted = Completer<void>();
    finishResponse = Completer<void>();
    harness.preferencesStore.update((prefs) => prefs.copyWith(autoCloudSubset: true));
    final controller = await openEpisode(tracks: 1);
    await requestStarted!.future.timeout(const Duration(seconds: 5));
    finishResponse!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    harness.preferencesStore.update((prefs) => prefs.copyWith(autoCloudSubset: false));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(uploads, hasLength(2));
    expect(controller.state.isApplyingCloudSubset, isFalse);
    expectTracks(controller, cached: false, selectedSubset: false);
    await controller.closeSession();
  });

  test('自动子集化请求途中关闭开关后仍保留原轨', () async {
    request = second;
    File('${harness.tempDir.path}/02.chs.ass').writeAsStringSync(_ass.replaceAll('本地测试', '本地测试本地'));
    requestStarted = Completer<void>();
    finishResponse = Completer<void>();
    harness.preferencesStore.update((prefs) => prefs.copyWith(autoCloudSubset: true));
    final controller = await openEpisode(tracks: 1);
    await requestStarted!.future.timeout(const Duration(seconds: 5));
    harness.preferencesStore.update((prefs) => prefs.copyWith(autoCloudSubset: false));
    await Future<void>.delayed(Duration.zero);
    finishResponse!.complete();
    expect(controller.state.isApplyingCloudSubset, isFalse);
    expectTracks(controller, cached: false, selectedSubset: false);
    await controller.closeSession();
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

  test('子集轨切到繁体只上传转换后正文，重进恢复繁体，原轨和子集轨各自显示正确模式', () async {
    final traditional = _ass.replaceFirst('本地测试', '本地測試');
    final controller = await openEpisode(tracks: 2);
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    expect(client.trackList.last.externalFilename, contains('本地測試'));
    expect(client.trackList.first.externalFilename, contains('本地测试'));
    expect(uploads, [_ass, traditional]);
    expect(subtitle.readAsStringSync(), _ass);
    await controller.closeSession();

    final reopened = await openEpisode(tracks: 2);
    expectTracks(reopened, cached: true, selectedSubset: true);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    final reopenedClient = harness.engine.activeNativeClient! as FakeLibMpvClient;
    expect(reopenedClient.trackList.last.externalFilename, contains('本地測試'));
    await reopened.selectSubtitleChoice(reopened.state.subtitles.first);
    expectTracks(reopened, cached: true, selectedSubset: false);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    await reopened.selectSubtitleChoice(reopened.state.subtitles.last);
    expectTracks(reopened, cached: true, selectedSubset: true);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    await reopened.setSubtitleOpenCcMode(SubtitleOpenCcMode.none);
    expectTracks(reopened, cached: true, selectedSubset: true);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(reopenedClient.trackList.last.externalFilename, contains('本地测试'));
    await reopened.closeSession();

    final original = await openEpisode(tracks: 2);
    expectTracks(original, cached: true, selectedSubset: true);
    expect(original.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(uploads, [_ass, traditional]);
    await original.closeSession();
  });

  test('暂停时双外挂选中简体子集轨，转繁、转简和还原始终保留日文、字库和两个原轨', () async {
    const lyric = '脚印与孤独 轉換';
    const jp = '足跡と孤独';
    final source = _ass
        .replaceFirst(
          'Style: Default,TestFont,40',
          'Style: EDCN-CHS,华康翩翩体W5P,40\n'
              'Style: EDCN-CHT,華康翩翩體W5P,40\nStyle: EDJP,TestFont,36',
        )
        .replaceFirst(
          '0:00:01.00,0:00:03.00,Default,,0,0,0,,本地测试',
          '0:22:17.00,0:22:19.00,EDCN-CHS,,0,0,0,,$lyric\n'
              'Dialogue: 0,0:22:17.00,0:22:19.00,EDJP,,0,0,0,,$jp',
        );
    subtitle.writeAsStringSync(source);
    final second = File('${harness.tempDir.path}/01.cht.ass')..writeAsStringSync(_ass.replaceFirst('本地测试', '另一条字幕'));
    final controller = await openEpisode(tracks: 2);
    final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    client.properties['pause'] = true;
    final originals = List.of(client.trackList);
    await controller.selectSubtitleChoice(controller.state.subtitles.singleWhere((s) => s.title == '01.chs.ass'));
    await controller.applyCloudSubsetToCurrentSubtitle();
    void check(SubtitleOpenCcMode mode, String text) {
      final current = controller.state.subtitles.singleWhere((s) => s.selected);
      expect(current.title, '01.chs.ass');
      expect(current.isCloudSubset, isTrue);
      expect(controller.state.subtitleOpenCcMode, mode);
      expect(client.getPropertyString('sid'), current.mpvTrackId.toString());
      expect(client.trackList, hasLength(3));
      expect(client.trackList.take(2), originals);
      final ass = client.trackList.singleWhere((t) => t.id == current.mpvTrackId).externalFilename!;
      expect(ass, contains('[Fonts]'));
      final traditional = mode == SubtitleOpenCcMode.toTraditional;
      expect(ass, contains('${traditional ? 'EDCN-CHT' : 'EDCN-CHS'},,0,0,0,,$text'));
      expect(ass, contains(traditional ? '華康翩翩體W5P.ttf' : '华康翩翩体W5P.ttf'));
      expect(ass, contains('EDJP,,0,0,0,,$jp'));
      expect(client.getPropertyString('sub-fonts-dir'), isNotEmpty);
    }

    check(SubtitleOpenCcMode.none, lyric);
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    check(SubtitleOpenCcMode.toTraditional, '腳印與孤獨 轉換');
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toSimplified);
    check(SubtitleOpenCcMode.toSimplified, '脚印与孤独 转换');
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.none);
    check(SubtitleOpenCcMode.none, lyric);
    expect(uploads, [
      _ass,
      source,
      source.replaceFirst(',EDCN-CHS,,', ',EDCN-CHT,,').replaceFirst(lyric, '腳印與孤獨 轉換'),
      source.replaceFirst(lyric, '脚印与孤独 转换'),
    ]);
    expect(subtitle.readAsStringSync(), source);
    expect(second.readAsStringSync(), contains('另一条字幕'));
    await controller.closeSession();
  });

  for (final noTrack in [true, false]) {
    test('${noTrack ? '播放器未添加同名新轨' : '本机字库入池失败'}时保留旧子集轨、字库与重进模式', () async {
      final controller = await openEpisode(tracks: 2);
      final client = harness.engine.activeNativeClient! as FakeLibMpvClient;
      final previous = client.trackList.last;
      final dir = client.getPropertyString('sub-fonts-dir');
      suppressMount = noTrack;
      final pool = await PlaybackStoragePaths.ensureFontPoolDir(harness.storageRoot);
      final blocked = File(pool.path);
      if (!noTrack) {
        await pool.rename('${pool.path}.saved');
        await blocked.create();
      }
      try {
        await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
      } finally {
        suppressMount = false;
        if (!noTrack) {
          await blocked.delete();
          await Directory('${pool.path}.saved').rename(pool.path);
        }
      }
      expectTracks(controller, cached: true, selectedSubset: true);
      expect(client.trackList.last, previous);
      expect(client.getPropertyString('sub-fonts-dir'), dir);
      expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
      expect(controller.state.transientNotice?.isError, isTrue);
      await controller.closeSession();
      final reopened = await openEpisode(tracks: 2);
      expectTracks(reopened, cached: true, selectedSubset: true);
      expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
      await reopened.closeSession();
    });
  }

  test('转换后子集化失败保留原先子集轨和模式，不覆盖下次进入的选择', () async {
    final controller = await openEpisode(tracks: 2);
    final selected = controller.state.subtitles.last.mpvTrackId;
    failUpload = true;
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitles.last.mpvTrackId, selected);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(controller.state.isApplyingCloudSubset, isFalse);
    expect(controller.state.transientNotice?.isError, isTrue);
    expect(uploads, [_ass, _ass.replaceFirst('本地测试', '本地測試')]);
    await controller.closeSession();
    final reopened = await openEpisode(tracks: 2);
    expectTracks(reopened, cached: true, selectedSubset: true);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(uploads, hasLength(2));
    await reopened.closeSession();
  });

  test('子集轨已选中时撤销授权，切换繁简不上传也不切回原轨', () async {
    final controller = await openEpisode(tracks: 2);
    coordinator.revokeOriginAndCancel(endpoint);
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(controller.state.transientNotice?.isError, isTrue);
    expect(uploads, [_ass]);
    await controller.closeSession();
  });

  test('服务返回的字库缺少繁体字时提示缺字并保留原先子集', () async {
    final controller = await openEpisode(tracks: 2);
    omitTraditional = true;
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(controller.state.transientNotice?.message, contains('缺少'));
    expect(uploads, [_ass, _ass.replaceFirst('本地测试', '本地測試')]);
    await controller.closeSession();
  });

  test('服务仅回显字幕时保留原有轨道和模式，不把无字库的正文当作子集轨', () async {
    final controller = await openEpisode(tracks: 2);
    echoOnly = true;
    final before = controller.state.subtitles.last.mpvTrackId;
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitles.last.mpvTrackId, before);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(controller.state.transientNotice?.isError, isTrue);
    await controller.closeSession();
    final reopened = await openEpisode(tracks: 2);
    expectTracks(reopened, cached: true, selectedSubset: true);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(uploads, hasLength(2));
    await reopened.closeSession();
  });

  test('原轨连续点击转繁体和子集化，等待转换完成再上传', () async {
    final controller = await openEpisode(tracks: 2);
    await controller.selectSubtitleChoice(controller.state.subtitles.first);
    final conversion = controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    final subset = controller.applyCloudSubsetToCurrentSubtitle();
    await Future.wait([conversion, subset]);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    expect(uploads, [_ass, _ass.replaceFirst('本地测试', '本地測試')]);
    await controller.closeSession();
  });

  test('等待本地简繁转换时更换地址，不把旧请求发送给新服务', () async {
    final controller = await openEpisode(tracks: 2);
    await controller.selectSubtitleChoice(controller.state.subtitles.first);
    final conversion = controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    final subset = controller.applyCloudSubsetToCurrentSubtitle();
    harness.preferencesStore.updateCloudSubsetSettings(endpointUrl: endpoint.resolve('/another').toString());
    await Future.wait([conversion, subset]);
    expect(controller.state.subtitles.singleWhere((s) => s.selected).isCloudSubset, isFalse);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    expect(controller.state.transientNotice?.isError, isTrue);
    expect(uploads, [_ass]);
    await controller.closeSession();
  });

  test('从繁体子集轨手动添加新字幕，先挂原文再处理，两个文件的模式各自恢复', () async {
    final controller = await openEpisode(tracks: 2);
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    final additional = File('${harness.tempDir.path}/another.ass');
    final text = _ass.replaceFirst('本地测试', '字幕测试');
    additional.writeAsStringSync(text);
    harness.filePicker.nextSubtitle = additional.path;
    await controller.pickAndAddExternalSubtitle();
    final added = controller.state.subtitles.singleWhere((s) => s.selected);
    expect(added.externalPath, additional.path);
    expect(added.isCloudSubset, isFalse);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(uploads, hasLength(2));
    await controller.applyCloudSubsetToCurrentSubtitle();
    final pair = controller.state.subtitles.where((s) => s.externalPath == additional.path);
    expect(pair.map((s) => s.isCloudSubset), [false, true]);
    expect(pair.last.selected, isTrue);
    expect(uploads.last, text);
    await controller.closeSession();
    final reopened = await openEpisode(tracks: 4);
    expect(reopened.state.subtitles.singleWhere((s) => s.selected).title, 'another.ass');
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    final firstSubset = reopened.state.subtitles.firstWhere((s) => s.isCloudSubset && s.title == '01.chs.ass');
    await reopened.selectSubtitleChoice(firstSubset);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    expect(uploads, hasLength(3));
    await reopened.closeSession();
  });

  test('已挂载轨切换简繁时不向新配置的服务地址发送字幕', () async {
    final controller = await openEpisode(tracks: 2);
    harness.preferencesStore.updateCloudSubsetSettings(endpointUrl: endpoint.resolve('/changed').toString());
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(controller.state.transientNotice?.message, contains('服务地址'));
    expect(uploads, [_ass]);
    await controller.closeSession();
  });

  test('先在原轨转繁体不发请求，手动子集化后精确恢复最后选择和模式', () async {
    final controller = await openEpisode(tracks: 2);
    await controller.selectSubtitleChoice(controller.state.subtitles.first);
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    expect(controller.state.subtitles.singleWhere((s) => s.selected).isCloudSubset, isFalse);
    expect(uploads, [_ass]);
    await controller.applyCloudSubsetToCurrentSubtitle();
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    await controller.selectSubtitleChoice(controller.state.subtitles.first);
    await controller.closeSession();

    final reopened = await openEpisode(tracks: 2);
    expectTracks(reopened, cached: true, selectedSubset: false);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    await reopened.selectSubtitleChoice(reopened.state.subtitles.last);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.toTraditional);
    expect(uploads, [_ass, _ass.replaceFirst('本地测试', '本地測試')]);
    await reopened.closeSession();
  });

  test('切换模式的请求尚未结束时切回原轨，迟到的响应不能重新选中子集轨', () async {
    final controller = await openEpisode(tracks: 2);
    final started = requestStarted = Completer<void>();
    final finish = finishResponse = Completer<void>();
    addTearDown(() {
      if (!finish.isCompleted) finish.complete();
    });
    final converting = controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    await started.future.timeout(const Duration(seconds: 5));
    await controller.selectSubtitleChoice(controller.state.subtitles.first);
    finish.complete();
    await converting;
    expectTracks(controller, cached: true, selectedSubset: false);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    expect(controller.state.isApplyingCloudSubset, isFalse);
    await controller.closeSession();
    final reopened = await openEpisode(tracks: 2);
    expectTracks(reopened, cached: true, selectedSubset: false);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
    await reopened.closeSession();
  });

  for (final revoke in [true, false]) {
    test('切换模式期间${revoke ? '撤权' : '关闭云端子集化'}后不挂载迟到的字库', () async {
      final controller = await openEpisode(tracks: 2);
      final before = controller.state.subtitles.last.mpvTrackId;
      final started = requestStarted = Completer<void>();
      final finish = finishResponse = Completer<void>();
      addTearDown(() {
        if (!finish.isCompleted) finish.complete();
      });
      final converting = controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
      await started.future.timeout(const Duration(seconds: 5));
      if (revoke) {
        coordinator.revokeOriginAndCancel(endpoint);
      } else {
        harness.preferencesStore.updateCloudSubsetSettings(enabled: false);
      }
      finish.complete();
      await converting;
      expectTracks(controller, cached: true, selectedSubset: true);
      expect(controller.state.subtitles.last.mpvTrackId, before);
      expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.none);
      expect(controller.state.isApplyingCloudSubset, isFalse);
      expect(controller.state.transientNotice?.isError, isTrue);
      await controller.closeSession();

      final reopened = await openEpisode(tracks: 1);
      expectTracks(reopened, cached: false, selectedSubset: false);
      expect(uploads, hasLength(2));
      await reopened.closeSession();
    });
  }

  test('快速切换简繁时只保留最后的模式，相同正文可复用缓存且不丢失选项', () async {
    final controller = await openEpisode(tracks: 2);
    final started = requestStarted = Completer<void>();
    final finish = finishResponse = Completer<void>();
    addTearDown(() {
      if (!finish.isCompleted) finish.complete();
    });
    final first = controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toTraditional);
    await started.future.timeout(const Duration(seconds: 5));
    await controller.setSubtitleOpenCcMode(SubtitleOpenCcMode.toSimplified);
    finish.complete();
    await first;
    expectTracks(controller, cached: true, selectedSubset: true);
    expect(controller.state.subtitleOpenCcMode, SubtitleOpenCcMode.toSimplified);
    expect(controller.state.isApplyingCloudSubset, isFalse);
    await controller.closeSession();
    final reopened = await openEpisode(tracks: 2);
    expectTracks(reopened, cached: true, selectedSubset: true);
    expect(reopened.state.subtitleOpenCcMode, SubtitleOpenCcMode.toSimplified);
    expect(uploads, hasLength(2));
    await reopened.closeSession();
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
