import 'dart:async';

import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

PhotosCleanupSnapshot _snapshot() => PhotosCleanupSnapshot(
  globalStats: const PhotosStorageStats(
    rootPath: 'fixture',
    totalBytes: 60,
    totalFiles: 6,
    workFolderCount: 3,
    byCategory: {},
  ),
  workEntries: [
    for (var index = 1; index <= 3; index++)
      WorkPhotoStorageEntry(
        workId: 'w$index',
        workDirKey: 'directory-$index',
        displayTitle: '第$index部作品',
        folderPath: 'fixture/directory-$index',
        isOrphan: false,
        totalBytes: index * 10,
        totalFiles: 2,
        byCategory: {
          PhotoStorageCategory.thumbnails: PhotoCategoryStat(bytes: index * 4, files: 1),
          PhotoStorageCategory.backdrops: PhotoCategoryStat(bytes: index * 6, files: 1),
        },
      ),
  ],
);

void main() {
  testWidgets('图片清理窄屏大字号仍能区分残留目录并勾选', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 700);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    const bytes = 123 * 1024 * 1024;
    const snapshot = PhotosCleanupSnapshot(
      globalStats: PhotosStorageStats(
        rootPath: 'fixture',
        totalBytes: bytes,
        totalFiles: 1234,
        workFolderCount: 1,
        byCategory: {},
      ),
      workEntries: [
        WorkPhotoStorageEntry(
          workId: 'orphan',
          displayTitle: '过往作品',
          folderPath: 'fixture/orphan',
          isOrphan: true,
          totalBytes: bytes,
          totalFiles: 1234,
          byCategory: {PhotoStorageCategory.thumbnails: PhotoCategoryStat(bytes: bytes, files: 1234)},
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => GestureDetector(
              onTap: () => showPhotoCustomCleanupDialog(context, snapshot: snapshot),
              child: const Text('打开清理'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开清理'));
    await tester.pumpAndSettle();
    final scrollable = find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first;
    final title = find.text('过往作品');
    await tester.scrollUntilVisible(title, 150, scrollable: scrollable);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.renderObject<RenderParagraph>(title).didExceedMaxLines, isFalse);
    expect(find.text('残留目录').hitTestable(), findsOneWidget);
    expect(find.byIcon(Icons.folder_delete_outlined).hitTestable(), findsOneWidget);
    expect(find.text('123.0 MB').hitTestable(), findsOneWidget);
    expect(find.text('1234 张').hitTestable(), findsOneWidget);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.textContaining('共 0 张图片'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('清理期间打开其他页面，迟到的完成回调只关闭原清理弹窗', (tester) async {
    final nav = GlobalKey<NavigatorState>();
    final done = Completer<void>();
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        theme: KonataTheme.darkTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => GestureDetector(
              onTap: () => showPhotoCustomCleanupDialog(
                context,
                snapshot: _snapshot(),
                onExecuteCleanup: (selection) async {
                  calls++;
                  await done.future;
                  return (removedFiles: 3, freedBytes: 24);
                },
              ),
              child: const Text('设置页'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('设置页'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清理所选'));
    await tester.pump();
    expect(calls, 1);
    unawaited(
      nav.currentState!.push(PageRouteBuilder<void>(pageBuilder: (_, _, _) => const Scaffold(body: Text('新页面')))),
    );
    await tester.pumpAndSettle();
    done.complete();
    await tester.pumpAndSettle();
    expect(find.text('新页面'), findsOneWidget);
    expect(find.text('自定义图片清理', skipOffstage: false), findsNothing);
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('设置页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final size in const [Size(1440, 900), Size(1024, 700), Size(390, 780), Size(780, 390)]) {
    testWidgets('图片清理预估和提交均排除隐藏作品，键盘收起后可操作 $size', (tester) async {
      tester.view.physicalSize = size;
      debugDefaultTargetPlatformOverride = size.shortestSide < 600 ? TargetPlatform.android : TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      PhotoCustomCleanupSelection? selected;
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: Builder(
              builder: (context) => GestureDetector(
                onTap: () async {
                  selected = await showPhotoCustomCleanupDialog(context, snapshot: _snapshot());
                },
                child: const Text('打开清理'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开清理'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final input = find.byType(EditableText);
      await tester.ensureVisible(input);
      await tester.enterText(input, '没有该作品');
      await tester.pumpAndSettle();
      expect(find.textContaining('共 0 张图片'), findsOneWidget);
      final submit = find.text('清理所选');
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      final button = tester.widget<KonataPillButton>(
        find.ancestor(of: submit, matching: find.byType(KonataPillButton)),
      );
      expect(button.onPressed, isNull);
      await tester.ensureVisible(input);
      await tester.enterText(input, '第2部');
      await tester.pumpAndSettle();
      if (size.shortestSide < 600) {
        tester.view.viewInsets = FakeViewPadding(bottom: size.width > size.height ? 188 : 312);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.getRect(input).bottom, lessThanOrEqualTo(size.height - tester.view.viewInsets.bottom + 1));
        expect(input.hitTestable(), findsOneWidget);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
      }
      expect(find.textContaining('共 1 张图片'), findsOneWidget);
      expect(find.textContaining('8 B'), findsWidgets);
      final art = find.text('背景原画');
      await tester.ensureVisible(art);
      await tester.pumpAndSettle();
      await tester.tap(art);
      await tester.pumpAndSettle();
      expect(find.textContaining('共 2 张图片'), findsOneWidget);
      expect(find.textContaining('20 B'), findsWidgets);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(submit);
      await tester.pumpAndSettle();
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(selected!.workDirKeys, {'directory-2'});
      expect(selected!.workId, 'w2');
      expect(selected!.categories, contains(PhotoStorageCategory.backdrops));
      expect(tester.takeException(), isNull);
    });
  }
}
