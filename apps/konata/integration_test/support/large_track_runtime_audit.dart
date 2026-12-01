import 'dart:async';
import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

/// 使用同一份独立合成 MKV 和生产播放器验证真实多语言轨道。
Future<Map<String, Object?>> auditLargeTrackRuntime({
  required WidgetTester tester,
  required KonataBootstrapContext bootstrap,
  required Widget app,
  required File media,
  required Future<void> Function(String stage) capture,
}) async {
  expect(await media.length(), 8605265, reason: '必须使用固定多轨合成夹具');
  final originalModified = media.lastModifiedSync();
  final originalLength = await media.length();
  const work = WorkId.trusted('multitrack-work');
  const episode = EpisodeId.trusted('multitrack-episode');
  const source = SourceId.trusted('multitrack-source');
  const variant = VariantId.trusted('multitrack-variant');
  final db = bootstrap.databases.library;
  db.mediaSources.upsert(
    MediaSourceRecord(
      id: source,
      kind: MediaSourceKind.local,
      label: '独立多语言轨道合成夹具',
      location: media.parent.path,
    ),
  );
  db.works.upsert(
    const WorkRecord(
      id: work,
      title: '多语言轨道实播验收',
      tmdbMediaType: TmdbMediaType.tv,
      scrapeStatus: ScrapeStatus.matched,
    ),
  );
  db.episodes.upsert(
    const EpisodeRecord(
      id: episode,
      workId: work,
      seasonNumber: 1,
      episodeNumber: 1,
      category: EpisodeCategory.main,
      title: '多语言',
    ),
  );
  db.mediaVariants.upsert(
    MediaVariantRecord(
      id: variant,
      workId: work,
      episodeId: episode,
      sourceId: source,
      relativePath: media.uri.pathSegments.last,
      fileName: media.uri.pathSegments.last,
      fileSize: originalLength,
      assetKind: AssetKind.video,
    ),
  );
  Future<void> until(bool Function() ready, String reason) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsed < const Duration(seconds: 35)) {
      await tester.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(ready(), isTrue, reason: reason);
  }

  var pointer = 16000;
  Future<void> tap(Finder finder) async {
    await until(
      () => finder.hitTestable().evaluate().isNotEmpty,
      '真实轨道控件不可点击：$finder',
    );
    await tester.tap(finder.hitTestable().first, pointer: pointer++);
    await tester.pump(const Duration(milliseconds: 350));
  }

  ActiveVideoSessionManager? manager;
  StreamSubscription<MpvClientEvent>? subscription;
  final evidence = <String, Object?>{};
  try {
    await tester.pumpWidget(app);
    final shell = find.byType(KonataAdaptiveShell);
    await until(() => shell.evaluate().isNotEmpty, '生产宿主未挂载');
    if (Platform.isWindows) {
      final window = wm.WindowManager.instance.getCurrent()!;
      window.setSize(wm.SizeToNative(const Size(968, 635)).toNative(), false);
      await until(
        () =>
            tester.view.physicalSize.width / tester.view.devicePixelRatio <
            1040,
        'Windows 测试窗口未收窄',
      );
      evidence['windows_width_dp'] =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
    }
    final container = ProviderScope.containerOf(tester.element(shell));
    final sessions = container.read(activeVideoSessionManagerProvider);
    manager = sessions;
    final navigator = container.read(appNavigatorProvider);
    unawaited(
      navigator.openVideoPlayer(
        workId: work,
        episodeId: episode,
        variantId: variant,
      ),
    );
    await until(() {
      final state = sessions.controller?.state;
      return state?.hasFirstFrame == true &&
          state!.subtitles.length == 60 &&
          state.audioTracks.length == 20;
    }, '真实 libmpv 未完成首帧或 60 字幕 / 20 音轨枚举');
    final video = sessions.controller!;
    final client = bootstrap.playbackEngine.activeNativeClient!;
    await video.setPlaying(false);
    await video.seekToSeconds(10);
    await until(
      () => (client.getPropertyDouble('time-pos') ?? 0) >= 9,
      '真实播放位置未跳转至测试区间',
    );
    final position = client.getPropertyDouble('time-pos')!;
    final originalSub = client.getPropertyString('sid');
    final originalAudio = client.getPropertyString('aid');
    final path = client.getPropertyString('path');
    var fileLoads = 0;
    subscription = client.events.listen((event) {
      if (event is MpvFileLoadedEvent) fileLoads++;
    });
    final subtitles = video.state.subtitles.toList();
    final audio = video.state.audioTracks.toList();
    expect(subtitles.map((track) => track.mpvTrackId).toSet(), hasLength(60));
    expect(audio.map((track) => track.mpvTrackId).toSet(), hasLength(20));
    expect(subtitles.every((track) => track.mpvTrackId != null), isTrue);
    expect(audio.every((track) => track.mpvTrackId != null), isTrue);
    final french = subtitles.where((track) => track.language == 'fra').toList();
    expect(french, hasLength(2));
    expect(french[0].mpvTrackId, isNot(french[1].mpvTrackId));
    final sub = french.singleWhere(
      (track) => track.title.contains('Unique 34'),
    );
    final targetAudio = audio.singleWhere(
      (track) => track.title.contains('Unique 20'),
    );
    evidence['subtitle_count'] = subtitles.length;
    evidence['audio_count'] = audio.length;
    evidence['subtitle_languages'] = subtitles
        .map((track) => track.language)
        .toSet()
        .length;
    final sheet = find.byKey(const ValueKey('video_side_sheet'));
    Finder within(Finder finder) =>
        find.descendant(of: sheet, matching: finder);
    Future<void> open(String key) async {
      await tap(find.byKey(ValueKey(key)));
      await until(() => sheet.evaluate().isNotEmpty, '轨道侧栏未出现');
    }

    Future<void> close() async {
      await tap(within(find.byType(KonataGlassCloseButton)));
      await until(() => sheet.evaluate().isEmpty, '轨道侧栏未关闭');
    }

    Future<void> search(String query, {bool keepKeyboard = false}) async {
      final edit = within(
        find.descendant(
          of: find.byKey(const ValueKey('video_track_search')),
          matching: find.byType(EditableText),
        ),
      );
      await until(() => edit.evaluate().isNotEmpty, '多轨搜索入口未出现');
      if (keepKeyboard) {
        // 实机点击触发系统输入法，必须观测到真实窗口遮挡。
        await tap(edit);
        await until(
          () => tester.view.viewInsets.bottom > 0,
          '系统键盘未展开，不能认定真实键盘验收通过',
        );
      }
      await tester.enterText(edit, query);
      await tester.pump(const Duration(milliseconds: 300));
      if (!keepKeyboard) {
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump(const Duration(milliseconds: 350));
      } else {
        expect(tester.view.viewInsets.bottom, greaterThan(0));
        expect(tester.widget<EditableText>(edit).focusNode.hasFocus, isTrue);
      }
    }

    Future<void> select(int id) async {
      final row = within(find.byKey(ValueKey('video_track_id:$id')));
      if (row.evaluate().isEmpty) {
        final trackScroll = within(
          find.descendant(
            of: find.byKey(const ValueKey('video_track_scroll')),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Scrollable &&
                  widget.axisDirection == AxisDirection.down,
            ),
          ),
        );
        expect(trackScroll, findsOneWidget);
        await tester.scrollUntilVisible(row, 100, scrollable: trackScroll);
      }
      await tester.ensureVisible(row);
      await tester.pump(const Duration(milliseconds: 200));
      await tap(row);
    }

    await open('video_subtitles_sheet_button');
    await capture('multitrack-subtitles-all');
    // Windows 不启动软件键盘，Android 保持真实输入法展开进行选择。
    final realIme = Platform.isAndroid;
    await search('法语', keepKeyboard: realIme);
    await until(
      () => within(find.text('找到 2 条轨道')).evaluate().isNotEmpty,
      '本地化语言搜索未保留同语言的两条轨道',
    );
    expect(client.getPropertyString('sid'), originalSub);
    expect(client.getPropertyString('aid'), originalAudio);
    final disableSubtitles = within(
      find.byKey(const ValueKey('video_track_disable')),
    );
    final addExternal = within(
      find.byKey(const ValueKey('video_track_add_external')),
    );
    expect(disableSubtitles.hitTestable(), findsOneWidget);
    expect(addExternal.hitTestable(), findsOneWidget);
    if (realIme) {
      final first = within(
        find.byKey(ValueKey('video_track_id:${french.first.mpvTrackId}')),
      );
      await until(
        () => first.hitTestable().evaluate().isNotEmpty,
        '系统键盘展开时首条字幕结果不可点击',
      );
      // 真实输入法过渡期间可能短暂满足点击条件，稳定采样后再验收。
      var stableSamples = 0;
      double? lastInset;
      Rect? lastBounds;
      final list = within(find.byKey(const ValueKey('video_track_scroll')));
      await until(() {
        final inset = tester.view.viewInsets.bottom;
        if (inset <= 0 || first.evaluate().isEmpty) {
          stableSamples = 0;
          return false;
        }
        final bounds = tester.getRect(first);
        if (inset == lastInset && bounds == lastBounds) {
          stableSamples++;
        } else {
          stableSamples = 0;
        }
        lastInset = inset;
        lastBounds = bounds;
        return stableSamples >= 5;
      }, '真实键盘及轨道布局未稳定');
      void assertVisibleResult() {
        final inset = tester.view.viewInsets.bottom;
        expect(inset, greaterThan(0));
        final visibleBottom =
            (tester.view.physicalSize.height - inset) /
            tester.view.devicePixelRatio;
        final bounds = tester.getRect(first);
        final viewport = tester.getRect(list);
        expect(bounds.height, greaterThanOrEqualTo(44));
        expect(bounds.top, greaterThanOrEqualTo(viewport.top));
        expect(bounds.bottom, lessThanOrEqualTo(viewport.bottom));
        expect(bounds.bottom, lessThanOrEqualTo(visibleBottom));
        expect(first.hitTestable(), findsOneWidget);
      }

      await capture('multitrack-subtitles-filtered');
      assertVisibleResult();
      expect(disableSubtitles.hitTestable(), findsOneWidget);
      expect(addExternal.hitTestable(), findsOneWidget);
      evidence['real_ime_inset_dp'] =
          tester.view.viewInsets.bottom / tester.view.devicePixelRatio;
      evidence['real_ime_result_height_dp'] = tester.getRect(first).height;
      assertVisibleResult();
      await tap(first);
      await until(
        () =>
            client.getPropertyString('sid') ==
            french.first.mpvTrackId.toString(),
        '键盘展开时直接点击未完成真实 MPV 字幕切换',
      );
      evidence['ime_selected_sid'] = client.getPropertyString('sid');
      FocusManager.instance.primaryFocus?.unfocus();
      await until(() => tester.view.viewInsets.bottom == 0, '系统键盘未关闭');
      await until(
        () => within(
          find.byType(KonataGlassCloseButton),
        ).hitTestable().evaluate().isNotEmpty,
        '键盘关闭后分类头部未恢复',
      );
    } else {
      await capture('multitrack-subtitles-filtered');
    }
    await select(sub.mpvTrackId!);
    await until(
      () =>
          client.getPropertyString('sid') == sub.mpvTrackId.toString() &&
          video.state.subtitles.any(
            (track) => track.selected && track.mpvTrackId == sub.mpvTrackId,
          ),
      '实际 MPV 字幕 ID 未切换至独立重复语言轨道',
    );
    evidence['selected_sid'] = client.getPropertyString('sid');
    await search('no-such-language-08');
    await tap(within(find.byKey(const ValueKey('video_track_locate'))));
    final locatedSubtitle = within(
      find.byKey(ValueKey('video_track_id:${sub.mpvTrackId}')),
    );
    await until(
      () => locatedSubtitle.hitTestable().evaluate().isNotEmpty,
      '当前字幕被排除后未恢复并定位',
    );
    expect(client.getPropertyString('sid'), sub.mpvTrackId.toString());
    await capture('multitrack-subtitles-located');
    await close();

    await open('video_audio_sheet_button');
    await capture('multitrack-audio-all');
    await search('Audio Unique 20');
    await until(
      () => within(find.text('找到 1 条轨道')).evaluate().isNotEmpty,
      '真实音轨标题搜索未定位唯一轨道',
    );
    expect(client.getPropertyString('aid'), originalAudio);
    await select(targetAudio.mpvTrackId!);
    await until(
      () =>
          client.getPropertyString('aid') ==
              targetAudio.mpvTrackId.toString() &&
          video.state.audioTracks.any(
            (track) =>
                track.selected && track.mpvTrackId == targetAudio.mpvTrackId,
          ),
      '实际 MPV 音轨 ID 未按候选切换',
    );
    evidence['selected_aid'] = client.getPropertyString('aid');
    await capture('multitrack-audio-filtered');
    await search('no-such-audio-08');
    await tap(within(find.byKey(const ValueKey('video_track_locate'))));
    final locatedAudio = within(
      find.byKey(ValueKey('video_track_id:${targetAudio.mpvTrackId}')),
    );
    await until(
      () => locatedAudio.hitTestable().evaluate().isNotEmpty,
      '末尾当前音轨被排除后未恢复并定位',
    );
    expect(client.getPropertyString('aid'), targetAudio.mpvTrackId.toString());
    evidence['current_tracks_located'] = true;
    await capture('multitrack-audio-located');
    await close();

    expect(bootstrap.playbackEngine.activeNativeClient, same(client));
    expect(client.getPropertyString('path'), path);
    expect(client.getPropertyDouble('time-pos'), closeTo(position, 1));
    expect(fileLoads, 0, reason: '筛选及选轨不得重新加载正片');
    await video.setPlaying(true);
    await until(
      () => (client.getPropertyDouble('time-pos') ?? 0) > position + .5,
      '切轨后真实播放时钟未继续推进',
    );
    await video.setPlaying(false);
    expect(fileLoads, 0);
    expect(await media.length(), originalLength);
    expect(media.lastModifiedSync(), originalModified);
    expect(tester.takeException(), isNull);
    evidence['file_reload_count'] = fileLoads;
    evidence['position_preserved'] = true;
    evidence['source_unchanged'] = true;
    return evidence;
  } finally {
    await subscription?.cancel();
    if (manager?.hasActiveSession == true) await manager!.closeActiveSession();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }
}
