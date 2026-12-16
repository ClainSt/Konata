import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _first = Work(id: 'first', title: '第一季');
const _second = Work(id: 'second', title: '第二季');

void main() {
  for (final compact in [false, true]) {
    testWidgets('系列卡片及搜索即时纠正旧的自动季号，手机布局 $compact', (tester) async {
      tester.view.physicalSize = compact ? const Size(400, 850) : const Size(1350, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const first = Work(
        id: 'first',
        title: '葬送的芙莉莲',
        year: 2023,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        seriesLabel: '第 1 季',
      );
      final second = _second.copyWith(
        title: '葬送的芙莉莲 第二季',
        year: 2026,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        seriesLabel: '第 1 季',
      );
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Center(
            child: SeriesSwitcherDropdown(
              members: [first, second],
              activeWork: first,
              seriesGroup: null,
              imageLoader: createStubImageLoader(),
              onSelectWork: (_) {},
              compact: compact,
              useBottomSheet: compact,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('series_switcher_capsule')));
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey<String>('series_member_item_second'));
      expect(find.descendant(of: card, matching: find.text('第 2 季')), findsOneWidget);
      expect(find.text('第 1 季'), findsOneWidget);
      final search = find.descendant(
        of: find.byKey(const Key('series_selector_search_field')),
        matching: find.byType(EditableText),
      );
      for (final (query, visible) in [('第 1 季', false), ('第 2 季', true)]) {
        await tester.enterText(search, query);
        await tester.pumpAndSettle();
        expect(card, visible ? findsOneWidget : findsNothing);
      }
    });
  }

  for (final (label, size, sheet) in [
    ('手机竖屏', const Size(375.4, 834.5), true),
    ('手机横屏', const Size(834.5, 375.4), false),
    ('平板竖屏', const Size(812.8, 1219.2), false),
    ('平板横屏', const Size(1219.2, 812.8), false),
    ('平板分屏', const Size(420, 760), false),
    ('Windows 最小窗口', const Size(947, 613.5), false),
  ]) {
    testWidgets('系列长标题完整且首卡可达 $label', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const longTitle = '动画作品完整长名称第一季纪念合集特别篇收藏版全新映像';
      final members = [
        const Work(id: 'responsive-first', title: longTitle, year: 2024),
        const Work(id: 'responsive-second', title: '第二季', year: 2025),
        for (var i = 0; i < 12; i++) Work(id: 'responsive-$i', title: '其他作品 $i', year: 2026),
      ];
      final group = SeriesGroup(
        id: 'responsive-series',
        title: '动画系列完整长名称纪念合集收藏版',
        createdAt: DateTime(2024),
        updatedAt: DateTime(2024),
      );
      final selected = <String>[];
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Center(
            child: SeriesSwitcherDropdown(
              seriesGroup: group,
              members: members,
              activeWork: members.first,
              imageLoader: createStubImageLoader(),
              onSelectWork: selected.add,
              compact: sheet,
              useBottomSheet: sheet,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('series_switcher_capsule')));
      await tester.pumpAndSettle();
      final modal = find.byKey(Key(sheet ? 'series_selector_bottom_sheet' : 'series_selector_glass_dialog'));
      expect(modal, findsOneWidget);
      final search = find.byKey(const Key('series_selector_search_field'));
      await tester.enterText(find.descendant(of: search, matching: find.byType(EditableText)), longTitle);
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey<String>('series_member_item_responsive-first'));
      expect(card, findsOneWidget);
      final title = find.descendant(of: card, matching: find.text(longTitle));
      final paragraph = tester.renderObject<RenderParagraph>(title);
      expect(paragraph.didExceedMaxLines, isFalse, reason: '$label 作品名必须完整');
      final type = KonataTypography.of(tester.element(title));
      expect(tester.widget<Text>(title).style!.fontSize!, closeTo(type.body, .01));
      final heading = find.descendant(of: modal, matching: find.text(group.title));
      expect(heading, findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(heading).didExceedMaxLines, isFalse, reason: '$label 系列名必须完整');
      final scroll = find.descendant(
        of: modal,
        matching: find.byWidgetPredicate((w) => w is ListView || w is GridView),
      );
      expect(scroll, findsOneWidget);
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      final viewport = tester.getRect(scroll);
      expect(viewport.contains(tester.getRect(card).center), isTrue);
      expect(tester.takeException(), isNull);
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(selected, ['responsive-first']);
    });
  }

  testWidgets('系列选择器随窗口宽度重排，保持搜索与首卡', (tester) async {
    tester.view.physicalSize = const Size(1219.2, 812.8);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final selected = <String>[];
    const members = [
      Work(id: 'first', title: '动画作品第一季纪念合集', year: 2024),
      Work(id: 'second', title: '动画作品第二季收藏版', year: 2025),
      Work(id: 'third', title: '另一部作品', year: 2026),
    ];
    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Center(
          child: SeriesSwitcherDropdown(
            seriesGroup: null,
            members: members,
            activeWork: members.first,
            imageLoader: createStubImageLoader(),
            onSelectWork: selected.add,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('series_switcher_capsule')));
    await tester.pumpAndSettle();
    final search = find.descendant(
      of: find.byKey(const Key('series_selector_search_field')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(search, '动画作品');
    await tester.pumpAndSettle();
    final first = find.byKey(const ValueKey<String>('series_member_item_first'));
    final second = find.byKey(const ValueKey<String>('series_member_item_second'));
    expect(tester.getRect(first).top, closeTo(tester.getRect(second).top, 1));
    expect(tester.getRect(first).right, lessThan(tester.getRect(second).left));
    tester.view.physicalSize = const Size(420, 760);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(search).controller.text, '动画作品');
    expect(tester.getRect(first).bottom, lessThan(tester.getRect(second).top));
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(1219.2, 812.8);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(search).controller.text, '动画作品');
    expect(tester.getRect(first).top, closeTo(tester.getRect(second).top, 1));
    expect(tester.getRect(first).right, lessThan(tester.getRect(second).left));
    expect(tester.takeException(), isNull);
    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(selected, ['second']);
  });

  testWidgets('矮横屏键盘出现时搜索保持焦点与查询，关闭后恢复筛选', (tester) async {
    tester.view.physicalSize = const Size(834.5, 375.4);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final selected = <String>[];
    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Center(
          child: SeriesSwitcherDropdown(
            seriesGroup: null,
            members: const [_first, _second],
            activeWork: _first,
            imageLoader: createStubImageLoader(),
            onSelectWork: selected.add,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('series_switcher_capsule')));
    await tester.pumpAndSettle();
    final search = find.descendant(
      of: find.byKey(const Key('series_selector_search_field')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(search, '第二季');
    await tester.pumpAndSettle();
    final focus = tester.widget<EditableText>(search).focusNode;
    expect(focus.hasFocus, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 230);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(search).focusNode, same(focus));
    expect(focus.hasFocus, isTrue);
    expect(tester.widget<EditableText>(search).controller.text, '第二季');
    expect(find.byKey(const ValueKey<String>('series_filter_all')), findsNothing);
    expect(tester.getRect(search).bottom, lessThanOrEqualTo(145.4));
    expect(tester.takeException(), isNull);
    tester.view.viewInsets = const FakeViewPadding();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('series_filter_all')), findsOneWidget);
    expect(tester.widget<EditableText>(search).controller.text, '第二季');
    final second = find.byKey(const ValueKey<String>('series_member_item_second'));
    await tester.ensureVisible(second);
    await tester.pumpAndSettle();
    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(selected, ['second']);
    expect(tester.takeException(), isNull);
  });
  for (final reduced in [false, true]) {
    testWidgets('系列抽屉遵循统一动效并保留选择结果（减弱动效：$reduced）', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.accessibilityFeaturesTestValue = FakeAccessibilityFeatures(disableAnimations: reduced);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final selected = <String>[];
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Center(
            child: SeriesSwitcherDropdown(
              seriesGroup: null,
              members: const [_first, _second],
              activeWork: _first,
              imageLoader: createStubImageLoader(),
              onSelectWork: selected.add,
              compact: true,
              useBottomSheet: true,
            ),
          ),
        ),
      );
      final entry = find.byKey(const Key('series_switcher_capsule'));
      final panel = tester.widget<KonataGlassPanel>(
        find.descendant(of: entry, matching: find.byType(KonataGlassPanel)),
      );
      expect(panel.corners, KonataTheme.borderRadiusPill);
      expect(panel.backdropFilter, KonataTheme.blurFilterControl);
      expect(find.descendant(of: entry, matching: find.byType(KonataAdaptiveBackdropBlur)), findsOneWidget);
      expect(MediaQuery.disableAnimationsOf(tester.element(entry)), reduced);
      await tester.tap(entry);
      await tester.pump();
      final sheet = find.byKey(const Key('series_selector_bottom_sheet'));
      expect(sheet, findsOneWidget);
      final route = ModalRoute.of(tester.element(sheet))!;
      expect(route.transitionDuration, reduced ? Duration.zero : KonataOverlayStyle.enterDuration);
      expect(route.reverseTransitionDuration, reduced ? Duration.zero : KonataOverlayStyle.exitDuration);
      await tester.pumpAndSettle();
      final filter = find.byKey(const ValueKey<String>('series_filter_all'));
      final card = find.byKey(const ValueKey<String>('series_member_item_second'));
      for (final target in [filter, card]) {
        final surface = find.descendant(of: target, matching: find.byType(AnimatedContainer));
        expect(tester.widget<AnimatedContainer>(surface).duration, reduced ? Duration.zero : KonataTheme.motionMicro);
      }
      final sheetBounds = tester.getRect(sheet);
      expect(sheetBounds.bottom, closeTo(844, 1));
      expect(sheetBounds.width, closeTo(390, 1));
      await tester.tapAt(Offset(sheetBounds.center.dx, sheetBounds.top / 2));
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(selected, isEmpty);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      final handle = tester.getTopLeft(sheet) + const Offset(195, 9);
      await tester.dragFrom(handle, const Offset(0, 100));
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(selected, isEmpty);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(selected, ['second']);
      expect(sheet, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final bottomSheet in [true, false]) {
    testWidgets('长系列筛选从完整首卡重新开始：$bottomSheet', (tester) async {
      tester.view.physicalSize = bottomSheet ? const Size(390, 844) : const Size(1000, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final members = [for (var i = 0; i < 40; i++) Work(id: 'member-$i', title: i.isEven ? '目标 $i' : '其他 $i')];
      final selected = <String>[];
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Center(
            child: SeriesSwitcherDropdown(
              seriesGroup: null,
              members: members,
              activeWork: members.first,
              imageLoader: createStubImageLoader(),
              onSelectWork: selected.add,
              compact: bottomSheet,
              useBottomSheet: bottomSheet,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('series_switcher_capsule')));
      await tester.pumpAndSettle();
      final list = find.byType(ListView);
      final scroll = find.descendant(of: list, matching: find.byType(Scrollable));
      final position = tester.state<ScrollableState>(scroll).position;
      final initialId = SeriesMemberLabelResolver.filterMembers(members: members).first.id;
      final filteredId = SeriesMemberLabelResolver.filterMembers(members: members, query: '目标').first.id;
      final initial = find.byKey(ValueKey<String>('series_member_item_$initialId'));
      final first = find.byKey(ValueKey<String>('series_member_item_$filteredId'));
      expect(initial, findsOneWidget);
      expect(tester.getRect(list).contains(tester.getRect(initial).center), isTrue);
      position.jumpTo(400);
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(300));
      await tester.enterText(
        find.descendant(of: find.byKey(const Key('series_selector_search_field')), matching: find.byType(EditableText)),
        '目标',
      );
      await tester.pumpAndSettle();
      expect(position.pixels, closeTo(0, 1));
      expect(first, findsOneWidget);
      final bounds = tester.getRect(first);
      expect(bounds.top, greaterThanOrEqualTo(tester.getRect(list).top));
      expect(bounds.bottom, lessThanOrEqualTo(tester.getRect(list).bottom));
      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(selected, [filteredId]);
      expect(tester.takeException(), isNull);
    });
  }
}
