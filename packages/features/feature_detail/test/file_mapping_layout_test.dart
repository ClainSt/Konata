import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  testWidgets('超长目录批选及分集浮层在桌面与窄屏均无布局异常', (tester) async {
    final folder =
        '动画-单作品/86 -不存在的战区- (2021) {tmdb-100565}/CDs/${'Avid／Hands Up to the Sky アルケミラ'.padRight(220, '长')}';
    final rows = [
      for (var i = 0; i < 4; i++)
        EditableFileMappingRow(
          variant: MediaVariant(
            id: 'v$i',
            workId: 'w',
            sourceId: 's',
            fileSize: 1000,
            fileName: '第$i集.mkv',
            relativePath: '${i < 2 ? folder : 'SPs'}/第$i集.mkv',
          ),
          category: EpisodeCategory.main,
          seasonNumber: 1,
          episodeNumber: i + 1,
          extraType: ExtraKind.sp,
        ),
    ];
    String? copiedText;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    for (final width in [760.0, 360.0]) {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      final selected = <String>{};
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(width),
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: FileMappingPanel(
              rows: rows,
              selectedVariantIds: selected,
              referenceEpisodes: const [],
              defaultMainSeason: 1,
              saving: false,
              hasLockedMappings: false,
              onChanged: () {},
              onResetAutoMappings: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('mapping_folder_select')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final folderLabel = find.text(folder.split('/').last);
      final folderStyle = tester
          .widget<RichText>(
            find.descendant(of: folderLabel, matching: find.byType(RichText)),
          )
          .text
          .style!;
      expect(folderStyle.fontFamily, KonataTheme.uiFontFamily);
      expect(
        folderStyle.decoration?.contains(TextDecoration.underline) ?? false,
        isFalse,
      );
      await tester.tap(folderLabel);
      await tester.pumpAndSettle();
      expect(selected, {'v0', 'v1'});
      expect(tester.takeException(), isNull);
      await tester.longPress(
        find.byKey(const ValueKey('mapping_file_info_v0')),
      );
      await tester.pumpAndSettle();
      expect(find.text('文件信息'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is SelectableText &&
              widget.data == rows.first.variant.fileName,
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is SelectableText &&
              widget.data == rows.first.variant.relativePath,
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('复制文件名'));
      await tester.pumpAndSettle();
      expect(copiedText, rows.first.variant.fileName);
      await tester.longPress(
        find.byKey(const ValueKey('mapping_file_info_v0')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制相对路径'));
      await tester.pumpAndSettle();
      expect(copiedText, rows.first.variant.relativePath);
      await tester.tap(find.byType(EpisodeSlotPickerButton).first);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final header = find.text('TMDB 正片分集');
      expect(header, findsOneWidget);
      final headerContext = tester.element(header);
      final inheritedStyle = DefaultTextStyle.of(headerContext).style;
      final renderedStyle = tester
          .widget<RichText>(
            find.descendant(of: header, matching: find.byType(RichText)),
          )
          .text
          .style!;
      debugPrint('分集浮层宽度=$width 继承样式=$inheritedStyle 实际样式=$renderedStyle');
      expect(
        renderedStyle.decoration?.contains(TextDecoration.underline) ?? false,
        isFalse,
        reason: '浮层标题不得继承根 Overlay 的缺失文本上下文警示线',
      );
      expect(renderedStyle.fontFamily, KonataTheme.uiFontFamily);
      final search = find.byType(EditableText).last;
      final panel = tester.widget<KonataGlassPanel>(
        find
            .ancestor(of: search, matching: find.byType(KonataGlassPanel))
            .first,
      );
      expect(panel.backdropFilter, KonataTheme.blurFilterOverlay);
      expect(panel.corners, KonataTheme.borderRadiusCard);
      expect(
        find.ancestor(
          of: search,
          matching: find.byType(KonataAdaptiveBackdropBlur),
        ),
        findsOneWidget,
      );
      await tester.enterText(search, '第 03 集');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
    }
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  for (final (target, size, scale, dark) in const [
    (TargetPlatform.windows, Size(1440, 900), 1.0, true),
    (TargetPlatform.windows, Size(580, 700), 2.0, false),
    (TargetPlatform.android, Size(390, 780), 2.0, true),
    (TargetPlatform.android, Size(780, 390), 1.0, false),
    (TargetPlatform.android, Size(800, 1280), 2.0, false),
    (TargetPlatform.android, Size(1280, 800), 2.0, true),
  ]) {
    testWidgets('分集浮层继承锚点主题及文字并随锚点卸载 $target $size $scale $dark', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = target;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final theme = ValueNotifier(dark);
      addTearDown(theme.dispose);
      final row = EditableFileMappingRow(
        variant: const MediaVariant(
          id: 'portal-variant',
          workId: 'portal-work',
          sourceId: 'portal-source',
          fileSize: 1000,
          fileName: '第一集.mkv',
          relativePath: 'BD/第一集.mkv',
        ),
        category: EpisodeCategory.main,
        seasonNumber: 1,
        episodeNumber: 1,
        extraType: ExtraKind.sp,
      );
      (EpisodeCategory, int, int, ExtraKind?, bool)? picked;
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? KonataTheme.lightTheme() : KonataTheme.darkTheme(),
          home: ValueListenableBuilder<bool>(
            valueListenable: theme,
            builder: (_, value, child) => Theme(
              data: value ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
              child: Scaffold(
                body: SafeArea(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 36),
                      child: SizedBox(
                        width: 230,
                        child: EpisodeSlotPickerButton(
                          row: row,
                          referenceEpisodes: const [],
                          defaultMainSeason: 1,
                          enabled: true,
                          onPicked:
                              (category, season, episode, extra, special) {
                                picked = (
                                  category,
                                  season,
                                  episode,
                                  extra,
                                  special,
                                );
                              },
                        ),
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
      final anchor = find.byType(EpisodeSlotPickerButton);
      await tester.tap(anchor);
      await tester.pumpAndSettle();
      final search = find.byType(EditableText);
      expect(search, findsOneWidget);
      await tester.enterText(search, '第 03 集');
      await tester.pumpAndSettle();

      void verifyContext(bool expectedDark) {
        final group = find.text('TMDB 正片分集');
        expect(group, findsOneWidget);
        final anchorContext = tester.element(anchor);
        final groupContext = tester.element(group);
        expect(groupContext.palette.isDark, expectedDark);
        expect(
          DefaultTextStyle.of(groupContext).style,
          DefaultTextStyle.of(anchorContext).style,
        );
        expect(
          MediaQuery.textScalerOf(groupContext).scale(14),
          closeTo(14 * scale, .01),
        );
        final option = find.descendant(
          of: find.byType(KonataPopoverOptionTile),
          matching: find.text('正片 · 第 03 集'),
        );
        for (final label in [group, option]) {
          final effective = tester
              .widget<RichText>(
                find.descendant(of: label, matching: find.byType(RichText)),
              )
              .text
              .style!;
          expect(effective.fontFamily, KonataTheme.uiFontFamily);
          expect(
            effective.decoration?.contains(TextDecoration.underline) ?? false,
            isFalse,
          );
        }
      }

      verifyContext(dark);
      final searchState = tester.state<EditableTextState>(search);
      final focus = tester.widget<EditableText>(search).focusNode;
      expect(focus.hasFocus, isTrue);
      theme.value = !dark;
      await tester.pumpAndSettle();
      verifyContext(!dark);
      expect(tester.state<EditableTextState>(search), same(searchState));
      expect(focus.hasFocus, isTrue);
      expect(tester.widget<EditableText>(search).controller.text, '第 03 集');

      await tester.tap(
        find.descendant(
          of: find.byType(KonataPopoverOptionTile),
          matching: find.text('正片 · 第 03 集'),
        ),
      );
      await tester.pumpAndSettle();
      expect(picked, (EpisodeCategory.main, 1, 3, null, false));
      expect(search, findsNothing);

      await tester.tap(anchor);
      await tester.pumpAndSettle();
      await tester.enterText(search, '第 03 集');
      await tester.pumpAndSettle();
      expect(search, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(search, findsNothing);
      expect(find.byType(KonataPopoverOptionTile), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
