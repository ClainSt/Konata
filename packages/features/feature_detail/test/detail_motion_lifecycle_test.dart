import 'package:feature_detail/src/ui/detail_motion_size.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  testWidgets('减少动态效果切换不重建展开内容、焦点或滚动位置', (tester) async {
    final reduce = ValueNotifier(false);
    final focus = FocusNode();
    addTearDown(reduce.dispose);
    addTearDown(focus.dispose);
    final scroll = find.byType(Scrollable);
    final content = SizedBox(
      width: 320,
      height: 160,
      child: Focus(
        focusNode: focus,
        child: ListView.builder(
          itemCount: 40,
          itemExtent: 42,
          itemBuilder: (_, index) => Text('分集 ${index + 1}'),
        ),
      ),
    );
    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Builder(
          builder: (context) => ValueListenableBuilder<bool>(
            valueListenable: reduce,
            builder: (context, reduced, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
              child: Center(
                child: DetailMotionSize(
                  alignment: Alignment.topCenter,
                  child: child!,
                ),
              ),
            ),
            child: content,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    focus.requestFocus();
    await tester.pump();
    expect(focus.hasFocus, isTrue);
    await tester.drag(scroll, const Offset(0, -350));
    await tester.pumpAndSettle();
    final state = tester.state<ScrollableState>(scroll);
    final pixels = state.position.pixels;
    expect(pixels, greaterThan(100));
    for (final reduced in [true, false, true]) {
      reduce.value = reduced;
      await tester.pump();
      await tester.pumpAndSettle();
      expect(tester.state<ScrollableState>(scroll), same(state));
      expect(state.position.pixels, closeTo(pixels, 0.1));
      expect(focus.hasFocus, isTrue);
      expect(
        find.byType(AnimatedSize),
        reduced ? findsNothing : findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
    }
  });

  testWidgets('进行中的尺寸动画切换为静态布局时立即结束', (tester) async {
    final reduced = ValueNotifier(false);
    final expanded = ValueNotifier(false);
    addTearDown(reduced.dispose);
    addTearDown(expanded.dispose);
    const contentKey = ValueKey('motion-lifecycle-content');
    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Builder(
          builder: (context) => ValueListenableBuilder<bool>(
            valueListenable: reduced,
            builder: (context, reduce, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
              child: Center(
                child: ValueListenableBuilder<bool>(
                  valueListenable: expanded,
                  builder: (context, open, _) => DetailMotionSize(
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                      key: contentKey,
                      width: 200,
                      height: open ? 220 : 40,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final stage = find.byType(DetailMotionSize);
    expect(tester.getSize(stage).height, 40);
    expanded.value = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 45));
    expect(tester.getSize(stage).height, inExclusiveRange(40, 220));
    reduced.value = true;
    await tester.pump();
    await tester.pump();
    expect(tester.getSize(stage).height, 220);
    expect(find.byType(AnimatedSize), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.takeException(), isNull);
    expanded.value = false;
    await tester.pump();
    expect(tester.getSize(stage).height, 40);
    reduced.value = false;
    await tester.pump();
    await tester.pumpAndSettle();
    expect(tester.getSize(stage).height, 40);
    expect(tester.takeException(), isNull);
  });
}
