import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/src/ui/video_track_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

const _languages = [
  'jpn',
  'eng',
  'zh-Hans',
  'zh-Hant',
  'kor',
  'fra',
  'deu',
  'spa',
  'es-419',
  'por',
  'pt-BR',
  'ita',
  'rus',
  'ukr',
  'pol',
  'nld',
  'swe',
  'dan',
  'nor',
  'fin',
  'ces',
  'hun',
  'ron',
  'ell',
  'tur',
  'ara',
  'heb',
  'hin',
  'tha',
  'vie',
];

Widget _host(Widget child, {bool dark = true}) => MaterialApp(
  theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
  home: Scaffold(body: child),
);

void main() {
  for (final subtitles in [true, false]) {
    testWidgets('七条轨道的工具栏、搜索、语言和结果间距一致，字幕模式 $subtitles', (tester) async {
      tester.view.physicalSize = const Size(392, 530);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _host(
          VideoTrackSelector(
            label: subtitles ? '字幕轨' : '音轨',
            tracks: [
              for (var i = 1; i <= 7; i++)
                if (subtitles)
                  VideoTrackRowData.subtitle(
                    SubtitleChoice(mpvTrackId: i, title: 'Test', language: 'chi', codec: 'ass', selected: i == 6),
                    i,
                    () {},
                  )
                else
                  VideoTrackRowData.audio(
                    AudioTrackChoice(mpvTrackId: i, title: 'Test', language: 'chi', codec: 'aac', selected: i == 6),
                    i,
                    () {},
                  ),
            ],
            preferredLanguages: const ['zh'],
            onDisable: subtitles ? () {} : null,
            onAddExternal: subtitles ? () {} : null,
            settings: const [],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final toggle = find.ancestor(of: find.text('收起列表'), matching: find.byType(KonataPillButton));
      final search = find.byKey(const ValueKey('video_track_search_header'));
      final languages = find.byKey(const ValueKey('video_track_languages'));
      final list = find.byKey(const ValueKey('video_track_scroll'));
      double gap(Finder above, Finder below) => tester.getRect(below).top - tester.getRect(above).bottom;
      expect(gap(toggle, search), 8);
      expect(gap(search, languages), 8);
      expect(gap(languages, list), 8);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(search, findsNothing);
      expect(languages, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  test('粤语可用原名、中文及语言代码识别，香港繁体标签保持独立', () {
    VideoTrackRowData row(String language) => VideoTrackRowData.subtitle(
      SubtitleChoice(mpvTrackId: language == 'yue' ? 66 : 65, title: 'Full', language: language, codec: 'subrip'),
      0,
      () {},
    );
    final cantonese = row('yue');
    final traditional = row('zh-HK');
    for (final query in ['粤语', '粵語', 'yue', 'cantonese']) {
      expect(cantonese.searchText, contains(query));
      expect(traditional.searchText, isNot(contains(query)));
    }
    expect(traditional.searchText, contains('繁体中文'));
  });

  testWidgets('过滤后一步定位末尾当前项并保留前一轨道的原顺序', (tester) async {
    tester.view.physicalSize = const Size(400, 460);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final actions = <int>[];
    await tester.pumpWidget(
      _host(
        VideoTrackSelector(
          label: '音轨',
          tracks: [
            for (var i = 0; i < 24; i++)
              VideoTrackRowData.audio(
                AudioTrackChoice(
                  mpvTrackId: 21 + i * 3,
                  language: i == 23 ? 'yue' : 'eng',
                  title: i.isOdd ? 'Commentary' : 'Main',
                  codec: i.isOdd ? 'aac' : 'flac',
                  channelCount: i.isOdd ? 2 : 6,
                  selected: i == 23,
                ),
                i,
                () => actions.add(21 + i * 3),
              ),
          ],
          settings: const [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final edit = find.descendant(
      of: find.byKey(const ValueKey('video_track_search')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(edit, 'english flac');
    await tester.pumpAndSettle();
    final current = find.byKey(const ValueKey('video_track_id:90'));
    expect(current, findsNothing);
    final locate = find.byKey(const ValueKey('video_track_locate'));
    final control = find.descendant(of: locate, matching: find.byType(KonataCapsuleIconButton));
    Focus.of(tester.element(control)).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(edit).controller.text, isEmpty);
    expect(current.hitTestable(), findsOneWidget);
    expect(actions, isEmpty);

    final scroll = find.byKey(const ValueKey('video_track_scroll'));
    final previous = find.byKey(const ValueKey('video_track_id:87'));
    await tester.drag(scroll, const Offset(0, 90));
    await tester.pumpAndSettle();
    expect(previous.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(previous).dy, lessThan(tester.getTopLeft(current).dy));
    await tester.tap(previous);
    expect(actions, [87]);
    expect(tester.takeException(), isNull);
  });

  test('真实轨道语言、来源、格式和未知编码均可查询，重复语言保留 ID', () {
    final a = VideoTrackRowData.subtitle(
      const SubtitleChoice(mpvTrackId: 31, title: 'Full', language: 'por', codec: 'subrip', isDefault: true),
      0,
      () {},
    );
    final b = VideoTrackRowData.subtitle(
      const SubtitleChoice(mpvTrackId: 56, title: 'SDH', language: 'pt-BR', codec: 'hdmv_pgs_subtitle', isForced: true),
      1,
      () {},
    );
    final unknown = VideoTrackRowData.subtitle(
      const SubtitleChoice(mpvTrackId: 99, title: '', language: 'qaa', codec: 'ass'),
      2,
      () {},
    );
    expect(a.identity, 'id:31');
    expect(b.identity, 'id:56');
    expect(a.title, contains('葡萄牙语'));
    expect(a.searchText, contains('português'));
    expect(b.title, contains('巴西葡萄牙语'));
    expect(b.format, '内封 PGS');
    expect(b.detail, startsWith('#56 · 强制'));
    expect(b.detail, contains('SDH'));
    expect(b.searchText, contains('sdh'));
    expect(unknown.title, contains('qaa'));
    expect(unknown.format, '内封 ASS');
  });

  for (final (count, size, dark) in [
    (30, const Size(390, 420), false),
    (60, const Size(310, 190), true),
    (60, const Size(460, 620), true),
  ]) {
    testWidgets('大量字幕保持原 ID 与本地搜索：$count / $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final selected = ValueNotifier<int>(100);
      addTearDown(selected.dispose);
      final actions = <int>[];
      await tester.pumpWidget(
        _host(
          ValueListenableBuilder<int>(
            valueListenable: selected,
            builder: (_, active, _) => VideoTrackSelector(
              label: '字幕轨',
              tracks: [
                for (var i = 0; i < count; i++)
                  VideoTrackRowData.subtitle(
                    SubtitleChoice(
                      mpvTrackId: 100 + i,
                      title: i >= 30 ? 'SDH' : 'Full',
                      language: _languages[i % _languages.length],
                      codec: i >= 30 ? 'hdmv_pgs_subtitle' : 'subrip',
                      selected: active == 100 + i,
                    ),
                    i,
                    () {
                      actions.add(100 + i);
                      selected.value = 100 + i;
                    },
                  ),
              ],
              onDisable: () => selected.value = -1,
              disableSelected: active == -1,
              settings: const [Text('字幕同步与样式')],
            ),
          ),
          dark: dark,
        ),
      );
      await tester.pumpAndSettle();
      final search = find.byKey(const ValueKey('video_track_search'));
      final edit = find.descendant(of: search, matching: find.byType(EditableText));
      final scroll = find
          .descendant(of: find.byKey(const ValueKey('video_track_scroll')), matching: find.byType(Scrollable))
          .first;
      expect(search, findsOneWidget);
      expect(find.byKey(const ValueKey('video_track_id:159')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.enterText(edit, count == 60 ? 'vie pgs' : 'Tiếng Việt');
      await tester.pumpAndSettle();
      expect(actions, isEmpty);
      final target = find.byKey(ValueKey('video_track_id:${count == 60 ? 159 : 129}'));
      await tester.scrollUntilVisible(target, 100, scrollable: scroll);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(actions, [count == 60 ? 159 : 129]);
      expect(tester.takeException(), isNull);
      await tester.enterText(edit, 'zzzz no-match');
      await tester.pumpAndSettle();
      final noMatch = find.text('没有匹配的轨道');
      await tester.scrollUntilVisible(noMatch, 100, scrollable: scroll);
      expect(noMatch, findsOneWidget);
      expect(actions.length, 1);
      await tester.drag(scroll, const Offset(0, 1000));
      await tester.pumpAndSettle();
      await tester.tap(find.text('收起列表'));
      await tester.pumpAndSettle();
      final settings = find.text('字幕同步与样式');
      await tester.scrollUntilVisible(settings, 80, scrollable: scroll);
      expect(settings, findsOneWidget);
      expect(actions.length, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('20 条音轨可按语言和编码查找，默认轨和声道信息保留', (tester) async {
    tester.view.physicalSize = const Size(420, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final actions = <int>[];
    await tester.pumpWidget(
      _host(
        VideoTrackSelector(
          label: '音轨',
          tracks: [
            for (var i = 0; i < 20; i++)
              VideoTrackRowData.audio(
                AudioTrackChoice(
                  mpvTrackId: i + 1,
                  title: i.isOdd ? 'Commentary' : 'Main',
                  language: _languages[i],
                  codec: i.isOdd ? 'aac' : 'flac',
                  channelCount: i.isOdd ? 2 : 6,
                  sampleRateHz: 48000,
                  isDefault: i == 0,
                  selected: i == 0,
                ),
                i,
                () => actions.add(i + 1),
              ),
          ],
          settings: const [Text('音频输出设备')],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(of: find.byKey(const ValueKey('video_track_search')), matching: find.byType(EditableText)),
      'fr aac',
    );
    await tester.pumpAndSettle();
    final target = find.byKey(const ValueKey('video_track_id:6'));
    await tester.tap(target);
    await tester.pumpAndSettle();
    expect(actions, [6]);
    expect(find.textContaining('2ch'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏键盘压缩高度时，搜索结果仍可直接选取并恢复常规列表', (tester) async {
    tester.view.physicalSize = const Size(820, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final height = ValueNotifier<double>(340);
    addTearDown(height.dispose);
    final selected = <int>[];
    await tester.pumpWidget(
      _host(
        Align(
          alignment: Alignment.topRight,
          child: ValueListenableBuilder<double>(
            valueListenable: height,
            builder: (_, value, _) => SizedBox(
              width: 340,
              height: value,
              child: VideoTrackSelector(
                label: '字幕轨',
                preferredLanguages: const ['yue', 'zh-HK', 'fra', 'qzz'],
                tracks: [
                  for (var i = 0; i < 66; i++)
                    VideoTrackRowData.subtitle(
                      SubtitleChoice(
                        mpvTrackId: i + 1,
                        title: 'Unique ${i + 1}',
                        language: switch (i) {
                          60 => 'zh-HK',
                          61 || 62 || 63 || 64 => 'qaa',
                          65 => 'yue',
                          _ => _languages[i % 30],
                        },
                        codec: i == 65 ? 'ass' : 'subrip',
                        isExternal: i == 65,
                        selected: i == 65,
                      ),
                      i,
                      () => selected.add(i + 1),
                    ),
                ],
                onDisable: () => selected.add(-1),
                onAddExternal: () => selected.add(-2),
                settings: const [Text('字幕同步与样式')],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final edit = find.descendant(
      of: find.byKey(const ValueKey('video_track_search')),
      matching: find.byType(EditableText),
    );
    expect(find.text('法语'), findsOneWidget);
    expect(find.text('语言 qzz'), findsNothing);
    await tester.tap(find.text('粤语'));
    await tester.pumpAndSettle();
    expect(find.text('找到 1 条轨道'), findsOneWidget);
    expect(find.byKey(const ValueKey('video_track_id:66')), findsOneWidget);
    expect(find.textContaining('外挂 ASS'), findsWidgets);
    await tester.tap(find.text('粤语'));
    await tester.pumpAndSettle();
    await tester.enterText(edit, '法语');
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 210);
    height.value = 90;
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(edit).controller.text, '法语');
    expect(tester.widget<EditableText>(edit).focusNode.hasFocus, isTrue);
    expect(selected, isEmpty);
    final first = find.byKey(const ValueKey('video_track_id:6'));
    final list = find.byKey(const ValueKey('video_track_scroll'));
    expect(first.hitTestable(), findsOneWidget);
    expect(tester.getRect(first).bottom, lessThanOrEqualTo(tester.getRect(list).bottom));
    expect(find.text('找到 2 条轨道').hitTestable(), findsOneWidget);
    final disable = find.byKey(const ValueKey('video_track_disable'));
    final external = find.byKey(const ValueKey('video_track_add_external'));
    expect(disable.hitTestable(), findsOneWidget);
    expect(external.hitTestable(), findsOneWidget);
    await tester.tap(external);
    await tester.tap(disable);
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(selected, [-2, -1, 6]);
    tester.view.viewInsets = FakeViewPadding.zero;
    height.value = 340;
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(edit).controller.text, '法语');
    expect(find.text('收起列表'), findsOneWidget);
    expect(find.byKey(const ValueKey('video_track_disable')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('少量字幕直接呈现，无多余搜索与收起操作', (tester) async {
    var id = 0;
    await tester.pumpWidget(
      _host(
        VideoTrackSelector(
          label: '字幕轨',
          tracks: [
            VideoTrackRowData.subtitle(
              const SubtitleChoice(mpvTrackId: 1, title: 'Full', language: 'eng', codec: 'ass'),
              0,
              () => id = 1,
            ),
            VideoTrackRowData.subtitle(
              const SubtitleChoice(mpvTrackId: 2, title: 'SDH', language: 'eng', codec: 'subrip'),
              1,
              () => id = 2,
            ),
          ],
          onDisable: () => id = -1,
          settings: const [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('video_track_search')), findsNothing);
    expect(find.text('收起列表'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('video_track_id:2')));
    expect(id, 2);
    await tester.tap(find.byKey(const ValueKey('video_track_disable')));
    expect(id, -1);
    expect(tester.takeException(), isNull);
  });
}
