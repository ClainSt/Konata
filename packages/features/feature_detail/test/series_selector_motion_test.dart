import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _first = Work(id: 'first', title: '第一季');
const _second = Work(id: 'second', title: '第二季');

void main() {
  for (final reduced in [false, true]) {
    testWidgets('系列抽屉遵循统一动效并保留选择结果（减弱动效：$reduced）', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: reduced);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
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
      expect(
        find.descendant(
          of: entry,
          matching: find.byType(KonataAdaptiveBackdropBlur),
        ),
        findsOneWidget,
      );
      expect(MediaQuery.disableAnimationsOf(tester.element(entry)), reduced);
      await tester.tap(entry);
      await tester.pump();
      final sheet = find.byKey(const Key('series_selector_bottom_sheet'));
      expect(sheet, findsOneWidget);
      final route = ModalRoute.of(tester.element(sheet))!;
      expect(
        route.transitionDuration,
        reduced ? Duration.zero : KonataOverlayStyle.enterDuration,
      );
      expect(
        route.reverseTransitionDuration,
        reduced ? Duration.zero : KonataOverlayStyle.exitDuration,
      );
      await tester.pumpAndSettle();
      final filter = find.byKey(const ValueKey<String>('series_filter_all'));
      final card = find.byKey(
        const ValueKey<String>('series_member_item_second'),
      );
      for (final target in [filter, card]) {
        final surface = find.descendant(
          of: target,
          matching: find.byType(AnimatedContainer),
        );
        expect(
          tester.widget<AnimatedContainer>(surface).duration,
          reduced ? Duration.zero : KonataTheme.motionMicro,
        );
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
      tester.view.physicalSize = bottomSheet
          ? const Size(390, 844)
          : const Size(1000, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final members = [
        for (var i = 0; i < 40; i++)
          Work(id: 'member-$i', title: i.isEven ? '目标 $i' : '其他 $i'),
      ];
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
      final list = bottomSheet ? find.byType(ListView) : find.byType(GridView);
      final scroll = find.descendant(
        of: list,
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(scroll).position;
      final initialId = SeriesMemberLabelResolver.filterMembers(
        members: members,
      ).first.id;
      final filteredId = SeriesMemberLabelResolver.filterMembers(
        members: members,
        query: '目标',
      ).first.id;
      final initial = find.byKey(
        ValueKey<String>('series_member_item_$initialId'),
      );
      final first = find.byKey(
        ValueKey<String>('series_member_item_$filteredId'),
      );
      expect(initial, findsOneWidget);
      expect(
        tester.getRect(list).contains(tester.getRect(initial).center),
        isTrue,
      );
      position.jumpTo(400);
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(300));
      await tester.enterText(
        find.descendant(
          of: find.byKey(const Key('series_selector_search_field')),
          matching: find.byType(EditableText),
        ),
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
