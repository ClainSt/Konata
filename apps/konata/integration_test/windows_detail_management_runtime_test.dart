import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/gestures.dart'
    show kSecondaryMouseButton, PointerDeviceKind;
import 'package:flutter/rendering.dart'
    show
        MatrixUtils,
        RenderAbstractViewport,
        RenderObject,
        RenderParagraph,
        RenderRepaintBoundary;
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

    ({RenderParagraph paragraph, Rect glyphs, Rect clip}) mappingPaint(
      Finder finder,
    ) {
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      final text = paragraph.text.toPlainText();
      fullText(finder, text);
      final viewport = RenderAbstractViewport.of(paragraph);
      Rect global(RenderObject object, Rect local) =>
          MatrixUtils.transformRect(object.getTransformTo(null), local);
      var clip = (Offset.zero & viewSize()).intersect(
        global(viewport, viewport.paintBounds),
      );
      RenderObject child = paragraph;
      while (child.parent != null) {
        final parent = child.parent!;
        final parentClip = parent.describeApproximatePaintClip(child);
        if (parentClip != null) {
          clip = clip.intersect(global(parent, parentClip));
        }
        child = parent;
      }
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: text.length),
      );
      final bounds = boxes
          .map((box) => box.toRect())
          .reduce((a, b) => a.expandToInclude(b));
      return (
        paragraph: paragraph,
        glyphs: global(paragraph, bounds),
        clip: clip,
      );
    }

    bool mappingTextVisible(Finder finder) {
      if (finder.evaluate().length != 1) return false;
      final paint = mappingPaint(finder);
      return !paint.glyphs.isEmpty &&
          paint.clip.intersect(paint.glyphs) == paint.glyphs;
    }

    Future<void> capture(
      String name, {
      Map<String, Finder> mappingText = const {},
    }) async {
      await frames();
      final paints = {
        for (final entry in mappingText.entries)
          entry.key: mappingPaint(entry.value),
      };
      for (final paint in paints.values) {
        final text = paint.paragraph.text.toPlainText();
        final style = paint.paragraph.text.style!;
        expect(style.fontFamily, KonataTheme.uiFontFamily, reason: text);
        expect(
          style.decoration?.contains(TextDecoration.underline) ?? false,
          isFalse,
          reason: text,
        );
        expect(paint.glyphs.isEmpty, isFalse, reason: text);
        expect(
          paint.clip.intersect(paint.glyphs),
          paint.glyphs,
          reason: '浮层实际裁剪未完整显示：$text',
        );
      }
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
        if (paints.isNotEmpty) {
          final scale = tester.view.devicePixelRatio;
          final pixels = (await image.toByteData(
            format: ImageByteFormat.rawRgba,
          ))!;
          final observed = <String, Object?>{};
          for (final MapEntry(key: role, value: paint) in paints.entries) {
            final r = paint.glyphs;
            final x0 = (r.left * scale).floor().clamp(0, image.width).toInt();
            final y0 = (r.top * scale).floor().clamp(0, image.height).toInt();
            final x1 = (r.right * scale).ceil().clamp(0, image.width).toInt();
            final y1 = (r.bottom * scale).ceil().clamp(0, image.height).toInt();
            expect(x1, greaterThan(x0));
            expect(y1, greaterThan(y0));
            final color = paint.paragraph.text.style!.color!;
            final components = [color.r, color.g, color.b];
            final backgroundX = x0 - (3 * scale).ceil();
            expect(
              backgroundX,
              greaterThanOrEqualTo((paint.clip.left * scale).ceil()),
            );
            var foreground = 0;
            var longest = 0;
            // 逐行在字形左侧取背景，与样式实际半透明前景混合后的颜色比对。
            // 延伸至字形下方两逻辑像素检查异常下划线，范围仍在实际裁剪内。
            final underlineEnd = ((r.bottom + 2) * scale)
                .ceil()
                .clamp(
                  y1,
                  (paint.clip.bottom * scale).ceil().clamp(y1, image.height),
                )
                .toInt();
            for (var y = y0; y < underlineEnd; y++) {
              var run = 0;
              final bgStart = 4 * (y * image.width + backgroundX);
              final bg = [
                for (var c = 0; c < 3; c++) pixels.getUint8(bgStart + c),
              ];
              for (var x = x0; x < x1; x++) {
                final i = 4 * (y * image.width + x);
                final red = pixels.getUint8(i);
                final green = pixels.getUint8(i + 1);
                final blue = pixels.getUint8(i + 2);
                run = red > 220 && green > 220 && blue < 70 ? run + 1 : 0;
                if (run > longest) longest = run;
                if (y >= y1) continue;
                final actual = [red, green, blue];
                var contrast = 0;
                var resemblesInk = true;
                for (var c = 0; c < 3; c++) {
                  final expected =
                      bg[c] * (1 - color.a) + 255 * components[c] * color.a;
                  if ((actual[c] - expected).abs() > 40) resemblesInk = false;
                  final difference = (actual[c] - bg[c]).abs();
                  if (difference > contrast) contrast = difference;
                }
                if (resemblesInk && contrast >= 40) foreground++;
              }
            }
            final text = paint.paragraph.text.toPlainText();
            final area = (x1 - x0) * (y1 - y0);
            expect(
              foreground,
              greaterThan(area * .025),
              reason: '画面缺少可见文字前景：$text',
            );
            expect(longest, lessThan(8 * scale), reason: '字形行出现连续亮黄色水平线：$text');
            observed[role] = {
              'text': text,
              'glyphs': rectData(r),
              'viewport_clip': rectData(paint.clip),
              'foreground_pixels': foreground,
              'sample_pixels': area,
              'max_yellow_run_px': longest,
            };
          }
          evidence['${name}_visible_text'] = observed;
        }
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
      const mappingSource = SourceId.trusted('native-mapping-source');
      const mappingEpisode = EpisodeId.trusted('native-mapping-episode');
      const mappingVariant = VariantId.trusted('native-mapping-variant');
      db.mediaSources.upsert(
        MediaSourceRecord(
          id: mappingSource,
          kind: MediaSourceKind.local,
          label: '隔离映射夹具',
          location: '${root.path}/mapping-fixture',
        ),
      );
      db.episodes.upsert(
        const EpisodeRecord(
          id: mappingEpisode,
          workId: second,
          seasonNumber: 2,
          episodeNumber: 1,
          title: '映射序章',
          category: EpisodeCategory.main,
        ),
      );
      const siblingEpisode = EpisodeId.trusted('native-mapping-sibling');
      const otherEpisode = EpisodeId.trusted('native-series-episode');
      const siblingVariant = VariantId.trusted(
        'native-mapping-sibling-variant',
      );
      const otherVariant = VariantId.trusted('native-mapping-other-variant');
      db.episodes.upsert(
        const EpisodeRecord(
          id: siblingEpisode,
          workId: second,
          seasonNumber: 2,
          episodeNumber: 3,
          title: '同作品对照集',
          category: EpisodeCategory.main,
        ),
      );
      for (final (id, work, episode, file) in [
        (mappingVariant, second, mappingEpisode, 'S02E01.mkv'),
        (siblingVariant, second, siblingEpisode, 'S02E03.mkv'),
        (otherVariant, first, otherEpisode, 'S01E01.mkv'),
      ]) {
        db.mediaVariants.upsert(
          MediaVariantRecord(
            id: id,
            workId: work,
            episodeId: episode,
            sourceId: mappingSource,
            relativePath: file,
            fileName: file,
            fileSize: 0,
          ),
        );
      }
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
      // 从刚切换的实际作品分集菜单进入映射，不直接构造弹窗或浮层。
      final panel = find.byType(FileMappingPanel);
      final heading = find.text('TMDB 正片分集');
      const firstLabel = '正片 · 第 01 集 · 映射序章';
      final firstOption = find.text(firstLabel);
      final option = find.text('正片 · 第 02 集');
      final slot = find.descendant(
        of: panel,
        matching: find.byWidgetPredicate(
          (w) =>
              w is EpisodeSlotPickerButton &&
              w.row.variant.id == mappingVariant.value,
        ),
      );
      Future<void> openMapping(EpisodeId id) async {
        final card = find.byKey(ValueKey('episode_card_${id.value}'));
        if (card.evaluate().isEmpty) {
          await tap(find.byKey(const ValueKey('detail_tab_episodes')));
        }
        await reach(card);
        await tester.tapAt(
          tester.getCenter(card),
          buttons: kSecondaryMouseButton,
          kind: PointerDeviceKind.mouse,
        );
        final adjust = find.byKey(
          const ValueKey('episode_menu_adjust_mapping'),
        );
        await until(() => adjust.evaluate().length == 1, '分集右键菜单未出现调整季集号操作');
        await tap(adjust);
        await until(() => panel.evaluate().length == 1, '文件映射面板未出现');
        expect(tester.widget<FileMappingPanel>(panel).selectedVariantIds, {
          mappingVariant.value,
        });
        expect(slot, findsOneWidget);
      }

      for (final (sizeName, size) in [
        ('minimum', minimum),
        ('wide', const Size(1280, 800)),
      ]) {
        await resize('mapping_${sizeName}_window', size);
        await openMapping(mappingEpisode);
        await tap(slot);
        await until(() => heading.evaluate().length == 1, '映射分组未出现');
        await tester.ensureVisible(heading);
        await frames();
        final prefix = '$sizeName-episode-slot';
        final textItems = {
          'heading': heading,
          'first_option': firstOption,
          'picked_option': option,
        };
        if (textItems.values.every(mappingTextVisible)) {
          await capture(prefix, mappingText: textItems);
        } else {
          // 小窗放不下多个文字行时分别取证，不在裁掉标题后继续声称标题可见。
          await capture(prefix, mappingText: {'heading': heading});
          for (final role in ['first_option', 'picked_option']) {
            final item = textItems[role]!;
            await reach(item);
            await capture('$prefix-$role', mappingText: {role: item});
          }
        }
        await tap(option);
        await until(() => heading.evaluate().isEmpty, '点选映射槽后浮层未关闭');
        final row = tester.widget<EpisodeSlotPickerButton>(slot).row;
        expect(row.variant.id, mappingVariant.value);
        expect(
          (row.seasonNumber, row.episodeNumber, row.isModified),
          (2, 2, true),
        );
        final save = sizeName == 'wide';
        await tap(find.text(save ? '保存并锁定变更' : '取消'));
        await until(() => panel.evaluate().isEmpty, '文件映射面板仍存在');
        final stored = db.mediaVariants.findById(mappingVariant)!;
        expect(stored.mappingLocked, save);
        expect(stored.workId, second);
        final mapped = db.episodes.findById(stored.episodeId!)!;
        expect(
          (mapped.workId, mapped.seasonNumber, mapped.episodeNumber),
          (second, 2, save ? 2 : 1),
        );
        if (save) {
          await openMapping(mapped.id);
          final reopened = tester.widget<EpisodeSlotPickerButton>(slot).row;
          expect(
            (
              reopened.seasonNumber,
              reopened.episodeNumber,
              reopened.isModified,
            ),
            (2, 2, false),
          );
          await reach(slot);
          await capture('wide-episode-slot-saved');
          await tap(find.text('取消'));
          await until(() => panel.evaluate().isEmpty, '重开核验后文件映射面板未关闭');
        } else {
          expect(stored.episodeId, mappingEpisode);
        }
        for (final (id, work, episode, season, number) in [
          (siblingVariant, second, siblingEpisode, 2, 3),
          (otherVariant, first, otherEpisode, 1, 1),
        ]) {
          final unchanged = db.mediaVariants.findById(id)!;
          expect(
            (unchanged.workId, unchanged.episodeId, unchanged.mappingLocked),
            (work, episode, false),
          );
          final retained = db.episodes.findById(episode)!;
          expect(
            (retained.workId, retained.seasonNumber, retained.episodeNumber),
            (work, season, number),
          );
        }
        evidence[prefix] = {
          'selected_variant': row.variant.id,
          'draft_season': row.seasonNumber,
          'draft_episode': row.episodeNumber,
          'saved_and_reopened': save,
          'stored_episode_id': mapped.id.value,
          'stored_season': mapped.seasonNumber,
          'stored_episode': mapped.episodeNumber,
          'unchanged_variant_ids': [siblingVariant.value, otherVariant.value],
        };
      }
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
