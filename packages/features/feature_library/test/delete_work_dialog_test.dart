import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_library/feature_library.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  for (final size in [
    const Size(1440, 900),
    const Size(1024, 700),
    const Size(390, 780),
    const Size(780, 390),
    const Size(900, 340),
  ]) {
    testWidgets('移出作品长标题下仍能查看影响范围、切换忽略选项和确认 $size', (tester) async {
      debugDefaultTargetPlatformOverride = size.width <= 780
          ? TargetPlatform.android
          : TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late BuildContext host;
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                host = context;
                return const Text('作品列表');
              },
            ),
          ),
        ),
      );
      final title = List.filled(28, '很长的作品名称及副标题 ').join();
      final outcome = showDeleteWorkDialog(
        host,
        work: Work(id: 'test', title: title),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final toggle = find.byType(Checkbox);
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.textContaining('播放记录'), findsOneWidget);
      expect(find.textContaining('媒体源文件'), findsOneWidget);
      expect(find.textContaining('手选图片'), findsOneWidget);
      await tester.tap(find.text('移出媒体库'));
      await tester.pumpAndSettle();
      expect((await outcome)?.ignoreFolderOnRescan, isTrue);
      expect(tester.takeException(), isNull);
    });
  }
}
