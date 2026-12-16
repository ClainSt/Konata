import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  for (final status in ['当前', '被覆盖', '已关闭', '退出动画中']) {
    testWidgets('异步弹窗完成只能作用于原路由，状态为$status', (tester) async {
      final key = GlobalKey<NavigatorState>();
      late BuildContext page;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: key,
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                page = context;
                return const Text('宿主页面');
              },
            ),
          ),
        ),
      );
      late BuildContext dialog;
      final result = showKonataGlassDialog<bool>(
        context: page,
        builder: (context) {
          dialog = context;
          return const KonataGlassDialog(title: '原弹窗', child: Text('正在保存'));
        },
      );
      await tester.pumpAndSettle();
      final nav = key.currentState!;
      if (status == '已关闭' || status == '退出动画中') {
        nav.pop(false);
        if (status == '已关闭') await tester.pumpAndSettle();
      } else if (status == '被覆盖') {
        unawaited(nav.push(PageRouteBuilder<void>(pageBuilder: (_, _, _) => const Scaffold(body: Text('上层页面')))));
        await tester.pumpAndSettle();
      }
      if (status != '当前') expect(dismissCurrentKonataPopup(dialog), isFalse);
      completeKonataDialog(dialog, true);
      await tester.pumpAndSettle();
      expect(await result, status == '当前' || status == '被覆盖');
      expect(find.text('原弹窗', skipOffstage: false), findsNothing);
      if (status == '被覆盖') {
        expect(find.text('上层页面'), findsOneWidget);
        nav.pop();
        await tester.pumpAndSettle();
      }
      expect(find.text('宿主页面'), findsOneWidget);
      expect(nav.canPop(), isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('无返回值弹窗与普通页面上下文不会相互干扰', (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        theme: KonataTheme.darkTheme(),
        home: const Scaffold(body: Text('首页')),
      ),
    );
    late BuildContext page;
    unawaited(
      key.currentState!.push(
        PageRouteBuilder<void>(
          pageBuilder: (context, _, _) {
            page = context;
            return const Scaffold(body: Text('设置页'));
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    late BuildContext dialog;
    final done = showKonataGlassDialog<void>(
      context: page,
      builder: (context) {
        dialog = context;
        return const KonataGlassDialog(title: '恢复', child: Text('确认'));
      },
    );
    await tester.pumpAndSettle();
    expect(dismissCurrentKonataPopup(page), isFalse);
    completeKonataDialog(page);
    await tester.pumpAndSettle();
    expect(find.text('确认'), findsOneWidget);
    expect(dismissCurrentKonataPopup(dialog), isTrue);
    expect(dismissCurrentKonataPopup(dialog), isFalse);
    completeKonataDialog(dialog);
    await tester.pumpAndSettle();
    expect(find.text('设置页'), findsOneWidget);
    expect(dismissCurrentKonataPopup(page), isFalse);
    expect(find.text('确认'), findsNothing);
    await done;
    expect(tester.takeException(), isNull);
  });
}
