import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/video_test_harness.dart';

Future<void> _capture(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_TRACK_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('track_full_page_capture')),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      Directory(root).createSync(recursive: true);
      File('$root/$name.png').writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  });
}

void main() {
  late VideoTestHarness harness;
  late VideoPlaybackController controller;
  late VideoLaunchRequest request;
  late FakeLibMpvClient client;
  final clients = <FakeLibMpvClient>[];

  // 原生模拟客户端的异步文件及字体准备须在真实时钟下完成。
  setUp(() async {
    clients.clear();
    harness = await VideoTestHarness.create(
      platform: KonataPlatform.androidPhone,
    );
    addTearDown(harness.dispose);
    final seeded = await harness.seedSampleAnime();
    controller = harness.createController(
      libMpvClientFactory: () {
        final next = FakeLibMpvClient();
        clients.add(next);
        return next;
      },
      enablePeriodicTimers: false,
    );
    addTearDown(controller.dispose);
    request = VideoLaunchRequest(workId: seeded.work.id, initialPlaying: false);
    await controller.initialize(request).timeout(const Duration(seconds: 25));
    client = harness.engine.activeNativeClient! as FakeLibMpvClient;
    client.trackList = [
      for (var i = 0; i < 66; i++)
        MpvTrackInfo(
          id: 101 + i,
          type: MpvTrackType.subtitle,
          lang: i == 65 ? 'fra' : 'eng',
          title: i == 65 ? 'Unique SDH' : 'Full $i',
          codec: i == 65 ? 'hdmv_pgs_subtitle' : 'subrip',
          selected: i == 0,
        ),
      for (var i = 0; i < 24; i++)
        MpvTrackInfo(
          id: 201 + i,
          type: MpvTrackType.audio,
          lang: 'jpn',
          title: i == 23 ? 'Unique Commentary' : 'Main $i',
          codec: i == 23 ? 'aac' : 'flac',
          channelCount: i == 23 ? 2 : 6,
          selected: i == 0,
        ),
    ];
    client.properties['sid'] = '101';
    client.properties['aid'] = '201';
    client.emitEvent(const MpvFileLoadedEvent());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    controller.handleDurationUpdate(1200);
    controller.handlePositionUpdate(65);
  });

  testWidgets('手机完整播放页大字与键盘缩高保留多轨查询、选择和原会话', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(810, 386);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 12, bottom: 18, right: 28);
    tester.view.viewPadding = const FakeViewPadding(
      top: 12,
      bottom: 18,
      right: 28,
    );
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    // 行高验收使用应用实际中文字体，避免默认测试方块字体改变断行。
    await tester.runAsync(() async {
      const relative = 'apps/konata/assets/fonts/KonataNotoCJK-VF.ttf';
      final rootFont = File(relative);
      final file = rootFont.existsSync()
          ? rootFont
          : File('../../../$relative');
      final font = FontLoader('KonataNotoCJK')
        ..addFont(file.readAsBytes().then(ByteData.sublistView));
      await font.load();
      final path = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
      if (Platform.environment['KONATA_TRACK_CAPTURE'] != null &&
          path != null) {
        final icons = FontLoader('MaterialIcons')
          ..addFont(File(path).readAsBytes().then(ByteData.sublistView));
        await icons.load();
      }
    });
    expect(controller.state.subtitles.length, 66);
    expect(controller.state.audioTracks.length, 24);
    final episode = controller.state.currentEpisode.id;
    final variant = controller.state.currentVariant.id;
    final mediaEpoch = harness.engine.physicalMediaEpoch;
    final loadCount = client.commands
        .where((c) => c.first == 'loadfile')
        .length;
    expect(loadCount, greaterThan(0));

    final subButton = find.byKey(
      const ValueKey('video_subtitles_sheet_button'),
    );
    final audioButton = find.byKey(const ValueKey('video_audio_sheet_button'));
    final sheet = find.byKey(const ValueKey('video_side_sheet'));
    final edit = find.descendant(
      of: find.byKey(const ValueKey('video_track_search')),
      matching: find.byType(EditableText),
    );
    final target = find.byKey(const ValueKey('video_track_id:166'));
    final list = find.byKey(const ValueKey('video_track_scroll'));

    try {
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('track_full_page_capture'),
          child: wrapVideoTestApp(
            child: EmbeddedVideoPage(request: request, controller: controller),
          ),
        ),
      );
      await tester.pump();
      expect(subButton.hitTestable(), findsOneWidget);
      await tester.tap(subButton);
      await tester.pumpAndSettle();
      expect(sheet, findsOneWidget);
      expect(edit.hitTestable(), findsOneWidget);
      final sidBefore = client.properties['sid'];
      client.stringWrites.clear();
      await tester.enterText(edit, 'fr pgs');
      await tester.pumpAndSettle();
      expect(client.properties['sid'], sidBefore);
      expect(client.stringWrites.where((w) => w.$1 == 'sid'), isEmpty);

      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      tester.view.padding = const FakeViewPadding(top: 12, right: 28);
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(edit).controller.text, 'fr pgs');
      expect(tester.widget<EditableText>(edit).focusNode.hasFocus, isTrue);
      expect(target.hitTestable(), findsOneWidget);
      await _capture(tester, 'keyboard-2x');
      debugPrint(
        '键盘缩高：轨道 ${tester.getRect(target)}，列表 ${tester.getRect(list)}，搜索 ${tester.getRect(edit)}',
      );
      expect(
        tester.getRect(target).bottom,
        lessThanOrEqualTo(tester.getRect(list).bottom + .5),
      );
      expect(
        find.byKey(const ValueKey('video_track_disable')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('video_track_add_external')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(client.properties['sid'].toString(), '166');

      tester.view.viewInsets = FakeViewPadding.zero;
      tester.view.padding = const FakeViewPadding(
        top: 12,
        bottom: 18,
        right: 28,
      );
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(edit).controller.text, 'fr pgs');
      expect(
        controller.state.subtitles
            .singleWhere((s) => s.mpvTrackId == 166)
            .selected,
        isTrue,
      );

      await _capture(tester, 'keyboard-restored-selection');
      final close = find.descendant(
        of: sheet,
        matching: find.byType(KonataGlassCloseButton),
      );
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      await tester.tap(audioButton);
      await tester.pumpAndSettle();
      expect(sheet, findsOneWidget);
      final aidBefore = client.properties['aid'];
      await tester.enterText(edit, 'jpn aac commentary');
      await tester.pumpAndSettle();
      expect(client.properties['aid'], aidBefore);
      final audio = find.byKey(const ValueKey('video_track_id:224'));
      expect(audio.hitTestable(), findsOneWidget);
      await _capture(tester, 'audio-filtered');
      await tester.tap(audio);
      await tester.pumpAndSettle();
      expect(client.properties['aid'].toString(), '224');
      expect(controller.state.trackMemory.audioTitle, 'Unique Commentary');
      expect(harness.engine.physicalMediaEpoch, mediaEpoch);
      expect(harness.engine.activeNativeClient, same(client));
      expect(client.isDisposed, isFalse);
      expect(
        client.commands.where((c) => c.first == 'loadfile').length,
        loadCount,
      );
      expect(controller.state.currentEpisode.id, episode);
      expect(controller.state.currentVariant.id, variant);
      expect(controller.positionNotifier.value.inSeconds, 65);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });
}
