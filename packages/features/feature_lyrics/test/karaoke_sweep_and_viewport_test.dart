import 'dart:collection';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_lyrics/feature_lyrics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/lyrics_test_helpers.dart';

class _ReadLines extends UnmodifiableListView<LrcCueLine> {
  _ReadLines(super.source);

  final visited = <int>{};

  @override
  LrcCueLine operator [](int index) {
    visited.add(index);
    return super[index];
  }
}

class _LiveLyrics extends LyricDisplayController {
  _LiveLyrics(KonataDatabaseBundle db, void Function(double) seek)
    : super(
        resolver: LyricsResolver(
          cacheRepository: StorageLyricCacheRepository.fromBundle(db),
          sourcesFactory: () async => const [],
        ),
        preferencesStore: LyricsPreferencesStore(
          ScopedPrefsStore(db.userState),
        ),
        onSeekRequested: (s, {resumePlayback = false}) => seek(s),
      );

  LyricDisplayState _live = const LyricDisplayState();

  @override
  LyricDisplayState get state => _live;

  void activate(int index, {List<LrcCueLine>? lines}) {
    _live = _live.copyWith(
      lrcDocument: lines == null
          ? _live.lrcDocument
          : LrcDocument(lines: lines),
      activeLyricIndex: index,
    );
    notifyListeners();
  }

  void replace(int count, int active) {
    _live = LyricDisplayState(
      lrcDocument: LrcDocument(
        lines: List.generate(
          count,
          (i) => LrcCueLine(startSeconds: 2.0 * i, primaryText: '第 $i 句'),
        ),
      ),
      activeLyricIndex: active,
    );
    notifyListeners();
  }
}

void main() {
  testWidgets('宿主推送曲内时钟时 19 秒第三行自动聚焦，前后跳转与暂停同步', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final controller = LyricDisplayController(
      resolver: LyricsResolver(
        cacheRepository: StorageLyricCacheRepository.fromBundle(db),
        sourcesFactory: () async => const [],
      ),
      preferencesStore: LyricsPreferencesStore(ScopedPrefsStore(db.userState)),
    );
    addTearDown(controller.dispose);
    const lrc =
        '[00:00.00]First line\n[00:08.00]Second line\n[00:16.00]Third line\n[00:24.00]Fourth line';
    await controller.resolveForTrack(
      const LyricTrackQuery(
        trackKey: 'evening',
        albumKey: 'test',
        title: 'Evening Shore',
        artist: 'Tester',
        durationSeconds: 32,
        embeddedLrcText: lrc,
      ),
    );
    await tester.pumpWidget(
      wrapLyricsTestApp(
        child: SizedBox(
          width: 500,
          height: 460,
          child: ImmersiveLyricsViewport(
            itemId: 'evening',
            controller: controller,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final scroll = tester
        .widget<Scrollable>(
          find.descendant(
            of: find.byKey(const ValueKey('immersive_lyrics_list')),
            matching: find.byType(Scrollable),
          ),
        )
        .controller!;
    final initial = scroll.offset;
    controller.updatePlaybackPosition(
      const Duration(seconds: 19),
      isPlaying: true,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump(const Duration(milliseconds: 50));
    expect(controller.state.activeLyricIndex, 2);
    expect(scroll.offset, greaterThan(initial));
    controller.updatePlaybackPosition(
      const Duration(seconds: 3),
      isPlaying: false,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump(const Duration(milliseconds: 50));
    expect(controller.state.activeLyricIndex, 0);
    expect(controller.isPlayingListenable.value, isFalse);
    controller.updatePlaybackPosition(
      const Duration(seconds: 25),
      isPlaying: true,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump(const Duration(milliseconds: 50));
    expect(controller.state.activeLyricIndex, 3);
    expect(controller.isPlayingListenable.value, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('切换到无可靠曲名的曲目清空上一曲歌词并停止逐字时钟', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    var requests = 0;
    final controller = LyricDisplayController(
      resolver: LyricsResolver(
        cacheRepository: StorageLyricCacheRepository.fromBundle(db),
        sourcesFactory: () async {
          requests++;
          return const [];
        },
      ),
      preferencesStore: LyricsPreferencesStore(ScopedPrefsStore(db.userState)),
    );
    addTearDown(controller.dispose);
    await controller.resolveForTrack(
      const LyricTrackQuery(
        trackKey: 'named',
        albumKey: 'fixture',
        title: '有歌词曲目',
        durationSeconds: 32,
        embeddedLrcText: '[00:00.00]第一行\n[00:08.00]第二行\n[00:16.00]第三行',
      ),
    );
    await tester.pumpWidget(
      wrapLyricsTestApp(
        child: SizedBox(
          width: 500,
          height: 460,
          child: ImmersiveLyricsViewport(
            itemId: 'named',
            controller: controller,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('immersive_lyrics_list')), findsOneWidget);
    await controller.resolveForTrack(
      const LyricTrackQuery(
        trackKey: 'weak',
        albumKey: 'fixture',
        title: '01',
        durationSeconds: 45,
      ),
    );
    await tester.pumpWidget(
      wrapLyricsTestApp(
        child: SizedBox(
          width: 500,
          height: 460,
          child: ImmersiveLyricsViewport(
            itemId: 'weak',
            controller: controller,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('当前曲目暂无同步歌词'), findsOneWidget);
    expect(find.byKey(const ValueKey('immersive_lyrics_list')), findsNothing);
    expect(controller.state.lrcDocument, isNull);
    expect(controller.state.activeLyricIndex, -1);
    expect(controller.state.isLookupInFlight, isFalse);
    controller.updatePlaybackPosition(
      const Duration(seconds: 19),
      isPlaying: true,
    );
    await tester.pumpAndSettle();
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
    expect(requests, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
  group('ImmersiveLyricLineLeaf 帧时钟启停与渲染隔离', () {
    testWidgets('直连播放叶子监听在暂停、不可见与行播完后立即停摆 Ticker', (tester) async {
      final pos = ValueNotifier<Duration>(const Duration(milliseconds: 10300));
      final playing = ValueNotifier<bool>(true);
      final tickerEnabled = ValueNotifier<bool>(true);
      addTearDown(pos.dispose);
      addTearDown(playing.dispose);
      addTearDown(tickerEnabled.dispose);

      const docLrc = '''
[00:10.00]<00:10.000-00:11.000>光<00:11.000-00:12.000>の海
[00:10.00]光之海
[00:10.00]roma:hikari no umi
[00:15.00]風になる
''';
      final doc = LrcParser.parseText(docLrc);
      final spanLines = LyricVersionMatcher.parseActiveSpanLines(docLrc);

      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: ValueListenableBuilder<bool>(
            valueListenable: tickerEnabled,
            builder: (context, enabled, _) => TickerMode(
              enabled: enabled,
              child: SizedBox(
                width: 420,
                child: ImmersiveLyricLineLeaf(
                  index: 0,
                  line: doc.lines[0],
                  activeLyricIndex: 0,
                  positionListenable: pos,
                  isPlayingListenable: playing,
                  showRomaji: false,
                  compact: false,
                  userScrolling: false,
                  activeSpanLine: spanLines[0],
                  nextLineStartSeconds: doc.lines[1].startSeconds,
                ),
              ),
            ),
          ),
        ),
      );

      await tester.pump();
      // 播放且可见且位于行时间窗内：扫白帧时钟必须激活运行，且多行扫白组件已渲染。
      expect(find.byType(ImmersiveKaraokeSweepText), findsOneWidget);
      expect(SchedulerBinding.instance.transientCallbackCount, greaterThan(0));
      // 默认不展示罗马音注音。
      expect(find.byKey(const ValueKey('lyric_line_romaji_0')), findsNothing);
      expect(find.text('光之海'), findsOneWidget);

      // 1. 外部切换为暂停态 -> Ticker 立即停止，零后台空转。
      playing.value = false;
      await tester.pump();
      expect(SchedulerBinding.instance.transientCallbackCount, 0);

      // 2. 恢复播放 -> Ticker 重新启动。
      playing.value = true;
      await tester.pump();
      expect(SchedulerBinding.instance.transientCallbackCount, greaterThan(0));

      // 3. 页面切后台或不可见（TickerMode 关闭）-> Ticker 立即停止。
      tickerEnabled.value = false;
      await tester.pump();
      expect(SchedulerBinding.instance.transientCallbackCount, 0);

      // 4. 恢复可见并推移至本行窗口结束后，动画自然收尾，pumpAndSettle 安全返回。
      tickerEnabled.value = true;
      pos.value = const Duration(milliseconds: 12600);
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(SchedulerBinding.instance.transientCallbackCount, 0);
    });

    testWidgets('开启罗马音展示注音且不混入译文区，长行自动换行无异常且偏移实时前移', (tester) async {
      final pos = ValueNotifier<Duration>(const Duration(seconds: 10));
      final playing = ValueNotifier<bool>(false);
      addTearDown(pos.dispose);
      addTearDown(playing.dispose);

      const longLineLrc = '''
[00:10.00]どこまでも遠く響き渡る光の歌を今君と聴いているから
[00:10.00]此刻正与你一同聆听这响彻遥远彼端的光之歌
[00:10.00]roma:dokomademo tooku hibikiwataru hikari no uta wo ima kimi to kiiteiru kara
[00:20.00]次の行
''';
      final doc = LrcParser.parseText(longLineLrc);

      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: SizedBox(
            width: 260,
            child: ImmersiveLyricLineLeaf(
              index: 0,
              line: doc.lines[0],
              activeLyricIndex: 0,
              positionListenable: pos,
              isPlayingListenable: playing,
              showRomaji: true,
              compact: false,
              userScrolling: false,
              lyricOffsetSeconds: 1.0,
              nextLineStartSeconds: 20.0,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('lyric_line_romaji_0')), findsOneWidget);
      final romaWidget = tester.widget<Text>(
        find.byKey(const ValueKey('lyric_line_romaji_0')),
      );
      expect(romaWidget.data, contains('dokomademo'));
      expect(find.text('此刻正与你一同聆听这响彻遥远彼端的光之歌'), findsOneWidget);
    });
  });

  group('ImmersiveLyricsViewport 拖拽定位时间轴与点击跳转', () {
    testWidgets('万行歌词中途挂载和首尾往返只读取目标附近的行，变行高仍可向前定位', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      double? chosen;
      final controller = _LiveLyrics(db, (s) => chosen = s);
      addTearDown(controller.dispose);
      final lines = _ReadLines(
        List.generate(
          10000,
          (i) => LrcCueLine(
            startSeconds: 2.0 * i,
            primaryText: i % 5 == 0 ? '在第 $i 行唱一段长长的歌，夏天的风轻轻穿过窗台' : '歌词 $i',
            secondaryLines: i.isEven ? ['第 $i 行译文'] : const [],
          ),
        ),
      );
      controller.activate(5000, lines: lines);
      Future<void> show(bool compact) => tester.pumpWidget(
        wrapLyricsTestApp(
          child: Center(
            child: SizedBox(
              width: compact ? 320 : 540,
              height: compact ? 340 : 500,
              child: ImmersiveLyricsViewport(
                itemId: 'long',
                controller: controller,
                compact: compact,
                centerAligned: compact,
              ),
            ),
          ),
        ),
      );
      final list = find.byKey(const ValueKey('immersive_lyrics_list'));
      Finder line(int index) => find.byWidgetPredicate(
        (w) => w is ImmersiveLyricLineLeaf && w.index == index,
      );
      Future<void> centered(int index, {bool compact = false}) async {
        await tester.pump();
        await tester.pumpAndSettle();
        expect(line(index), findsOneWidget, reason: '目标 $index');
        final y = tester.getCenter(line(index)).dy - tester.getTopLeft(list).dy;
        final ratio = compact
            ? KonataPlaybackTokens.lyricCompactViewportAnchorRatio
            : KonataPlaybackTokens.lyricViewportAnchorRatio;
        expect(
          y,
          closeTo(tester.getSize(list).height * ratio, 1.6),
          reason: '居中行 $index',
        );
        expect(lines.visited.length, lessThan(100), reason: '跳过区间不能逐行构建');
        lines.visited.clear();
      }

      await show(false);
      await centered(5000);
      final scroll = tester
          .widget<Scrollable>(
            find.descendant(of: list, matching: find.byType(Scrollable)),
          )
          .controller!;
      // 手动离开当前句时保持拖动距离，超时恢复后回到最初的分界句。
      final before = tester.getCenter(line(5000)).dy;
      final offset = scroll.offset;
      scroll.jumpTo(offset + 70);
      await tester.pumpAndSettle();
      expect(tester.getCenter(line(5000)).dy, closeTo(before - 70, 1.6));
      scroll.jumpTo(offset + 2600);
      await tester.pumpAndSettle();
      expect(line(5000), findsNothing);
      await tester.pump(KonataPlaybackTokens.lyricUserScrollResetDelay);
      await centered(5000);
      expect(
        tester.getCenter(line(4999)).dy,
        lessThan(tester.getCenter(line(5000)).dy),
      );
      expect(
        tester.getCenter(line(5001)).dy,
        greaterThan(tester.getCenter(line(5000)).dy),
      );
      controller.activate(4999);
      await centered(4999);
      await tester.drag(list, const Offset(0, 170));
      await tester.pumpAndSettle();
      await tester.pump(KonataPlaybackTokens.lyricScrollIdleSettleDelay);
      final focused = tester
          .widgetList<ImmersiveLyricLineLeaf>(
            find.byType(ImmersiveLyricLineLeaf),
          )
          .singleWhere((w) => w.isScrubFocused);
      expect(focused.index, lessThan(4999));
      await tester.tap(
        find.byKey(const ValueKey('lyric_timeline_seek_play_button')),
      );
      await tester.pump();
      expect(chosen, focused.line.startSeconds);
      for (final target in [9999, 0, 9000, 20, 4800]) {
        controller.activate(target);
        await centered(target);
      }
      await show(true);
      await centered(4800, compact: true);
      controller.activate(9999);
      await centered(9999, compact: true);
      controller.activate(0);
      await centered(0, compact: true);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('拖动定位时切换成短歌词，跳转使用当前屏幕显示的句子', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      double? chosen;
      final controller = _LiveLyrics(db, (s) => chosen = s)..replace(800, 650);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: Center(
            child: SizedBox(
              width: 540,
              height: 500,
              child: ImmersiveLyricsViewport(
                itemId: 'song',
                controller: controller,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('immersive_lyrics_list'));
      await tester.drag(list, const Offset(0, -120));
      await tester.pumpAndSettle();
      await tester.pump(KonataPlaybackTokens.lyricScrollIdleSettleDelay);
      controller.replace(400, 15);
      await tester.pumpAndSettle();
      final selected = find.byWidgetPredicate(
        (w) => w is ImmersiveLyricLineLeaf && w.isScrubFocused,
      );
      expect(tester.widget<ImmersiveLyricLineLeaf>(selected).index, 399);
      final guide = find.byKey(const ValueKey('lyric_timeline_scrub_guide'));
      expect(
        tester.getCenter(selected).dy,
        closeTo(tester.getCenter(guide).dy, 1.6),
      );
      controller.replace(3, 1);
      await tester.pump();
      await tester.pump();
      final focus = tester
          .widgetList<ImmersiveLyricLineLeaf>(
            find.byType(ImmersiveLyricLineLeaf),
          )
          .singleWhere((w) => w.isScrubFocused);
      expect(focus.index, 2);
      await tester.tap(
        find.byKey(const ValueKey('lyric_timeline_seek_play_button')),
      );
      await tester.pump();
      expect(chosen, focus.line.startSeconds);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('手指未抬起时同曲替换歌词仍可继续拖动', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final controller = _LiveLyrics(db, (_) {})..replace(800, 650);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: ImmersiveLyricsViewport(
            itemId: 'live',
            controller: controller,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('immersive_lyrics_list'));
      final selected = find.byWidgetPredicate(
        (w) => w is ImmersiveLyricLineLeaf && w.isScrubFocused,
      );
      final finger = await tester.startGesture(tester.getCenter(list));
      await finger.moveBy(const Offset(0, -90));
      await tester.pump();
      await finger.moveBy(const Offset(0, -90));
      await tester.pump();
      controller.replace(800, 651);
      await tester.pumpAndSettle();
      final focus = tester.widget<ImmersiveLyricLineLeaf>(selected).index;
      await finger.moveBy(const Offset(0, -180));
      await tester.pump(const Duration(milliseconds: 200));
      await finger.up();
      await tester.pumpAndSettle();
      expect(
        tester.widget<ImmersiveLyricLineLeaf>(selected).index,
        greaterThan(focus),
      );
      final back = await tester.startGesture(tester.getCenter(list));
      await back.moveBy(const Offset(0, -80));
      await tester.pump();
      controller.replace(400, 15);
      await tester.pumpAndSettle();
      expect(tester.widget<ImmersiveLyricLineLeaf>(selected).index, 399);
      await back.moveBy(const Offset(0, 180));
      await tester.pump(const Duration(milliseconds: 200));
      await back.up();
      await tester.pumpAndSettle();
      expect(
        tester.widget<ImmersiveLyricLineLeaf>(selected).index,
        lessThan(399),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('从末句打开歌词时向后滚动的边界仍在定位线附近', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final controller = _LiveLyrics(db, (_) {})..replace(80, 79);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: Center(
            child: SizedBox(
              width: 540,
              height: 500,
              child: ImmersiveLyricsViewport(
                itemId: 'end',
                controller: controller,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('immersive_lyrics_list'));
      final scroll = tester
          .widget<Scrollable>(
            find.descendant(of: list, matching: find.byType(Scrollable)),
          )
          .controller!;
      final last = find.byWidgetPredicate(
        (w) => w is ImmersiveLyricLineLeaf && w.index == 79,
      );
      final anchor =
          tester.getTopLeft(list).dy +
          500 * KonataPlaybackTokens.lyricViewportAnchorRatio;
      expect(tester.getCenter(last).dy, closeTo(anchor, 1.6));
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.getCenter(last).dy, greaterThanOrEqualTo(anchor - 12));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('长歌词跨屏往返后仍按实际行居中，换句只刷新受影响的行', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      double? seek;
      final controller = LyricDisplayController(
        resolver: LyricsResolver(
          cacheRepository: StorageLyricCacheRepository.fromBundle(db),
          sourcesFactory: () async => const [],
        ),
        preferencesStore: LyricsPreferencesStore(
          ScopedPrefsStore(db.userState),
        ),
        onSeekRequested: (s, {resumePlayback = false}) => seek = s,
      );
      addTearDown(controller.dispose);
      final text = List.generate(160, (i) {
        final m = (i ~/ 30).toString().padLeft(2, '0');
        final s = (i * 2 % 60).toString().padLeft(2, '0');
        return '[$m:$s.00]一起唱第 $i 句';
      }).join('\n');
      await controller.resolveForTrack(
        LyricTrackQuery(
          trackKey: 'long',
          albumKey: 'album',
          title: '长歌词',
          artist: '合唱',
          durationSeconds: 320,
          embeddedLrcText: text,
        ),
      );
      await controller.setTrackOffsetMillis(500);
      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: Center(
            child: SizedBox(
              width: 540,
              height: 500,
              child: ImmersiveLyricsViewport(
                itemId: 'long',
                controller: controller,
              ),
            ),
          ),
        ),
      );
      final list = find.byKey(const ValueKey('immersive_lyrics_list'));
      Finder line(int i) => find.byWidgetPredicate(
        (w) => w is ImmersiveLyricLineLeaf && w.index == i,
        skipOffstage: false,
      );
      Future<void> jump(int i) async {
        controller.updatePlaybackPosition(
          Duration(seconds: i * 2),
          isPlaying: false,
        );
        await tester.pump();
        await tester.pumpAndSettle();
        expect(controller.state.activeLyricIndex, i);
        expect(line(i), findsOneWidget);
        expect(
          tester.getCenter(line(i)).dy - tester.getTopLeft(list).dy,
          closeTo(500 * KonataPlaybackTokens.lyricViewportAnchorRatio, 1.6),
        );
      }

      await jump(128);
      await jump(12);
      await jump(80);
      final distant = tester.widget<ImmersiveLyricLineLeaf>(line(85));
      await jump(81);
      expect(tester.widget<ImmersiveLyricLineLeaf>(line(85)), same(distant));
      expect(
        tester.widget<ImmersiveLyricLineLeaf>(line(80)).activeLyricIndex,
        81,
      );
      await tester.drag(list, const Offset(0, -150));
      await tester.pumpAndSettle();
      await tester.pump(KonataPlaybackTokens.lyricScrollIdleSettleDelay);
      final focus = tester
          .widgetList<ImmersiveLyricLineLeaf>(
            find.byType(ImmersiveLyricLineLeaf),
          )
          .singleWhere((w) => w.isScrubFocused);
      expect(focus.index, greaterThan(81));
      await tester.tap(
        find.byKey(const ValueKey('lyric_timeline_seek_play_button')),
      );
      await tester.pump();
      expect(seek, closeTo(focus.line.startSeconds - 0.5, 0.001));
      await jump(17);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('用户拖拽列表唤起时间轴引导线，点击播放图标触发偏移后跳转回调', (tester) async {
      final bundle = KonataDatabaseBundle.openInMemory();
      addTearDown(bundle.close);
      final prefsStore = LyricsPreferencesStore(
        ScopedPrefsStore(bundle.userState),
      );
      final pos = ValueNotifier<Duration>(const Duration(seconds: 11));
      final playing = ValueNotifier<bool>(false);
      addTearDown(pos.dispose);
      addTearDown(playing.dispose);

      double? seekTarget;
      bool? seekResume;
      final controller = LyricDisplayController(
        resolver: LyricsResolver(
          cacheRepository: StorageLyricCacheRepository.fromBundle(bundle),
          sourcesFactory: () async => const [],
        ),
        preferencesStore: prefsStore,
        positionListenable: pos,
        isPlayingListenable: playing,
        onSeekRequested: (targetSeconds, {resumePlayback = false}) {
          seekTarget = targetSeconds;
          seekResume = resumePlayback;
        },
      );
      addTearDown(controller.dispose);

      const multiLineLrc = '''
[00:10.00]第一句歌词起始
[00:20.00]第二句歌词继续
[00:30.00]第三句歌词高潮
[00:40.00]第四句歌词衔接
[00:50.00]第五句歌词尾声
[01:00.00]第六句歌词收尾
''';
      await controller.resolveForTrack(
        const LyricTrackQuery(
          trackKey: 'vp-track',
          albumKey: 'vp-album',
          title: '视口定位曲',
          artist: 'Tester',
          durationSeconds: 180.0,
          embeddedLrcText: multiLineLrc,
        ),
      );
      await controller.setTrackOffsetMillis(500);

      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: SizedBox(
            width: 500,
            height: 460,
            child: ImmersiveLyricsViewport(
              itemId: 'vp-track',
              controller: controller,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 向下拖动列表使后续歌词居中进入时间轴定位焦带。
      await tester.drag(
        find.byKey(const ValueKey('immersive_lyrics_list')),
        const Offset(0, -180),
      );
      await tester.pump();
      // 等待惯性停稳延迟使可点击定位按钮激活。
      await tester.pump(
        KonataPlaybackTokens.lyricScrollIdleSettleDelay +
            const Duration(milliseconds: 50),
      );

      expect(
        find.byKey(const ValueKey('lyric_timeline_scrub_guide')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('lyric_timeline_seek_play_button')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('lyric_timeline_seek_play_button')),
      );
      await tester.pump();

      expect(seekTarget, isNotNull);
      expect(seekResume, isTrue);

      // 清理视口内的居中或空闲定时器，确保测试退出无悬挂计时器。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('浅色系统主题下歌词仍保持纯白发光排版、无右下角漂浮胶囊且响应双语译文开关', (tester) async {
      final bundle = KonataDatabaseBundle.openInMemory();
      addTearDown(bundle.close);
      final prefsStore = LyricsPreferencesStore(
        ScopedPrefsStore(bundle.userState),
      );
      final pos = ValueNotifier<Duration>(const Duration(seconds: 10));
      final playing = ValueNotifier<bool>(false);
      addTearDown(pos.dispose);
      addTearDown(playing.dispose);

      final controller = LyricDisplayController(
        resolver: LyricsResolver(
          cacheRepository: StorageLyricCacheRepository.fromBundle(bundle),
          sourcesFactory: () async => const [],
        ),
        preferencesStore: prefsStore,
        positionListenable: pos,
        isPlayingListenable: playing,
      );
      addTearDown(controller.dispose);

      await controller.resolveForTrack(
        const LyricTrackQuery(
          trackKey: 'bilingual-light-guard',
          albumKey: 'bilingual-album',
          title: '双语测试曲',
          artist: 'Singer',
          durationSeconds: 180.0,
          embeddedLrcText: kSampleBilingualLrc,
        ),
      );

      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: Theme(
            data: KonataTheme.lightTheme(),
            child: SizedBox(
              width: 480,
              height: 520,
              child: ImmersiveLyricsViewport(
                itemId: 'bilingual-light-guard',
                controller: controller,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 视口保持 100% 纯净：绝不存在漂浮「译 / -0.2s / +0.2s」按钮或胶囊。
      expect(find.text('译'), findsNothing);
      expect(find.text('-0.2s'), findsNothing);
      expect(find.text('+0.2s'), findsNothing);

      // 浅色外部主题下，后续歌词行仍强制使用纯白字体而非深墨灰。
      final secondLineText = tester.widget<Text>(find.text('風の歌が今響いてる'));
      expect(secondLineText.style?.color, isNotNull);
      expect(secondLineText.style!.color!.r, greaterThan(0.95));
      expect(secondLineText.style!.color!.g, greaterThan(0.95));
      expect(secondLineText.style!.color!.b, greaterThan(0.95));

      // 双语译文初始展示，关闭 showTranslation 后立即隐藏译文行并保留原句。
      expect(find.text('风的歌声此刻正在回响'), findsOneWidget);
      controller.setShowTranslation(false);
      await tester.pump();
      expect(find.text('风的歌声此刻正在回响'), findsNothing);
      expect(find.text('風の歌が今響いてる'), findsOneWidget);

      controller.setShowTranslation(true);
      await tester.pump();
      expect(find.text('风的歌声此刻正在回响'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });
}
