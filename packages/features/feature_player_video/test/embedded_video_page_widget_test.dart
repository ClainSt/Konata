import 'dart:async';
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/video_test_harness.dart';

void main() {
  testWidgets('画质、渲染管线和输出模式下拉在宽窗保持紧凑，窄窗可选', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final harness = await VideoTestHarness.create(
      platform: KonataPlatform.windows,
    );
    addTearDown(harness.dispose);
    final panel = wrapVideoTestApp(
      dependencies: harness.buildDependencies(),
      child: const SingleChildScrollView(child: SettingsPlayersPanel()),
    );
    for (final (size, scale) in const [
      (Size(1100, 900), 1.0),
      (Size(320, 720), 1.5),
    ]) {
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(panel);
      await tester.pumpAndSettle();
      for (final (control, widthLimit, option) in [
        (
          find.byType(KonataDropdown<VideoQualityPreset>),
          230.0,
          VideoQualityPreset.values[1].label,
        ),
        (
          find.byType(KonataDropdown<VideoOutputPipelineMode>),
          340.0,
          VideoOutputPipelineMode.values.first.label,
        ),
        (
          find.byKey(const ValueKey('video_audio_route_mode')),
          190.0,
          'WASAPI 独占',
        ),
      ]) {
        await tester.ensureVisible(control);
        await tester.pumpAndSettle();
        expect(
          tester.getSize(control).width,
          lessThanOrEqualTo(scale == 1 ? widthLimit : size.width),
        );
        await tester.tap(control);
        await tester.pumpAndSettle();
        final menu = find.descendant(
          of: find.byType(CompositedTransformFollower),
          matching: find.byType(KonataGlassPanel),
        );
        final bounds = tester.getRect(menu);
        expect(
          bounds.width,
          lessThanOrEqualTo(scale == 1 ? widthLimit : size.width - 24),
        );
        expect(bounds.left, greaterThanOrEqualTo(11.9));
        expect(bounds.right, lessThanOrEqualTo(size.width - 11.9));
        final row = find.descendant(of: menu, matching: find.text(option));
        expect(row.hitTestable(), findsOneWidget);
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(menu, findsNothing);
      }
      expect(tester.takeException(), isNull);
    }
  });

  for (final scenario in const [
    (fontScale: 1.0, keyboard: false, topOnly: false, name: '标准字号'),
    (fontScale: 1.6, keyboard: false, topOnly: false, name: '大字号触屏'),
    (fontScale: 1.6, keyboard: true, topOnly: false, name: '大字号键盘与鼠标'),
    (fontScale: 1.6, keyboard: false, topOnly: true, name: '不足48与立即画中画'),
  ]) {
    final fontScale = scenario.fontScale;
    final keyboard = scenario.keyboard;
    final name = scenario.name;
    final topOnly = scenario.topOnly;
    testWidgets('短横屏详细信息跟随安全左上及实测胶囊边界：$name', (tester) async {
      final size = Size(704, topOnly ? 198 : 340);
      final notch = Rect.fromLTWH(672, topOnly ? 80 : 126, 32, topOnly ? 38 : 76);
      const safe = FakeViewPadding(top: 12, bottom: 18, right: 32);
      const delay = Duration(seconds: 3);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.padding = safe;
      tester.view.viewPadding = safe;
      tester.view.displayFeatures = [
        DisplayFeature(
          bounds: notch,
          type: DisplayFeatureType.cutout,
          state: DisplayFeatureState.unknown,
        ),
      ];
      tester.platformDispatcher.textScaleFactorTestValue = fontScale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      final client = FakeLibMpvClient();
      final otherOne = FocusNode(debugLabel: 'probe_fixture_other_one');
      final otherTwo = FocusNode(debugLabel: 'probe_fixture_other_two');
      addTearDown(otherOne.dispose);
      addTearDown(otherTwo.dispose);
      late final VideoPlaybackController controller;
      late final VideoLaunchRequest request;
      await tester.runAsync(() async {
        final harness = await VideoTestHarness.create(
          platform: KonataPlatform.androidPhone,
        );
        addTearDown(harness.dispose);
        final seeded = await harness.seedSampleAnime();
        controller = harness.createController(
          libMpvClientFactory: () => client,
          enablePeriodicTimers: false,
        );
        addTearDown(controller.dispose);
        request = VideoLaunchRequest(workId: seeded.work.id);
        await controller.initialize(request).timeout(
          const Duration(seconds: 10),
        );
        await controller.setPlaying(false);
        controller.handleDurationUpdate(1441);
        controller.handlePositionUpdate(43);
      });

      await tester.pumpWidget(
        wrapVideoTestApp(
          child: EmbeddedVideoPage(
            request: request,
            controller: controller,
            autoHideDelay: delay,
            playerSidePanels: [
              if (keyboard)
                PlayerSidePanelContribution(
                  id: 'probe_focus_fixture',
                  label: '轨道内键盘控件',
                  iconKey: 'subtitles',
                  order: 12,
                  supportedModes: const {PlayerMediaMode.video},
                  viewBuilder: (_) => Column(
                    children: [
                      Focus(focusNode: otherOne, child: const Text('焦点一')),
                      Focus(focusNode: otherTwo, child: const Text('焦点二')),
                    ],
                  ),
                ),
            ],
          ),
        ),
      );
      await tester.pump();
      const topKey = ValueKey('embedded_video_top_bar');
      const bottomKey = ValueKey('embedded_video_bottom_capsule');
      final top = find.byKey(topKey);
      final bottom = find.byKey(bottomKey);
      final play = find.byKey(const ValueKey('video_play_pause_button'));
      final probe = find.byKey(const ValueKey('video_probe_overlay'));
      final toggle = find.byKey(const ValueKey('video_probe_toggle_button'));
      final showAll = find.byKey(const ValueKey('video_probe_show_all_button'));
      final dialog = find.byKey(const ValueKey('video_probe_all_dialog'));
      final scroll = find.byKey(const ValueKey('video_probe_all_scroll'));
      final close = find.byKey(const ValueKey('video_probe_all_close'));
      expect(probe, findsNothing);
      expect(tester.widget<KonataCapsuleIconButton>(toggle).tooltip, '详细信息');
      if (fontScale == 1.0) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(probe, findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(probe, findsNothing);
      }
      client.setPropertyInt64('video-params/w', 1920);
      client.setPropertyInt64('video-params/h', 1080);
      client.setPropertyString('video-codec', 'hevc');
      await tester.tap(toggle.hitTestable());
      await tester.pump();
      await tester.pump();
      expect(controller.state.probeStats.videoWidth, 1920);
      expect(controller.state.probeStats.videoCodec, 'hevc');

      if (topOnly) {
        expect(showAll, findsNothing);
        final bounds = tester.getRect(toggle);
        final topBounds = tester.getRect(top);
        final bottomBounds = tester.getRect(bottom);
        final gap = bottomBounds.top - topBounds.bottom - 16;
        debugPrint(
          '夹层净高=$gap 回退顶栏入口=$bounds 顶栏=$topBounds 底栏=$bottomBounds',
        );
        expect(gap, inInclusiveRange(0, 47.9));
        expect(tester.widget<KonataCapsuleIconButton>(toggle).tooltip, '查看全部统计');
        expect(toggle.hitTestable(), findsOneWidget);
        expect(bounds.width, greaterThanOrEqualTo(48));
        expect(bounds.height, greaterThanOrEqualTo(48));
        expect(topBounds.inflate(.1).contains(bounds.bottomRight), isTrue);
        expect(bounds.bottom, lessThanOrEqualTo(bottomBounds.top));
        final navigator = Navigator.of(tester.element(toggle), rootNavigator: true);
        const otherRoute = ValueKey('video_probe_unrelated_route');

        // 真实点击后不制造任何等待帧；同时推无关路由并触发原生画中画通知。
        await tester.tap(toggle.hitTestable());
        unawaited(navigator.push<void>(PageRouteBuilder<void>(
          opaque: false,
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, _, _) => const SizedBox.expand(key: otherRoute),
        )));
        controller.setSystemPipActive(true);
        await tester.pump();
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
        expect(find.byKey(otherRoute), findsOneWidget);
        expect(top, findsNothing);
        expect(bottom, findsNothing);
        expect(probe, findsNothing);
        expect(controller.positionNotifier.value, const Duration(seconds: 43));

        navigator.pop();
        controller.setSystemPipActive(false);
        await tester.pumpAndSettle();
        expect(find.byKey(otherRoute), findsNothing);
        expect(tester.widget<KonataCapsuleIconButton>(toggle).tooltip, '查看全部统计');
        await tester.tap(toggle.hitTestable());
        await tester.pumpAndSettle();
        expect(dialog, findsOneWidget);
        expect(tester.getRect(scroll).height, greaterThan(0));
        await tester.tap(close.hitTestable());
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
        expect(tester.getRect(toggle), bounds);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        return;
      }

      final text = find.descendant(
        of: probe,
        matching: find.byType(KonataOsdStrokedText),
      );
      final title = find.descendant(
        of: probe,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is KonataOsdStrokedText &&
              widget.text.startsWith('Player · '),
        ),
      );
      Rect titleBounds() {
        final paragraph = tester.renderObject<RenderBox>(
          find.descendant(of: title, matching: find.byType(RichText)).last,
        );
        return Rect.fromPoints(
          paragraph.localToGlobal(Offset.zero),
          paragraph.localToGlobal(paragraph.size.bottomRight(Offset.zero)),
        );
      }

      expect(probe, findsOneWidget);
      expect(play.hitTestable(), findsOneWidget);
      final shownPanel = tester.getRect(probe);
      final topBar = tester.getRect(top);
      final bottomBar = tester.getRect(bottom);
      final shownTitle = titleBounds();
      List<String> clippedMetrics(Rect viewport) {
        final limit = viewport.inflate(.1);
        return [
          for (final metric in tester.widgetList<KonataOsdStrokedText>(text))
            if (!(limit.contains(tester.getRect(find.byWidget(metric)).topLeft) &&
                limit.contains(tester.getRect(find.byWidget(metric)).bottomRight)))
              metric.text,
        ];
      }

      final shownClipped = clippedMetrics(shownPanel);
      debugPrint(
        '统计字号=$fontScale 状态=控件显示 视窗=$shownPanel 标题=$shownTitle '
        '顶栏=$topBar 底栏=$bottomBar 裁切=$shownClipped',
      );
      expect(shownTitle.left, inInclusiveRange(notch.width, notch.width + 24));
      expect(
        shownTitle.top,
        inInclusiveRange(topBar.bottom, topBar.bottom + 24),
      );
      expect(shownPanel.bottom, lessThanOrEqualTo(bottomBar.top + .1));
      expect(shownPanel.right, lessThanOrEqualTo(size.width - notch.width));
      final titleFont = tester.widget<KonataOsdStrokedText>(title);
      expect(titleFont.fontSize, KonataTheme.fontSizeBodyXs);
      final richTitle = find.descendant(
        of: title,
        matching: find.byType(RichText),
      ).last;
      expect(
        shownTitle.height,
        closeTo(tester.renderObject<RenderBox>(richTitle).size.height, .1),
        reason: '必须按设置字号绘制，不能由外层统一缩字',
      );
      expect(
        tester.widget<RichText>(richTitle).textScaler.scale(titleFont.fontSize),
        closeTo(titleFont.fontSize * fontScale, .1),
      );

      const headers = ['File / System:', 'Video:', 'Audio:', 'Cache / Sync:'];
      const labels = [
        '引擎', '硬解与输出', '封装与编码',
        '分辨率', '像素格式', '帧率', '同步与丢帧', '色彩管线', '动态范围',
        '缩放与抖动', '着色器链', '音频规格', '音频输出', '缓存', '延迟', '进度',
      ];
      Iterable<KonataOsdStrokedText> rows(Finder root) => tester
          .widgetList<KonataOsdStrokedText>(find.descendant(
            of: root,
            matching: find.byType(KonataOsdStrokedText),
          ));

      void verifyAll(Finder root, double position) {
        final metrics = rows(root).map((entry) => entry.text).toList();
        expect(metrics.where(headers.contains), orderedEquals(headers));
        final actualLabels = <String>[];
        final values = <String, String>{};
        for (var index = 0; index < metrics.length; index++) {
          final metric = metrics[index];
          final separator = metric.indexOf(' · ');
          final label = separator < 0 ? metric : metric.substring(0, separator);
          if (!labels.contains(label)) continue;
          actualLabels.add(label);
          values[label] = separator < 0
              ? metrics[index + 1]
              : metric.substring(separator + 3);
        }
        expect(actualLabels, orderedEquals(labels));
        expect(values['分辨率'], startsWith('1920×1080 → '));
        expect(values['封装与编码'], contains('HEVC'));
        expect(values['缓存'], contains('0 MB'));
        expect(values['延迟'], '字幕 0.00s / 音频 0.00s');
        expect(
          values['进度'],
          startsWith(
            '${PlaybackFormatters.formatMediaDuration(position)} / '
            '${PlaybackFormatters.formatMediaDuration(1441)}',
          ),
        );
      }

      void verifyButton(Rect panel) {
        expect(showAll.hitTestable(), findsOneWidget);
        final button = tester.getRect(showAll);
        expect(button.height, greaterThanOrEqualTo(44));
        expect(panel.inflate(.1).contains(button.topLeft), isTrue);
        expect(panel.inflate(.1).contains(button.bottomRight), isTrue);
        for (final row in rows(probe)) {
          expect(tester.getRect(find.byWidget(row)).bottom, lessThan(button.top));
        }
      }

      Future<void> openAll() async {
        if (keyboard) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          expect(FocusManager.instance.primaryFocus?.debugLabel, 'video_probe_all');
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        } else {
          await tester.tap(showAll.hitTestable());
        }
        await tester.pumpAndSettle();
        expect(dialog, findsOneWidget);
        expect(close.hitTestable(), findsOneWidget);
      }

      final loads = client.commands.where((command) => command.first == 'loadfile').length;
      final shownOverflow = showAll.evaluate().isNotEmpty;
      if (shownOverflow) {
        expect(fontScale, 1.6);
        verifyButton(shownPanel);
        await openAll();
        verifyAll(dialog, 43);
        final volume = controller.state.volume;
        final viewport = tester.getRect(scroll);
        final scrollController = tester.widget<SingleChildScrollView>(scroll).controller!;
        final viewed = <String>{};
        void recordVisible() {
          final visible = viewport.inflate(.1);
          for (final metric in rows(dialog)) {
            final bounds = tester.getRect(find.byWidget(metric));
            if (visible.contains(bounds.topLeft) &&
                visible.contains(bounds.bottomRight)) {
              viewed.add(metric.text);
            }
          }
        }

        recordVisible();
        expect(viewed, contains(headers.first));
        expect(viewed, isNot(contains(headers.last)));
        for (var page = 0; page < 24 && scrollController.position.extentAfter > .1; page++) {
          if (keyboard) {
            await tester.sendEventToBinding(PointerScrollEvent(
              kind: PointerDeviceKind.mouse,
              position: viewport.center,
              scrollDelta: const Offset(0, 80),
            ));
          } else {
            await tester.timedDrag(
              scroll,
              const Offset(0, -80),
              const Duration(milliseconds: 400),
            );
          }
          await tester.pumpAndSettle();
          recordVisible();
        }
        expect(scrollController.offset, greaterThan(0));
        expect(scrollController.position.extentAfter, lessThanOrEqualTo(.1));
        expect(viewed, containsAll(rows(dialog).map((metric) => metric.text)));
        expect(controller.state.volume, volume, reason: '滚轮不得穿透调音量');
        debugPrint(
          '统计字号=$fontScale 完整面板视口=$viewport 实际滚动=${scrollController.offset} '
          '逐行可见=${viewed.length} 键鼠=$keyboard',
        );
        if (keyboard) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          final closeFocus = find.descendant(of: close, matching: find.byType(Focus)).first;
          expect(Focus.of(tester.element(find.descendant(
            of: closeFocus,
            matching: find.byType(KonataPillButton),
          ))).hasPrimaryFocus, isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        } else {
          await tester.tap(close.hitTestable());
        }
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
        if (keyboard) {
          expect(FocusManager.instance.primaryFocus?.debugLabel, 'video_probe_all');
        }
        expect(tester.getRect(probe), shownPanel);
        expect(controller.positionNotifier.value, const Duration(seconds: 43));
      } else {
        verifyAll(probe, 43);
      }

      await tester.tap(play.hitTestable());
      await tester.pump();
      expect(controller.state.isPlaying, isTrue);
      controller.handlePositionUpdate(44);
      await tester.pump(delay + const Duration(milliseconds: 100));
      await tester.pump();
      expect(top, findsNothing);
      expect(bottom, findsNothing);
      expect(probe, findsOneWidget);
      final hiddenTitle = titleBounds();
      expect(hiddenTitle.left, closeTo(shownTitle.left, 1));
      expect(hiddenTitle.top, inInclusiveRange(safe.top, safe.top + 24));
      expect(hiddenTitle.top, lessThan(shownTitle.top));
      expect(
        tester.getRect(probe).bottom,
        lessThanOrEqualTo(size.height - safe.bottom),
      );
      expect(controller.positionNotifier.value, const Duration(seconds: 44));
      final hiddenPanel = tester.getRect(probe);
      final hiddenClipped = clippedMetrics(hiddenPanel);
      expect(showAll, findsNothing, reason: '控件隐去后有足够高度自然完整显示');
      verifyAll(probe, 44);
      debugPrint(
        '统计字号=$fontScale 状态=控件隐藏 视窗=$hiddenPanel 标题=$hiddenTitle '
        '裁切=$hiddenClipped',
      );

      // 统计正文不截住横屏的实际画面点击；控件复现后重新测量，而非借用上一帧布局。
      await tester.tapAt(const Offset(620, 168));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(top, findsOneWidget);
      expect(bottom, findsOneWidget);
      expect(play.hitTestable(), findsOneWidget);
      final revealedPanel = tester.getRect(probe);
      final revealedTitle = titleBounds();
      final revealedClipped = clippedMetrics(revealedPanel);
      debugPrint(
        '统计字号=$fontScale 状态=控件重现 视窗=$revealedPanel 标题=$revealedTitle '
        '底栏=${tester.getRect(bottom)} 裁切=$revealedClipped',
      );
      expect(revealedTitle.top, closeTo(shownTitle.top, .1));
      expect(revealedPanel.bottom, lessThanOrEqualTo(tester.getRect(bottom).top));
      if (showAll.evaluate().isNotEmpty) {
        expect(shownOverflow, isTrue);
        verifyButton(revealedPanel);
        await openAll();
        verifyAll(dialog, 44);
        controller.handlePositionUpdate(45);
        if (keyboard) {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        } else {
          await tester.binding.handlePopRoute();
        }
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
        expect(controller.state.isPlaying, isTrue);
        expect(controller.positionNotifier.value, const Duration(seconds: 45));
      } else {
        verifyAll(probe, 44);
      }
      expect(client.commands.where((command) => command.first == 'loadfile').length, loads);
      if (keyboard) {
        await tester.tap(find.byKey(const ValueKey('video_episodes_sheet_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey(
          'side_sheet_tab_contrib_probe_focus_fixture',
        )));
        await tester.pumpAndSettle();
        otherOne.requestFocus();
        await tester.pump();
        expect(otherOne.hasPrimaryFocus, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(otherTwo.hasPrimaryFocus, isTrue);
        expect(controller.state.probeOverlayVisible, isTrue);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
        expect(otherOne.hasPrimaryFocus, isTrue);
        expect(controller.state.probeOverlayVisible, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('video_side_sheet')), findsNothing);
      }
      expect(shownClipped, isEmpty, reason: '控件显示时不得用裁切隐藏统计项目');
      expect(hiddenClipped, isEmpty, reason: '控件隐藏时不得用裁切隐藏统计项目');
      expect(revealedClipped, isEmpty, reason: '控件重现后不得有失效的统计宽高');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  }

  testWidgets('画中画退出后控制层重挂载安全发布新原生规格', (tester) async {
    tester.view.physicalSize = const Size(810, 386);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late final VideoTestHarness harness;
    late final VideoPlaybackController controller;
    late final VideoLaunchRequest request;
    final client = FakeLibMpvClient();
    await tester.runAsync(() async {
      harness = await VideoTestHarness.create(
        platform: KonataPlatform.androidPhone,
      );
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      controller = harness.createController(
        libMpvClientFactory: () => client,
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      request = VideoLaunchRequest(workId: seeded.work.id);
      await controller.initialize(request).timeout(const Duration(seconds: 10));
    });
    expect(tester.takeException(), isNull);
    expect(client.isInitialized, isTrue);
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: Stack(
          children: [
            ListenableBuilder(
              listenable: controller,
              builder: (_, _) => const SizedBox.shrink(),
            ),
            Positioned.fill(
              child: EmbeddedVideoPage(
                request: request,
                controller: controller,
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final top = find.byKey(const ValueKey('embedded_video_top_bar'));
    expect(top, findsOneWidget);
    controller.setSystemPipActive(true);
    await tester.pump();
    tester.view.physicalSize = const Size(190, 108);
    controller.setSystemPipActive(false);
    await tester.pump();
    expect(top, findsNothing);
    expect(controller.currentSubtitleHudLiftPercent, 0);
    client.setPropertyInt64('video-params/w', 1920);
    client.setPropertyInt64('video-params/h', 1080);
    client.setPropertyString('video-codec', 'hevc');
    expect(controller.state.probeStats.videoWidth, isNot(1920));

    tester.view.physicalSize = const Size(810, 386);
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(top, findsOneWidget);
    expect(controller.state.probeStats.videoWidth, 1920);
    expect(controller.state.probeStats.videoHeight, 1080);
    expect(controller.state.probeStats.videoCodec, 'hevc');

    final lock = find.byKey(const ValueKey('video_screen_lock_button'));
    await tester.tap(lock);
    await tester.pump();
    expect(top, findsNothing);
    expect(controller.currentSubtitleHudLiftPercent, 0);
    client.setPropertyInt64('video-params/w', 1280);
    await tester.tap(lock);
    await tester.pump();
    await tester.pump();
    expect(top, findsOneWidget);
    expect(controller.state.probeStats.videoWidth, 1280);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(controller.currentSubtitleHudLiftPercent, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('字幕搜索仅筛选界面，选择重复语言轨道后使用真实 MPV ID', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = await VideoTestHarness.create();
    addTearDown(h.dispose);
    final seeded = await h.seedSampleAnime();
    final clients = <FakeLibMpvClient>[];
    final controller = h.createController(
      libMpvClientFactory: () {
        final created = FakeLibMpvClient();
        clients.add(created);
        return created;
      },
      enablePeriodicTimers: false,
    );
    addTearDown(controller.dispose);
    await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
    final client = clients.first;
    client.trackList = [
      for (var i = 0; i < 30; i++)
        MpvTrackInfo(
          id: 101 + i,
          type: MpvTrackType.subtitle,
          lang: i.isEven ? 'spa' : 'fra',
          title: i == 29 ? 'SDH unique' : 'Full $i',
          codec: i == 29 ? 'hdmv_pgs_subtitle' : 'subrip',
          selected: i == 0,
        ),
    ];
    client.properties['sid'] = '101';
    client.emitEvent(const MpvFileLoadedEvent());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.state.subtitles.length, 30);
    final commandsBefore = client.commands
        .where((c) => c.first == 'loadfile')
        .length;
    client.stringWrites.clear();
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: VideoSideSheet(
          controller: controller,
          initialTab: VideoSideSheetTab.subtitles,
          onClose: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    final edit = find.descendant(
      of: find.byKey(const ValueKey('video_track_search')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(edit, 'fr pgs');
    await tester.pumpAndSettle();
    expect(client.stringWrites.where((w) => w.$1 == 'sid'), isEmpty);
    expect(client.properties['sid'], '101');
    await tester.tap(find.byKey(const ValueKey('video_track_id:130')));
    await tester.pumpAndSettle();
    expect(client.properties['sid'].toString(), '130');
    expect(
      client.commands.where((c) => c.first == 'loadfile').length,
      commandsBefore,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await tester.pump(const Duration(seconds: 11));
  });

  group('EmbeddedVideoPage 舞台渲染、控制层自隐与动态侧栏贡献', () {
    testWidgets('播放器上的滚轮事件只调整一次音量', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1000.0);

      await tester.pumpWidget(
        wrapVideoTestApp(
          child: EmbeddedVideoPage(
            request: VideoLaunchRequest(workId: seeded.work.id),
            controller: controller,
            autoHideDelay: const Duration(seconds: 3),
          ),
        ),
      );
      await tester.pump();

      controller.setVolume(60);
      await tester.pump();
      final before = controller.state.volume;
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(640, 360),
          scrollDelta: Offset(0, 120),
        ),
      );
      await tester.pump();
      expect(
        controller.state.volume,
        closeTo(before - KonataPlaybackTokens.wheelVolumeStep, 0.001),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('未注入自定义画面构建器时优雅展示占位舞台并在 3 秒播放无操作后隐藏控制层', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1000.0);

      await tester.pumpWidget(
        wrapVideoTestApp(
          child: EmbeddedVideoPage(
            request: VideoLaunchRequest(workId: seeded.work.id),
            controller: controller,
            autoHideDelay: const Duration(seconds: 3),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('embedded_video_placeholder_stage')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('embedded_video_top_bar')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('video_capsule_progress_rail')),
        findsOneWidget,
      );

      // 暂停状态下经过 5 秒也不会自动隐藏控制条。
      await tester.pump(const Duration(seconds: 5));
      expect(
        find.byKey(const ValueKey('embedded_video_top_bar')),
        findsOneWidget,
      );

      // 开始播放后经过 3 秒无操作，控制层自动隐藏并卸载高频进度监听器。
      await controller.setPlaying(true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));

      expect(
        find.byKey(const ValueKey('embedded_video_top_bar')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('video_capsule_progress_rail')),
        findsNothing,
      );

      // 暂停播放后立即重新唤醒控制栏。
      await controller.setPlaying(false);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('embedded_video_top_bar')),
        findsOneWidget,
      );
    });

    testWidgets('桌面置顶独立舞台与应用内悬浮模式共用原有播放实例', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final clients = <FakeLibMpvClient>[];
      final controller = harness.createController(
        enablePeriodicTimers: false,
        libMpvClientFactory: () {
          final client = FakeLibMpvClient();
          clients.add(client);
          return client;
        },
      );
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1200);
      controller.handlePositionUpdate(320);
      final mpv = clients.first;
      final loads = mpv.commands.where((c) => c.first == 'loadfile').length;
      expect(loads, greaterThan(0));
      await tester.pumpWidget(
        wrapVideoTestApp(
          child: EmbeddedVideoPage(
            request: VideoLaunchRequest(workId: seeded.work.id),
            controller: controller,
            videoSurfaceBuilder: (_, _) =>
                const SizedBox.expand(key: ValueKey('shared_video_surface')),
          ),
        ),
      );
      await tester.pump();
      expect(clients.length, greaterThanOrEqualTo(2));
      for (final client in clients.skip(1)) {
        client.emitEvent(const MpvFileLoadedEvent());
      }
      await tester.pump();
      final enterGate = Completer<void>();
      harness.hostWindow.enterMiniGate = enterGate;
      await tester.tap(find.byKey(const ValueKey('video_mini_mode_button')));
      await tester.pump();
      // 模拟原生窗口先缩小，异步宿主调用仍未返回。
      tester.view.physicalSize = const Size(360, 203);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(controller.state.layoutMiniMode, VideoMiniMode.desktop);
      expect(
        find.byKey(const ValueKey('video_desktop_mini_stage')),
        findsOneWidget,
      );
      enterGate.complete();
      await tester.pump();
      expect(controller.state.miniMode, VideoMiniMode.desktop);
      expect(harness.hostWindow.desktopMiniMode, isTrue);
      expect(
        find.byKey(const ValueKey('video_desktop_mini_stage')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('shared_video_surface')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('embedded_video_top_bar')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('video_capsule_progress_rail')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('mini_player_expand_button')));
      tester.view.physicalSize = const Size(1280, 720);
      await tester.pump();
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(harness.hostWindow.desktopMiniMode, isFalse);
      expect(
        find.byKey(const ValueKey('shared_video_surface')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('video_collapse_button')));
      await tester.pump();
      expect(controller.state.miniMode, VideoMiniMode.floating);
      expect(harness.hostWindow.desktopMiniMode, isFalse);
      expect(
        find.byKey(const ValueKey('video_floating_mini_player')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('shared_video_surface')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('mini_player_expand_button')));
      await tester.pump();
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(controller.positionNotifier.value.inSeconds, 320);
      expect(mpv.commands.where((c) => c.first == 'loadfile').length, loads);
      expect(mpv.isDisposed, isFalse);
      expect(clients.first, same(mpv));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
    testWidgets('支持自定义画面构建器并动态挂载视频模式 PlayerSidePanelContribution', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));

      final videoContrib = PlayerSidePanelContribution(
        id: 'mock_video_danmaku',
        label: '弹幕控制',
        iconKey: 'subtitles',
        order: 10,
        supportedModes: const <PlayerMediaMode>{PlayerMediaMode.video},
        viewBuilder: (slot) => Center(
          key: const ValueKey('mock_video_contrib_body'),
          child: Text('扩展侧栏 · ${slot.workId?.value}'),
        ),
      );
      final audioOnlyContrib = PlayerSidePanelContribution(
        id: 'mock_audio_lyrics',
        label: '纯音乐歌词',
        iconKey: 'lyrics',
        order: 20,
        supportedModes: const <PlayerMediaMode>{PlayerMediaMode.audio},
        viewBuilder: (_) => const SizedBox.shrink(),
      );

      await tester.pumpWidget(
        wrapVideoTestApp(
          child: EmbeddedVideoPage(
            request: VideoLaunchRequest(workId: seeded.work.id),
            controller: controller,
            playerSidePanels: <PlayerSidePanelContribution>[
              videoContrib,
              audioOnlyContrib,
            ],
            videoSurfaceBuilder: (context, textureId) => Container(
              key: const ValueKey('custom_host_surface'),
              color: KonataPlaybackTokens.cinemaPureBlack,
              child: Center(child: Text('宿主画面 $textureId')),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('custom_host_surface')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('embedded_video_placeholder_stage')),
        findsNothing,
      );

      // 切换探针浮层开关验证技术信息浮层显隐。
      await tester.tap(find.byKey(const ValueKey('video_probe_toggle_button')));
      await tester.pump();
      expect(find.byKey(const ValueKey('video_probe_overlay')), findsOneWidget);

      // 打开右侧栏，验证仅挂载了支持 video 模式的贡献，过滤掉 audio 贡献。
      await tester.tap(
        find.byKey(const ValueKey('video_episodes_sheet_button')),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('video_side_sheet')), findsOneWidget);
      expect(find.text('播放控制台'), findsNothing);
      expect(find.byType(KonataSegmentedCapsule<String>), findsOneWidget);
      await tester.tap(find.text('画面'));
      await tester.pumpAndSettle();
      expect(find.text('渲染画质与解码策略'), findsOneWidget);
      expect(find.text('硬件视频解码'), findsOneWidget);
      expect(find.text('去色带滤镜 (Deband)'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('side_sheet_tab_contrib_mock_video_danmaku')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('side_sheet_tab_contrib_mock_audio_lyrics')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const ValueKey('side_sheet_tab_contrib_mock_video_danmaku')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('mock_video_contrib_body')),
        findsOneWidget,
      );
      final extensionTab = find.byKey(
        const ValueKey('side_sheet_tab_contrib_mock_video_danmaku'),
      );
      final extensionAnimation = find.descendant(
        of: extensionTab,
        matching: find.byType(AnimatedContainer),
      );
      expect(
        tester.widget<AnimatedContainer>(extensionAnimation).duration,
        KonataTheme.motionFast,
      );
      final bounds = tester.getSize(extensionTab);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pump();
      await tester.tap(find.text('选集'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<AnimatedContainer>(extensionAnimation).duration,
        Duration.zero,
      );
      await tester.tap(extensionTab);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('mock_video_contrib_body')),
        findsOneWidget,
      );
      expect(tester.getSize(extensionTab), bounds);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('播放侧栏与全局设置共享输出模式，透传与独占互斥', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final h = await VideoTestHarness.create();
    addTearDown(h.dispose);
    final seeded = await h.seedSampleAnime();
    final clients = <FakeLibMpvClient>[];
    final controller = h.createController(
      libMpvClientFactory: () {
        final client = FakeLibMpvClient();
        clients.add(client);
        return client;
      },
      enablePeriodicTimers: false,
    );
    addTearDown(controller.dispose);
    await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: Stack(
          children: [
            VideoSideSheet(
              controller: controller,
              initialTab: VideoSideSheetTab.audio,
              onClose: () {},
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final client = clients.first;
    for (final auxiliary in clients.skip(1)) {
      auxiliary.emitEvent(const MpvFileLoadedEvent());
    }
    await tester.pump();
    final route = find.byKey(const ValueKey('video_audio_route_mode'));
    await tester.ensureVisible(route);
    await tester.tap(route);
    await tester.pumpAndSettle();
    await tester.tap(find.text('HDMI / S/PDIF 透传').last);
    await tester.pumpAndSettle();
    expect(h.preferencesStore.read().bitstreamPassthrough, isTrue);
    expect(
      h.preferencesStore.read().qualityConfig.exclusiveAudioOutput,
      isFalse,
    );
    expect(
      client.properties['audio-spdif'],
      AudiophileSafetyPolicy.defaultSpdifCodecs,
    );
    expect(client.properties['af'], '');
    await tester.pumpWidget(
      wrapVideoTestApp(
        dependencies: h.buildDependencies(),
        child: const SingleChildScrollView(child: SettingsPlayersPanel()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(route);
    expect(
      tester.widget<KonataDropdown<AudioOutputRouteMode>>(route).value,
      AudioOutputRouteMode.bitstreamPassthrough,
    );
    await tester.tap(route);
    await tester.pumpAndSettle();
    await tester.tap(find.text('WASAPI 独占').last);
    await tester.pumpAndSettle();
    expect(h.preferencesStore.read().bitstreamPassthrough, isFalse);
    expect(
      h.preferencesStore.read().qualityConfig.exclusiveAudioOutput,
      isTrue,
    );
    expect(client.properties['audio-spdif'], '');
    expect(
      client.properties['af'],
      AudiophileSafetyPolicy.postDspSafetyLimiterFilter,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await tester.pump(const Duration(seconds: 11));
    expect(tester.takeException(), isNull);
  });
  testWidgets('云字体同步偏好不自动授权，本机显式授权与撤销直接更新协调器', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final h = await VideoTestHarness.create();
    addTearDown(h.dispose);
    final auth = CloudSubsetAuthorizationStore();
    final coordinator = CloudSubsetCoordinator(
      playbackEngine: h.engine,
      cloudClient: FontInAssCloudClient(
        authorizationStore: auth,
        storageRoot: h.storageRoot,
      ),
    );
    final endpoint = Uri.parse('http://127.0.0.1:54321/api/subset');
    final origin = CloudSubsetOrigin.fromUri(endpoint).key;
    h.preferencesStore.updateCloudSubsetSettings(
      enabled: true,
      endpointUrl: endpoint.toString(),
    );
    h.preferencesStore.authorizeCloudSubsetOrigin(origin);
    await tester.pumpWidget(
      wrapVideoTestApp(
        dependencies: h.buildDependencies(),
        child: SingleChildScrollView(
          child: SettingsPlayersPanel(cloudSubsetCoordinator: coordinator),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(auth.isAuthorized(endpoint), isFalse);
    expect(find.text('待本机授权'), findsOneWidget);
    final grant = find.text('本机授权');
    await tester.ensureVisible(grant);
    await tester.tap(grant);
    await tester.pumpAndSettle();
    expect(auth.isAuthorized(endpoint), isTrue);
    expect(find.text('本机已授权'), findsOneWidget);
    final revoke = find.text('撤销授权');
    await tester.ensureVisible(revoke);
    await tester.tap(revoke);
    await tester.pumpAndSettle();
    expect(auth.isAuthorized(endpoint), isFalse);
    expect(h.preferencesStore.read().authorizedCloudSubsetOrigins, isEmpty);
    final reset = find.byKey(
      const ValueKey('settings_cloud_subset_reset_default_button'),
    );
    await tester.ensureVisible(reset);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    const defaultEndpoint = FontInAssCloudClient.defaultEndpointUrl;
    expect(h.preferencesStore.read().fontInAssEndpoint, defaultEndpoint);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is EditableText && widget.controller.text == defaultEndpoint,
      ),
      findsOneWidget,
    );
    expect(h.preferencesStore.read().authorizedCloudSubsetOrigins, isEmpty);
    expect(auth.isAuthorized(Uri.parse(defaultEndpoint)), isFalse);
    expect(tester.takeException(), isNull);
  });
  group('设置面板组件渲染与交互验证', () {
    testWidgets('SettingsPlayersPanel 与 SettingsExternalToolsPanel 正常渲染交互', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      var savedPort = 9090;
      var savedSkip = false;
      final deps = harness.buildDependencies(
        readAudioRelayPreferences: () =>
            (port: savedPort, skipGuide: savedSkip),
        writeAudioRelayPreferences: ({int? port, bool? skipGuide}) {
          if (port != null) savedPort = port;
          if (skipGuide != null) savedSkip = skipGuide;
        },
      );

      await tester.pumpWidget(
        wrapVideoTestApp(
          dependencies: deps,
          child: const SingleChildScrollView(
            child: Column(
              children: [
                SettingsPlayersPanel(),
                SizedBox(height: 16),
                SettingsExternalToolsPanel(),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('settings_players_panel')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings_external_tools_panel')),
        findsOneWidget,
      );

      final autoSkipFinder = find.byKey(
        const ValueKey('settings_auto_skip_switch'),
      );
      await tester.ensureVisible(autoSkipFinder);
      await tester.tap(autoSkipFinder);
      await tester.pump();
      expect(harness.preferencesStore.read().autoSkipChapters, isTrue);

      expect(find.text('外部视频播放器与热接力'), findsOneWidget);
      expect(find.text('外部音频播放器'), findsOneWidget);
      expect(find.text('待配置 foobar2000 路径'), findsOneWidget);
      expect(find.text('浏览'), findsNWidgets(3));
      final portField = find.byKey(
        const ValueKey('settings_foobar_beefweb_port_field'),
      );
      await tester.ensureVisible(portField);
      expect(
        tester.widget<KonataSoftTextField>(portField).hintText,
        FoobarBeefwebConfig.defaultPort.toString(),
      );
      expect(
        find.descendant(of: portField, matching: find.text('9090')),
        findsOneWidget,
      );
      await tester.enterText(
        find.descendant(of: portField, matching: find.byType(EditableText)),
        '8888',
      );
      await tester.pump();
      expect(savedPort, 8888);
      final guide = find.byKey(const ValueKey('external_skip_beefweb_guide'));
      await tester.ensureVisible(guide);
      await tester.tap(guide);
      await tester.pump();
      expect(savedSkip, isTrue);
      final probeFinder = find.text('检测连接');
      await tester.ensureVisible(probeFinder);
      await tester.pump();
      await tester.tap(probeFinder);
      await tester.pumpAndSettle();
      expect(find.text('已连接 foo_beefweb (8880)'), findsOneWidget);
      tester.view.physicalSize = const Size(640, 700);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('常速不常驻倍速入口，非正常倍速进入统一画面设置，原画菜单双模式调用实际控制器', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final harness = await VideoTestHarness.create();
    addTearDown(harness.dispose);
    final seeded = await harness.seedSampleAnime();
    final client = FakeLibMpvClient();
    var created = 0;
    final controller = harness.createController(
      libMpvClientFactory: () => created++ == 0 ? client : FakeLibMpvClient(),
      enablePeriodicTimers: false,
    );
    addTearDown(controller.dispose);
    await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
    controller.handleDurationUpdate(1200);
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: EmbeddedVideoPage(
          request: VideoLaunchRequest(workId: seeded.work.id),
          controller: controller,
          autoHideDelay: const Duration(seconds: 3),
        ),
      ),
    );
    await tester.pump();
    final speedButton = find.byKey(const ValueKey('video_speed_button'));
    final screenshot = find.byKey(
      const ValueKey('video_capsule_screenshot_button'),
    );
    expect(speedButton, findsNothing);
    controller.setPlaybackSpeed(1.5);
    await tester.pump();
    expect(speedButton, findsOneWidget);
    expect(
      find.descendant(of: speedButton, matching: find.text('1.5x')),
      findsOneWidget,
    );
    await tester.tap(speedButton);
    await tester.pumpAndSettle();
    expect(find.text('播放倍速'), findsWidgets);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    controller.setPlaybackSpeed(1.0);
    await tester.pump();
    expect(speedButton, findsNothing);
    await tester.tap(screenshot);
    await tester.pumpAndSettle();
    expect(find.text('纯净原画'), findsOneWidget);
    expect(find.text('含字幕原画'), findsOneWidget);
    await tester.tap(find.text('纯净原画'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(screenshot);
    await tester.pumpAndSettle();
    await tester.tap(find.text('含字幕原画'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));
    final modes = client.commands
        .where((args) => args.first == 'screenshot-to-file')
        .map((args) => args.last);
    expect(modes, orderedEquals(['video', 'subtitles']));
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await tester.pump();
  });
  group('Wave 2 第十节视频精修契约与三端横屏零溢出回归', () {
    testWidgets('顶底单层毛玻璃胶囊保留桌面窗口三键且底栏显隐联动字幕 sub-pos 避让', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final fakeClient = FakeLibMpvClient();
      var clientCount = 0;
      final controller = harness.createController(
        libMpvClientFactory: () {
          clientCount++;
          return clientCount == 1 ? fakeClient : FakeLibMpvClient();
        },
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1200.0);

      bool? capturedForceLightIcons;
      bool? capturedGlassPill;
      var dragWrapCalled = false;
      final windowEvents = <String>[];
      final page = EmbeddedVideoPage(
        request: VideoLaunchRequest(workId: seeded.work.id),
        controller: controller,
        autoHideDelay: const Duration(seconds: 3),
      );
      const mockKey = ValueKey('mock_desktop_window_controls');
      final mockControls = find.byKey(mockKey);
      final back = find.byKey(const ValueKey('video_back_button'));
      Rect? firstRect;
      for (final dark in [false, true]) {
        await tester.pumpWidget(
          KonataDesktopWindowChromeScope(
            windowControlsBuilder:
                ({bool forceLightIcons = false, bool showGlassPill = false}) {
                  capturedForceLightIcons = forceLightIcons;
                  capturedGlassPill = showGlassPill;
                  return Builder(
                    builder: (context) {
                      final color = forceLightIcons
                          ? KonataTheme.pureWhite
                          : (showGlassPill
                                ? context.palette.textPrimary
                                : context.palette.textSecondary);
                      return Row(
                        key: mockKey,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final (name, icon) in const [
                            ('最小化', Icons.remove_rounded),
                            ('最大化', Icons.crop_square_rounded),
                            ('关闭', Icons.close_rounded),
                          ])
                            GestureDetector(
                              key: ValueKey(name),
                              behavior: HitTestBehavior.opaque,
                              onTap: () => windowEvents.add(name),
                              child: SizedBox(
                                width: 32,
                                height: 30,
                                child: Icon(icon, size: 16, color: color),
                              ),
                            ),
                        ],
                      );
                    },
                  );
                },
            dragToMoveBuilder: ({required Widget child}) {
              dragWrapCalled = true;
              return child;
            },
            child: wrapVideoTestApp(dark: dark, child: page),
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));

        final palette = dark ? KonataPalette.dark : KonataPalette.light;
        final left = tester
            .widget<Icon>(
              find.descendant(of: back, matching: find.byType(Icon)).first,
            )
            .color!;
        final rightIcons = tester.widgetList<Icon>(
          find.descendant(of: mockControls, matching: find.byType(Icon)),
        );
        expect(rightIcons, hasLength(3));
        expect(capturedForceLightIcons, isFalse);
        expect(capturedGlassPill, isFalse);
        final topSurface = find
            .ancestor(
              of: mockControls,
              matching: find.byType(KonataGlassCapsule),
            )
            .first;
        final decorated = tester
            .widgetList<DecoratedBox>(
              find.descendant(
                of: topSurface,
                matching: find.byType(DecoratedBox),
              ),
            )
            .map((box) => box.decoration)
            .whereType<BoxDecoration>()
            .firstWhere((d) => d.gradient is LinearGradient);
        final glass = (decorated.gradient! as LinearGradient).colors[1];
        final background = Color.alphaBlend(glass, const Color(0xFF000000));
        double contrast(Color ink) {
          final fg = Color.alphaBlend(ink, background).computeLuminance();
          final bg = background.computeLuminance();
          return fg > bg ? (fg + .05) / (bg + .05) : (bg + .05) / (fg + .05);
        }

        expect(left.r, closeTo(palette.textPrimary.r, .001));
        expect(contrast(left), greaterThan(3));
        for (final right in rightIcons) {
          expect(right.color, palette.textSecondary);
          expect(contrast(right.color!), greaterThan(3));
        }
        final mockRect = tester.getRect(mockControls);
        firstRect ??= mockRect;
        expect(mockRect, firstRect);
        final backRect = tester.getRect(back);
        expect(mockRect.center.dy, closeTo(backRect.center.dy, .5));
        expect(mockRect.left, greaterThan(backRect.right));
        for (final name in ['最小化', '最大化', '关闭']) {
          await tester.tap(find.byKey(ValueKey(name)));
          await tester.pump();
        }
      }
      expect(dragWrapCalled, isTrue);
      expect(windowEvents, ['最小化', '最大化', '关闭', '最小化', '最大化', '关闭']);
      expect(
        find.byKey(const ValueKey('video_audio_only_button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('video_top_video_sheet_button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('video_capsule_screenshot_button')),
        findsOneWidget,
      );

      final capsuleRect = tester.getRect(
        find.byKey(const ValueKey('embedded_video_bottom_capsule')),
      );
      expect(capsuleRect.height, closeTo(60.0, 0.5));

      final centerTransportRect = tester.getRect(
        find.byKey(const ValueKey('video_capsule_center_transport')),
      );
      expect(
        (centerTransportRect.center.dx - capsuleRect.center.dx).abs(),
        lessThan(1.0),
      );

      // 底部胶囊可见时，按 20dp 底边距 + 60dp 胶囊高 + 16dp 留白自动抬升常规字幕。
      const expectedLift = (20.0 + 60.0 + 16.0) / 720.0 * 100.0;
      expect(
        controller.currentSubtitleHudLiftPercent,
        closeTo(expectedLift, 0.25),
      );
      expect(
        fakeClient.properties['sub-pos'] as double,
        closeTo(100.0 - expectedLift, 0.35),
      );
      expect(fakeClient.options['sub-ass-override'], 'no');
      expect(fakeClient.properties['sub-ass-override'], 'scale');

      // 播放后经过 3 秒自动隐藏控制层，字幕抬升立即归零复原。
      await controller.setPlaying(true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 3, milliseconds: 100));

      expect(
        find.byKey(const ValueKey('embedded_video_bottom_capsule')),
        findsNothing,
      );
      expect(controller.currentSubtitleHudLiftPercent, 0.0);
      expect(fakeClient.properties['sub-pos'] as double, closeTo(100.0, 0.05));
      expect(fakeClient.properties['sub-ass-override'], 'no');

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      await tester.pump();
    });

    testWidgets('顶边平齐 y=0 圆角倒三角章节点、居中播放头圆点与磁吸预览浮泡对齐', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1200.0);
      controller.handlePositionUpdate(240.0);

      const chapters = <PlaybackChapter>[
        PlaybackChapter(
          index: 0,
          title: '序章',
          startSeconds: 0.0,
          endSeconds: 120.0,
        ),
        PlaybackChapter(
          index: 1,
          title: 'OP',
          startSeconds: 120.0,
          endSeconds: 600.0,
        ),
        PlaybackChapter(
          index: 2,
          title: '正片 B',
          startSeconds: 600.0,
          endSeconds: 1200.0,
        ),
      ];

      await tester.pumpWidget(
        wrapVideoTestApp(
          child: Center(
            child: VideoPlaybackCapsule(
              isPlaying: true,
              hasPreviousEpisode: true,
              hasNextEpisode: true,
              speed: 1.0,
              volume: 80.0,
              isMuted: false,
              isFullscreen: false,
              positionListenable: controller.positionNotifier,
              durationListenable: controller.durationNotifier,
              bufferedListenable: controller.bufferedNotifier,
              chapters: chapters,
              onTogglePlayPause: () {},
              onSeek: (sec) => controller.handlePositionUpdate(sec),
              onPreviousEpisode: () {},
              onNextEpisode: () {},
              onVolumeChanged: (_) {},
              onToggleMute: () {},
              onOpenEpisodesSheet: () {},
              onOpenSubtitlesSheet: () {},
              onOpenAudioSheet: () {},
              onOpenVideoSheet: () {},
              onToggleFullscreen: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('konata_chapter_diamond_1')),
        findsNothing,
      );
      final railFinder = find.byKey(
        const ValueKey('video_capsule_progress_rail'),
      );
      final railRect = tester.getRect(railFinder);
      final chapter1Finder = find.byKey(
        const ValueKey('video_chapter_marker_1'),
      );
      final chapter2Finder = find.byKey(
        const ValueKey('video_chapter_marker_2'),
      );
      expect(chapter1Finder, findsOneWidget);
      expect(chapter2Finder, findsOneWidget);

      // 倒三角章节点顶边严格与进度条顶边 y=0 平齐，零向上凸起。
      final chapter1Rect = tester.getRect(chapter1Finder);
      expect(chapter1Rect.top, closeTo(railRect.top, 0.01));
      expect(chapter1Rect.width, closeTo(10.0, 0.01));
      expect(chapter1Rect.height, closeTo(7.5, 0.01));

      // 鼠标悬停靠近第 2 章（600s = 50% 位置）触发磁吸、放大 1.28x、显示缩略图浮泡并居中播放头圆点。
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      final nearChapter2 = Offset(
        railRect.left + railRect.width * 0.5 + 3.0,
        railRect.top + 3.0,
      );
      await gesture.moveTo(nearChapter2);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      final thumbFinder = find.byKey(
        const ValueKey('video_capsule_playhead_thumb'),
      );
      expect(thumbFinder, findsOneWidget);
      final thumbRect = tester.getRect(thumbFinder);
      // 播放头圆心严格垂直居中对齐悬停态 4.5px 轨道中心线（dy = 2.25）。
      expect(
        thumbRect.center.dy - railRect.top,
        closeTo(VideoPlaybackCapsule.railHoverHeight * 0.5, 0.2),
      );

      // 磁吸放大后倒三角顶边仍严格锁定在 y=0。
      final scaledWidget = tester.widget<AnimatedScale>(
        find.ancestor(of: chapter2Finder, matching: find.byType(AnimatedScale)),
      );
      expect(scaledWidget.scale, closeTo(1.28, 0.01));
      expect(scaledWidget.alignment, Alignment.topCenter);
      expect(tester.getRect(chapter2Finder).top, closeTo(railRect.top, 0.05));

      final previewBubble = find.byKey(
        const ValueKey('video_thumbnail_preview_bubble'),
      );
      expect(previewBubble, findsOneWidget);
      expect(find.text('正片 B'), findsOneWidget);
      expect(find.text('10:00'), findsOneWidget);

      // 点击靠近章节起点应磁吸精确跳转至 600s。
      await tester.tapAt(nearChapter2);
      await tester.pump();
      expect(controller.positionNotifier.value.inSeconds, 600);
    });

    testWidgets('Android 手机与平板强制锁定纯横屏并在退出销毁恢复原方向，触屏锁与三端横屏视口零溢出', (
      tester,
    ) async {
      final orientationCalls = <Object?>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'SystemChrome.setPreferredOrientations') {
              orientationCalls.add(call.arguments);
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final viewports = <({KonataPlatform platform, Size size})>[
        (platform: KonataPlatform.androidPhone, size: const Size(810, 386)),
        (platform: KonataPlatform.androidPhone, size: const Size(667, 375)),
        (platform: KonataPlatform.androidTablet, size: const Size(1024, 700)),
        (platform: KonataPlatform.windows, size: const Size(1440, 900)),
      ];

      for (final entry in viewports) {
        orientationCalls.clear();
        tester.view.physicalSize = entry.size;
        tester.view.devicePixelRatio = 1.0;
        final phone = entry.platform == KonataPlatform.androidPhone;
        tester.view.padding = phone
            ? const FakeViewPadding(top: 12, bottom: 18, right: 28)
            : FakeViewPadding.zero;
        addTearDown(tester.view.resetPadding);

        final harness = await VideoTestHarness.create(platform: entry.platform);
        final seeded = await harness.seedSampleAnime();
        final controller = harness.createController(
          enablePeriodicTimers: false,
        );
        await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
        controller.handleDurationUpdate(1000.0);

        await tester.pumpWidget(
          wrapVideoTestApp(
            child: EmbeddedVideoPage(
              request: VideoLaunchRequest(workId: seeded.work.id),
              controller: controller,
              autoHideDelay: const Duration(seconds: 3),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final bars = tester.widget<KonataSystemBars>(
          find.byType(KonataSystemBars),
        );
        expect(bars.statusSurface, KonataPlaybackTokens.cinemaPureBlack);
        expect(bars.navigationSurface, KonataPlaybackTokens.cinemaPureBlack);
        expect(bars.paintSafeArea, isFalse, reason: '不得覆盖视频画面');
        if (entry.platform != KonataPlatform.windows) {
          expect(harness.hostWindow.preferredLandscape, isTrue);
          expect(orientationCalls, isEmpty, reason: '页面不得重复控制系统方向');

          // 原生 PiP 回调先到或窗口先缩小时均只保留视频，不产生控制层溢出。
          final top = find.byKey(const ValueKey('embedded_video_top_bar'));
          final bottom = find.byKey(
            const ValueKey('embedded_video_bottom_capsule'),
          );
          controller.setSystemPipActive(true);
          await tester.pump();
          expect(top, findsNothing);
          expect(bottom, findsNothing);
          expect(controller.currentSubtitleHudLiftPercent, 0);
          tester.view.physicalSize = const Size(190, 108);
          controller.setSystemPipActive(false);
          await tester.pump();
          expect(top, findsNothing);
          expect(bottom, findsNothing);
          expect(tester.takeException(), isNull);
          tester.view.physicalSize = entry.size;
          await tester.pump();
          expect(top, findsOneWidget);
          expect(bottom, findsOneWidget);
          expect(tester.takeException(), isNull);

          // 验证触屏左侧防误触锁钮仅在触屏端显示，并控制底栏与字幕抬升。
          final lockFinder = find.byKey(
            const ValueKey('video_screen_lock_button'),
          );
          expect(lockFinder, findsOneWidget);
          await tester.tap(lockFinder);
          await tester.pump();
          expect(
            find.byKey(const ValueKey('embedded_video_bottom_capsule')),
            findsNothing,
          );
          expect(controller.currentSubtitleHudLiftPercent, 0.0);

          await tester.tap(lockFinder);
          await tester.pump();
          expect(
            find.byKey(const ValueKey('embedded_video_bottom_capsule')),
            findsOneWidget,
          );
        } else {
          expect(orientationCalls, isEmpty);
          expect(
            find.byKey(const ValueKey('video_screen_lock_button')),
            findsNothing,
          );
        }

        // 手机横屏使用安全区全部高度，桌面和平板保留底部播控避让。
        await tester.tap(
          find.byKey(const ValueKey('video_episodes_sheet_button')),
        );
        await tester.pump();
        final sheetFinder = find.byKey(const ValueKey('video_side_sheet'));
        expect(sheetFinder, findsOneWidget, reason: 'viewport=${entry.size}');
        await tester.pumpAndSettle();
        final sheetRect = tester.getRect(
          find
              .descendant(of: sheetFinder, matching: find.byType(ClipRRect))
              .first,
        );
        final capsuleRect = tester.getRect(
          find.byKey(const ValueKey('embedded_video_bottom_capsule')),
        );
        if (phone) {
          expect(sheetRect.top, closeTo(12, .5));
          expect(sheetRect.bottom, closeTo(entry.size.height - 18, .5));
          expect(sheetRect.right, lessThanOrEqualTo(entry.size.width - 28));
          final header = find.descendant(
            of: sheetFinder,
            matching: find.byType(KonataSegmentedCapsule<String>),
          );
          for (final tab in VideoSideSheetTab.values) {
            final label = find.descendant(
              of: header,
              matching: find.text(tab.label),
            );
            expect(label.hitTestable(), findsOneWidget);
            await tester.tap(label);
            await tester.pumpAndSettle();
            expect(
              tester.widget<KonataSegmentedCapsule<String>>(header).selected,
              tab.name,
            );
            final body = find.byKey(const ValueKey('video_side_sheet_content'));
            expect(body.hitTestable(), findsOneWidget);
            expect(tester.takeException(), isNull);
          }
          final headerRect = tester.getRect(header);
          final pictureBody = find.byKey(
            const ValueKey('video_side_sheet_content'),
          );
          final scrollable = find
              .descendant(of: pictureBody, matching: find.byType(Scrollable))
              .first;
          final lastSection = find.text('自定义显卡着色器脚本');
          await tester.scrollUntilVisible(
            lastSection,
            160,
            scrollable: scrollable,
          );
          await tester.pumpAndSettle();
          expect(lastSection.hitTestable(), findsOneWidget);
          expect(tester.getRect(header), headerRect);
          final close = find.descendant(
            of: sheetFinder,
            matching: find.byType(KonataGlassCloseButton),
          );
          await tester.tap(close);
          await tester.pumpAndSettle();
          expect(sheetFinder, findsNothing);
          expect(
            find
                .byKey(const ValueKey('embedded_video_bottom_capsule'))
                .hitTestable(),
            findsOneWidget,
          );
        } else {
          expect(sheetRect.bottom, lessThanOrEqualTo(capsuleRect.top + 0.5));
        }
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        if (entry.platform != KonataPlatform.windows) {
          expect(
            harness.hostWindow.preferredLandscape,
            isTrue,
            reason: '路由卸载不应改变仍活跃的会话窗口',
          );
        }
        await controller.closeSession();
        expect(harness.hostWindow.preferredLandscape, isFalse);
        expect(orientationCalls, isEmpty);

        controller.dispose();
        await harness.dispose();
      }

      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  });
}
