import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

const _boundary = ValueKey('native_series_management_capture');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实 Windows 最小窗口管理菜单与系列编组保存', (tester) async {
    expect(Platform.isWindows, isTrue);
    const outputPath = String.fromEnvironment(
      'KONATA_DETAIL_MANAGEMENT_CAPTURE',
    );
    expect(outputPath, isNotEmpty);
    final output = Directory(outputPath);
    expect(output.existsSync(), isTrue);
    expect(output.listSync(), isEmpty);
    final root = await File(
      Platform.resolvedExecutable,
    ).parent.createTemp('konata-native-series-');
    final host = WindowsPlaybackWindowAdapter();
    final bridge = WindowsD3d11VideoBridge();
    KonataBootstrapContext? bootstrap;
    final evidence = <String, Object?>{
      'fixture': 'isolated-synthetic-library-metadata',
      'capture_kind': 'native-window-flutter-client',
      'font_scale_is_local_override': false,
    };

    const first = WorkId.trusted('native-series-first');
    const second = WorkId.trusted('native-series-second');
    const candidate = WorkId.trusted('native-series-candidate');
    const group = SeriesGroupId.trusted('native-series-group');
    const longTitle = '穿越漫长星海与记忆之城的少女们在冬日重新相遇并寻找失落的放映机特别纪念篇';
    const secondTitle = '记忆之城第二季';
    const candidateTitle = '记忆之城外传';
    const labels = [
      '重新抓取数据',
      '手动编辑信息',
      '手动精确匹配',
      '管理系列编组',
      '并入其他作品',
      '编辑封面海报',
      '编辑横版背景',
      '编辑标题徽标',
      '移除这部作品',
    ];

    final page = find.byType(WorkDetailPage);
    final dialog = find.byType(SeriesManageDialog);
    final gear = find.byKey(const Key('detail_gear_menu_button'));
    final play = find.byKey(const Key('detail_primary_play_button'));
    final series = find.byKey(const Key('series_switcher_capsule'));

    Size viewSize() => tester.view.physicalSize / tester.view.devicePixelRatio;

    Future<void> frames() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> until(bool Function() ready, String reason) async {
      final timer = Stopwatch()..start();
      while (!ready() && timer.elapsed < const Duration(seconds: 20)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: reason);
    }

    Future<void> reach(Finder finder) async {
      expect(finder, findsOneWidget);
      await tester.ensureVisible(finder);
      await frames();
      expect(finder.hitTestable(), findsOneWidget);
    }

    Future<void> tap(Finder finder) async {
      await reach(finder);
      await tester.tap(finder.hitTestable());
      await frames();
    }

    Map<String, double> rectData(Rect rect) => {
      'x': rect.left,
      'y': rect.top,
      'width': rect.width,
      'height': rect.height,
    };

    void fullText(Finder finder, String text) {
      expect(finder, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      expect(paragraph.didExceedMaxLines, isFalse, reason: text);
      for (var i = 0; i < text.length; i++) {
        expect(
          paragraph.getBoxesForSelection(
            TextSelection(baseOffset: i, extentOffset: i + 1),
          ),
          isNotEmpty,
          reason: '文字未完整排版：$text',
        );
      }
    }

    Future<void> capture(String name) async {
      await frames();
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_boundary),
      );
      final image = await boundary.toImage(
        pixelRatio: tester.view.devicePixelRatio,
      );
      try {
        final data = (await image.toByteData(format: ImageByteFormat.png))!;
        final file = File('${output.path}/$name.png');
        expect(file.existsSync(), isFalse);
        await file.writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          flush: true,
        );
        expect(image.width, closeTo(tester.view.physicalSize.width, 2));
        expect(image.height, closeTo(tester.view.physicalSize.height, 2));
        evidence['capture_$name'] = {
          'width': image.width,
          'height': image.height,
        };
      } finally {
        image.dispose();
      }
    }

    Finder menuLabel(String label) => find.descendant(
      of: find.byType(KonataPopoverOptionTile),
      matching: find.text(label),
    );
    Finder member(String title) =>
        find.descendant(of: dialog, matching: find.text(title));
    Finder rowOf(String title) => find
        .ancestor(of: member(title), matching: find.byType(KonataSurfaceCard))
        .first;
    Finder fieldOf(String title) =>
        find.descendant(of: rowOf(title), matching: find.byType(EditableText));
    Finder action(String title, String tooltip) => find.descendant(
      of: rowOf(title),
      matching: find.byWidgetPredicate(
        (w) => w is KonataCapsuleIconButton && w.tooltip == tooltip,
      ),
    );
    final list = find.descendant(of: dialog, matching: find.byType(ListView));

    Future<void> showMember(String title) async {
      final scroller = find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first;
      final controller = tester.widget<ListView>(list).controller!;
      controller.jumpTo(0);
      await frames();
      if (member(title).evaluate().isEmpty) {
        await tester.scrollUntilVisible(
          member(title),
          100,
          scrollable: scroller,
        );
      }
      await reach(member(title));
      fullText(member(title), title);
    }

    Future<void> openManage() async {
      await tap(gear);
      await until(() => menuLabel('管理系列编组').evaluate().length == 1, '管理菜单未出现');
      await tap(menuLabel('管理系列编组'));
      await until(() => dialog.evaluate().length == 1, '系列管理弹窗未出现');
    }

    try {
      await acrylic.Window.initialize();
      final win =
          wm.WindowManager.instance.getCurrent() ??
          (throw StateError('原生窗口未就绪'));
      win.isFullScreen = false;
      if (win.isMaximized) win.unmaximize();
      win.titleBarStyle = wm.TitleBarStyle.hidden;
      win.isWindowControlButtonsVisible = false;
      const minimum = KonataPlaybackTokens.desktopNormalWindowMinSize;
      win.minimumSize = wm.SizeToNative(minimum).toNative();
      win.setSize(wm.SizeToNative(minimum).toNative(), false);
      win.center();
      win.show();

      Future<void> resize(String name, Size requested) async {
        win.setSize(wm.SizeToNative(requested).toNative(), false);
        await until(() {
          final actual = viewSize();
          return (actual.width - requested.width).abs() < 40 &&
              (actual.height - requested.height).abs() < 40;
        }, '真实窗口尺寸未生效：$name');
        await frames();
        final outer = wm.NativeSizeToSize(win.size).toSize();
        final actual = viewSize();
        expect(wm.NativeSizeToSize(win.minimumSize).toSize(), minimum);
        expect(outer.width, closeTo(requested.width, 2));
        expect(outer.height, closeTo(requested.height, 2));
        expect(actual.width, lessThanOrEqualTo(outer.width + 2));
        expect(actual.height, lessThanOrEqualTo(outer.height + 2));
        evidence[name] = {
          'outer_width': outer.width,
          'outer_height': outer.height,
          'logical_width': actual.width,
          'logical_height': actual.height,
          'physical_width': tester.view.physicalSize.width,
          'physical_height': tester.view.physicalSize.height,
          'device_pixel_ratio': tester.view.devicePixelRatio,
          'system_font_scale': tester.platformDispatcher.textScaleFactor,
        };
      }

      final boot = await KonataBootstrapContext.initialize(
        platform: KonataPlatform.windows,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: host,
        desktopSurfaceBridge: bridge,
        desktopProfileDelegate: createWindowsMpvProfileDelegate(),
        legacyCodePageDecoder: windowsLegacyCodePageDecoder,
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      bootstrap = boot;
      final db = boot.databases.library;
      db.seriesGroups.upsert(
        const SeriesGroupRecord(id: group, title: '记忆之城系列'),
      );
      for (final (id, title, order, label) in [
        (first, longTitle, 1, '第一季'),
        (second, secondTitle, 2, '第二季'),
        (candidate, candidateTitle, null, null),
      ]) {
        db.works.upsert(
          WorkRecord(
            id: id,
            title: title,
            year: 2024,
            tmdbMediaType: TmdbMediaType.tv,
            matchedSeason: order,
            metadataLocked: true,
            scrapeStatus: ScrapeStatus.matched,
            seriesId: order == null ? null : group,
            seriesOrder: order,
            seriesLabel: label,
          ),
        );
      }
      db.episodes.upsert(
        const EpisodeRecord(
          id: EpisodeId.trusted('native-series-episode'),
          workId: first,
          seasonNumber: 1,
          episodeNumber: 1,
          title: '序章',
          category: EpisodeCategory.main,
        ),
      );
      DetailDisplayPreferencesStore(
        boot.scopedPrefs,
      ).setShowMainHeroBackdrop(false);
      saveAppearancePrefs(
        boot.scopedPrefs,
        const HostAppearanceState(themeMode: ThemeMode.light),
      );
      // 常规视觉验收保留系统原始字体设置。
      final nativeFontScale = tester.platformDispatcher.textScaleFactor;
      final nativeScaler = MediaQueryData.fromView(tester.view).textScaler;
      evidence['system_font_scale'] = nativeFontScale;
      await tester.pumpWidget(
        RepaintBoundary(
          key: _boundary,
          child: KonataBootstrapApp(
            bootstrap: boot,
            platformLabel: 'Windows',
            windowHost: WindowsWindowHost(),
          ),
        ),
      );
      await resize('minimum_window', minimum);
      final shell = find.byType(KonataAdaptiveShell);
      await until(() => shell.evaluate().length == 1, '主界面未就绪');
      final providers = ProviderScope.containerOf(tester.element(shell));
      unawaited(
        providers
            .read(appNavigatorProvider)
            .openWorkDetail(first, initialTabId: 'episodes'),
      );
      await until(
        () =>
            page.evaluate().length == 1 &&
            gear.evaluate().length == 1 &&
            play.evaluate().length == 1 &&
            series.evaluate().length == 1,
        '详情及操作控件未就绪',
      );
      await frames();
      final scaler = MediaQuery.textScalerOf(tester.element(page));
      for (final size in [10.0, 14.0, 26.0]) {
        expect(scaler.scale(size), closeTo(nativeScaler.scale(size), .01));
      }
      expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
      final playVisual = find.descendant(
        of: play,
        matching: find.byType(AnimatedContainer),
      );
      final seriesVisual = find.descendant(
        of: series,
        matching: find.byType(KonataGlassPanel),
      );
      expect(
        tester.getSize(playVisual).height,
        closeTo(tester.getSize(seriesVisual).height, .1),
      );
      final p = tester.getRect(playVisual);
      final s = tester.getRect(seriesVisual);
      if (p.top < s.bottom && s.top < p.bottom) {
        expect(p.center.dy, closeTo(s.center.dy, .1));
      }
      expect(p.overlaps(s), isFalse);
      evidence['action_geometry'] = {
        'play': rectData(p),
        'series': rectData(s),
      };
      await tap(gear);
      await until(
        () => menuLabel(labels.first).evaluate().length == 1,
        '管理菜单未打开',
      );
      await capture('minimum-menu-start');
      final measuredLabels = <String, Object?>{};
      for (final label in labels) {
        final item = menuLabel(label);
        await reach(item);
        fullText(item, label);
        final row = find.ancestor(
          of: item,
          matching: find.byType(KonataPopoverOptionTile),
        );
        final bounds = tester.getRect(row);
        final textBounds = tester.getRect(item);
        expect(bounds.inflate(.1).contains(textBounds.topLeft), isTrue);
        expect(bounds.inflate(.1).contains(textBounds.bottomRight), isTrue);
        measuredLabels[label] = rectData(textBounds);
      }
      evidence['menu_labels'] = measuredLabels;
      await capture('minimum-menu-end');
      await tap(menuLabel('管理系列编组'));
      await until(() => dialog.evaluate().length == 1, '系列管理未打开');
      await showMember(longTitle);
      final titleBounds = tester.getRect(member(longTitle));
      await capture('minimum-series-title');
      final field = fieldOf(longTitle);
      await reach(field);
      await tester.enterText(field, '纪念篇');
      FocusManager.instance.primaryFocus?.unfocus();
      await frames();
      expect(
        tester.getRect(member(longTitle)).overlaps(tester.getRect(field)),
        isFalse,
      );
      evidence['minimum_member'] = {
        'title': rectData(titleBounds),
        'label': rectData(tester.getRect(field)),
        'title_truncated': false,
      };
      await reach(action(longTitle, '下移'));
      await capture('minimum-series-controls');
      await tap(action(longTitle, '下移'));
      await showMember(secondTitle);
      final firstCard = find
          .descendant(of: dialog, matching: find.byType(KonataSurfaceCard))
          .first;
      expect(
        find.descendant(of: firstCard, matching: member(secondTitle)),
        findsOneWidget,
      );
      await showMember(longTitle);
      expect(
        tester.widget<EditableText>(fieldOf(longTitle)).controller.text,
        '纪念篇',
      );

      // 真实窗口扩展时保留同一弹窗、成员排序与尚未保存的文本。
      final dialogState = tester.state(dialog);
      await resize('wide_window', const Size(1280, 800));
      expect(tester.state(dialog), same(dialogState));
      await showMember(longTitle);
      expect(
        tester.widget<EditableText>(fieldOf(longTitle)).controller.text,
        '纪念篇',
      );
      await capture('wide-series-reordered');
      final search = find.descendant(
        of: find.descendant(
          of: dialog,
          matching: find.byWidgetPredicate(
            (w) =>
                w is KonataSoftTextField &&
                (w.hintText?.startsWith('输入库内其他') ?? false),
          ),
        ),
        matching: find.byType(EditableText),
      );
      await until(() => search.evaluate().length == 1, '库内作品搜索未就绪');
      await reach(search);
      await tester.enterText(search, '外传');
      await frames();
      await tap(
        find.descendant(of: dialog, matching: find.text(candidateTitle)),
      );
      await until(
        () =>
            find
                .descendant(
                  of: dialog,
                  matching: find.text('系列内成员顺序与分季标签（3 部）'),
                )
                .evaluate()
                .length ==
            1,
        '关联作品未加入',
      );
      await tap(find.descendant(of: dialog, matching: find.text('保存系列编组')));
      await until(() => dialog.evaluate().isEmpty, '系列编组未保存');
      final savedFirst = db.works.findById(first)!;
      final savedSecond = db.works.findById(second)!;
      final savedCandidate = db.works.findById(candidate)!;
      expect(savedFirst.seriesId, group);
      expect(savedFirst.seriesOrder, 2);
      expect(savedFirst.seriesLabel, '纪念篇');
      expect(savedSecond.seriesId, group);
      expect(savedSecond.seriesOrder, 1);
      expect(savedCandidate.seriesId, group);
      expect(savedCandidate.seriesOrder, 3);
      expect(
        savedFirst.seriesLocked &&
            savedSecond.seriesLocked &&
            savedCandidate.seriesLocked,
        isTrue,
      );
      await openManage();
      await showMember(longTitle);
      expect(
        tester.widget<EditableText>(fieldOf(longTitle)).controller.text,
        '纪念篇',
      );
      await capture('wide-series-reopened');
      await tap(find.descendant(of: dialog, matching: find.text('取消')));
      await until(() => dialog.evaluate().isEmpty, '取消未关闭弹窗');
      expect(page, findsOneWidget);
      expect(tester.takeException(), isNull);
      evidence['saved_series'] = {
        'first_order': 2,
        'second_order': 1,
        'candidate_order': 3,
        'first_label': '纪念篇',
        'all_locked': true,
      };
      evidence['dialog_state_retained'] = true;
      // 复用真实详情管理夹具验证选择器，而非建立另一个宿主和数据库。
      await resize('selector_minimum_window', minimum);
      await tap(series);
      final selector = find.byKey(const Key('series_selector_glass_dialog'));
      await until(() => selector.evaluate().length == 1, '系列选择器未出现');
      final longCard = find.byKey(
        ValueKey('series_member_item_${first.value}'),
      );
      final otherCard = find.byKey(
        ValueKey('series_member_item_${second.value}'),
      );
      final selectorTitle = find.descendant(
        of: longCard,
        matching: find.text(longTitle),
      );
      final editor = find.descendant(
        of: find.byKey(const Key('series_selector_search_field')),
        matching: find.byType(EditableText),
      );
      await reach(longCard);
      fullText(selectorTitle, longTitle);
      expect(
        tester.widget<Text>(selectorTitle).style!.fontSize!,
        closeTo(KonataTypography.of(tester.element(selectorTitle)).body, .01),
      );
      await capture('minimum-series-selector');
      await tester.enterText(editor, '记忆之城');
      FocusManager.instance.primaryFocus?.unfocus();
      await frames();
      final searchController = tester.widget<EditableText>(editor).controller;
      await resize('selector_wide_window', const Size(1280, 800));
      expect(
        tester.widget<EditableText>(editor).controller,
        same(searchController),
      );
      expect(searchController.text, '记忆之城');
      await reach(longCard);
      fullText(selectorTitle, longTitle);
      final firstBounds = tester.getRect(longCard);
      final secondBounds = tester.getRect(otherCard);
      expect(firstBounds.top, closeTo(secondBounds.top, 1));
      expect(firstBounds.overlaps(secondBounds), isFalse);
      await capture('wide-series-selector');
      await tap(otherCard);
      await until(
        () =>
            selector.evaluate().isEmpty &&
            find
                .descendant(of: page, matching: find.text(secondTitle))
                .evaluate()
                .isNotEmpty,
        '真实系列作品未切换',
      );
      expect(tester.takeException(), isNull);
      evidence['selector_title_complete'] = true;
      evidence['selector_query_retained'] = true;
      evidence['selector_switched_work'] = true;
      expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
      evidence['native_window_resize'] = true;
      await File(
        '${output.path}/detail-management-evidence.json',
      ).writeAsString(jsonEncode(evidence), flush: true);
      binding.reportData = evidence;
      debugPrint('WINDOWS_DETAIL_MANAGEMENT_EVIDENCE=${jsonEncode(evidence)}');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await frames();
      await bootstrap?.dispose();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
