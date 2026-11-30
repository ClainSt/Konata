import 'dart:async';
import 'dart:io';

import 'package:feature_detail/feature_detail.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

/// 三端视觉对照只使用同一组独立合成资源，不涉及真实媒体库。
const detailParityFiles = [
  'poster-0.png',
  'hero.png',
  'still.png',
  'media/Glass Sky/01 - Window of Glass.avi',
  'media/Glass Sky/CD/01 - Blue Hour.wav',
  'media/Glass Sky/CD/cover.png',
  'media/Glass Sky/Scan/01.png',
];

/// 在独立合成素材中加入实际存在的分轨清单，确保只隐藏展示，不删除索引。
const _cuePath = 'media/Glass Sky/CD/Hidden Index.CUE';
const _cueContents =
    'FILE "01 - Blue Hour.wav" WAVE\n'
    '  TRACK 01 AUDIO\n    TITLE "Blue Hour"\n    INDEX 01 00:00:00\n';

/// 手机通过受限回环下载同一份夹具，随后完全按本地只读源运行。
Future<void> fetchDetailParityFixture(
  HttpClient http,
  String captureUrl,
  Directory destination,
) async {
  for (final path in detailParityFiles) {
    final uri = Uri.parse(
      captureUrl,
    ).replace(pathSegments: ['media', ...path.split('/')]);
    final response = await (await http.getUrl(uri)).close();
    expect(response.statusCode, 200, reason: '缺少对照素材 $path');
    final file = File('${destination.path}/$path');
    await file.parent.create(recursive: true);
    await response.pipe(file.openWrite());
    expect(file.lengthSync(), greaterThan(0));
  }
  // 仅写入本次新建的合成素材目录，不触碰真实媒体或已有素材。
  final cue = File('${destination.path}/$_cuePath');
  expect(cue.existsSync(), isFalse);
  await cue.writeAsString(_cueContents, flush: true);
}

/// 使用生产宿主、真实详情路由和设置控制器建立可比较的截图基线。
Future<Map<String, Object?>> auditDetailVisualParity({
  required WidgetTester tester,
  required KonataBootstrapContext bootstrap,
  required ProviderContainer container,
  required Directory fixture,
  required Future<void> Function(String) capture,
  bool? scanContrastWideStage,
}) async {
  const workId = WorkId.trusted('visual-parity-work');
  const sourceId = SourceId.trusted('visual-parity-source');
  const episodeId = EpisodeId.trusted('visual-parity-episode');
  const title = '玻璃之空 · Glass Sky';
  final db = bootstrap.databases.library;
  final before = {
    for (final path in [...detailParityFiles, _cuePath])
      path: (
        File('${fixture.path}/$path').lengthSync(),
        File('${fixture.path}/$path').lastModifiedSync(),
      ),
  };
  db.mediaSources.upsert(
    MediaSourceRecord(
      id: sourceId,
      kind: MediaSourceKind.local,
      label: '独立合成动画库',
      location: '${fixture.path}/media',
    ),
  );
  db.works.upsert(
    WorkRecord(
      id: workId,
      title: title,
      originalTitle: 'ガラスの空',
      year: 2024,
      overview:
          '风从玻璃之城吹向海岸。起航之前，主角们共同修复一台记录旧日记忆的放映机。'
          '同一素材用于三端明暗主题及文字排版对照。',
      posterRef: LocalCustomArtworkRef(
        localPath: '${fixture.path}/poster-0.png',
      ),
      portraitBackdropRef: LocalCustomArtworkRef(
        localPath: '${fixture.path}/poster-0.png',
      ),
      backdropRef: LocalCustomArtworkRef(localPath: '${fixture.path}/hero.png'),
      tmdbMediaType: TmdbMediaType.tv,
      matchedSeason: 1,
      bangumiScore: 7.8,
      scrapeStatus: ScrapeStatus.matched,
      metadataLocked: true,
    ),
  );
  db.episodes.upsert(
    EpisodeRecord(
      id: episodeId,
      workId: workId,
      seasonNumber: 1,
      episodeNumber: 1,
      category: EpisodeCategory.main,
      title: '玻璃之窗',
      stillPath: '${fixture.path}/still.png',
    ),
  );
  for (final (id, episode, path, kind) in [
    (
      'visual-parity-video',
      episodeId,
      'Glass Sky/01 - Window of Glass.avi',
      AssetKind.video,
    ),
    (
      'visual-parity-cd',
      null,
      'Glass Sky/CD/01 - Blue Hour.wav',
      AssetKind.cdAlbum,
    ),
    (
      'visual-parity-cue',
      null,
      'Glass Sky/CD/Hidden Index.CUE',
      AssetKind.cdAlbum,
    ),
    (
      'visual-parity-scan',
      null,
      'Glass Sky/Scan/01.png',
      AssetKind.scanGallery,
    ),
  ]) {
    final file = File('${fixture.path}/media/$path');
    db.mediaVariants.upsert(
      MediaVariantRecord(
        id: VariantId.trusted(id),
        workId: workId,
        episodeId: episode,
        sourceId: sourceId,
        relativePath: path,
        fileName: file.uri.pathSegments.last,
        fileSize: file.lengthSync(),
        assetKind: kind,
      ),
    );
  }
  final coverBytes = await File(
    '${fixture.path}/media/Glass Sky/CD/cover.png',
  ).readAsBytes();
  bool hasActualCover(Finder card) {
    if (card.evaluate().length != 1) return false;
    final images = tester.widgetList<Image>(
      find.descendant(of: card, matching: find.byType(Image)),
    );
    final decoded = tester.widgetList<RawImage>(
      find.descendant(of: card, matching: find.byType(RawImage)),
    );
    return images.any((image) {
          final provider = image.image;
          return provider is MemoryImage &&
              listEquals(provider.bytes, coverBytes);
        }) &&
        decoded.any((raw) => raw.image != null);
  }

  final nav = container.read(appNavigatorProvider);
  final settings = container.read(settingsControllerProvider);
  final previous = settings.themeMode;
  final page = find.byType(WorkDetailPage);
  final capsule = find.byKey(const Key('detail_category_capsule'));
  final expanded = find.byKey(const Key('detail_drawer_expanded_body'));
  final evidence = <String, Object?>{};
  Future<void> until(bool Function() condition, String reason) async {
    final watch = Stopwatch()..start();
    while (!condition() && watch.elapsed < const Duration(seconds: 20)) {
      await tester.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(condition(), isTrue, reason: reason);
  }

  Future<void> tap(Finder finder) async {
    await until(() => finder.evaluate().isNotEmpty, '缺少对照控件 $finder');
    await tester.ensureVisible(finder.first);
    await until(
      () => finder.hitTestable().evaluate().isNotEmpty,
      '对照控件不可点击 $finder',
    );
    await tester.tap(finder.hitTestable().first);
    await tester.pump(const Duration(milliseconds: 350));
  }

  try {
    for (final (mode, label) in [
      (ThemeMode.dark, 'dark'),
      (ThemeMode.light, 'light'),
    ]) {
      settings.setThemeMode(mode);
      await until(
        () =>
            tester.element(find.byType(KonataAdaptiveShell)).palette.isDark ==
            (mode == ThemeMode.dark),
        '宿主主题未切换',
      );
      if (scanContrastWideStage != null) {
        final expectedDark = scanContrastWideStage || mode == ThemeMode.dark;
        unawaited(nav.openWorkDetail(workId));
        await until(
          () => page.evaluate().isNotEmpty && capsule.evaluate().isNotEmpty,
          '对照详情未加载',
        );
        await tap(find.byKey(const ValueKey('detail_tab_scan_viewer')));
        final tile = find.byKey(
          const ValueKey('scan_inline_tile_visual-parity-scan'),
        );
        await until(
          () => expanded.evaluate().isNotEmpty && tile.evaluate().length == 1,
          '扫图轨道未展开',
        );
        await tester.ensureVisible(tile);
        final drawer = tester.widget<DetailBottomDrawer>(
          find.byType(DetailBottomDrawer),
        );
        expect(drawer.onDarkBackdrop, expectedDark);
        expect(
          tester.widget<ScanThumbnailCard>(tile).onDarkBackdrop,
          expectedDark,
        );
        final palette = tester.element(tile).palette;
        final captions = tester
            .widgetList<EllipsisTextWithTooltip>(
              find.descendant(
                of: tile,
                matching: find.byType(EllipsisTextWithTooltip),
              ),
            )
            .toList();
        expect(captions, hasLength(2));
        expect(
          captions[0].style.color,
          expectedDark
              ? KonataTheme.overlayWhiteTextStrong
              : palette.textPrimary,
        );
        expect(
          captions[1].style.color,
          expectedDark
              ? KonataTheme.overlayWhiteTextSub
              : palette.textSecondary,
        );
        final thumbnails = find.descendant(
          of: tile,
          matching: find.byType(RawImage),
        );
        await until(
          () => tester
              .widgetList<RawImage>(thumbnails)
              .any((image) => image.image != null),
          '扫图真实缩略图尚未解码',
        );
        evidence['${label}_scan_dark_backdrop'] = expectedDark;
        evidence['${label}_scan_title_color'] = captions[0].style.color!
            .toARGB32()
            .toRadixString(16);
        evidence['${label}_scan_size_color'] = captions[1].style.color!
            .toARGB32()
            .toRadixString(16);
        await capture('scan-contrast-$label');
        expect(tester.takeException(), isNull);
        await nav.pop();
        await until(() => page.evaluate().isEmpty, '对照详情未退出');
        continue;
      }
      final shellFinder = find.byType(KonataAdaptiveShell);
      final mobileNav = find.byType(CapsuleNavigation);
      final isMobile = mobileNav.evaluate().isNotEmpty;
      final prefix = isMobile ? 'capsule_nav_' : 'desktop_nav_';
      final indicator = find.byKey(
        ValueKey(
          isMobile ? 'capsule_nav_selection' : 'top_nav_fluid_indicator',
        ),
      );
      final mainNavigation = <String, Object?>{};
      // 实际点击生产壳层导航，而不是用回调直接改变下标。
      for (final id in [
        'library',
        'sources',
        'history',
        'settings',
        'library',
      ]) {
        final target = find.byKey(ValueKey('$prefix$id'));
        await tap(target);
        await until(() {
          final shell = tester.widget<KonataAdaptiveShell>(shellFinder);
          return shell.navItems[shell.selectedIndex].id == id &&
              indicator.evaluate().length == 1 &&
              (tester.getCenter(indicator) - tester.getCenter(target))
                      .distance <
                  1;
        }, '主导航选中块未与当前入口对齐 $id');
        final rect = tester.getRect(target);
        if (isMobile) {
          expect(rect.shortestSide, greaterThanOrEqualTo(48));
          final capsuleWidget = tester.widget<CapsuleNavigation>(mobileNav);
          if (!capsuleWidget.vertical) {
            final logicalWidth =
                tester.view.physicalSize.width / tester.view.devicePixelRatio;
            expect(
              tester.getCenter(mobileNav).dx,
              closeTo(logicalWidth / 2, 1),
            );
          }
        }
        if (id == 'settings') {
          final marks = tester
              .widgetList<Image>(
                find.descendant(of: target, matching: find.byType(Image)),
              )
              .toList();
          expect(marks, isNotEmpty);
          for (final mark in marks) {
            expect(mark.image, isA<AssetImage>());
            expect(
              (mark.image as AssetImage).assetName,
              'assets/konata_navigation_mark.png',
            );
          }
        }
        if (!mainNavigation.containsKey(id)) {
          mainNavigation[id] = [rect.left, rect.top, rect.width, rect.height];
          await capture('navigation-$label-$id');
        }
        expect(tester.takeException(), isNull);
      }
      evidence['${label}_main_navigation'] = mainNavigation;
      evidence['${label}_navigation_layout'] = isMobile
          ? (tester.widget<CapsuleNavigation>(mobileNav).vertical
                ? 'vertical'
                : 'horizontal')
          : 'desktop';
      unawaited(nav.openWorkDetail(workId));
      await until(
        () => page.evaluate().isNotEmpty && capsule.evaluate().isNotEmpty,
        '对照详情未加载',
      );
      expect(find.text(title), findsWidgets);
      expect(expanded, findsNothing);
      final view = tester.view;
      final size = view.physicalSize / view.devicePixelRatio;
      evidence['${label}_viewport'] = [size.width, size.height];
      await capture('parity-$label-collapsed');
      for (final (tab, item) in [
        ('episodes', 'episode_card_visual-parity-episode'),
        ('cd', null),
        ('scan_viewer', 'scan_inline_tile_visual-parity-scan'),
      ]) {
        await tap(find.byKey(ValueKey('detail_tab_$tab')));
        await until(() => expanded.evaluate().isNotEmpty, '分类未展开 $tab');
        if (item != null) {
          await until(
            () => find.byKey(ValueKey(item)).evaluate().isNotEmpty,
            '对照资源未出现 $item',
          );
        }
        if (tab == 'cd') {
          final card = find.byKey(const ValueKey('cd_card_visual-parity-cd'));
          await until(() => hasActualCover(card), '真实专辑封面尚未解码显示');
          expect(find.byType(CdDrawerCard), findsOneWidget);
          expect(
            find.byKey(const ValueKey('cd_card_visual-parity-cue')),
            findsNothing,
          );
          expect(
            tester
                .widget<DetailSecondaryFilterBar>(
                  find.byType(DetailSecondaryFilterBar),
                )
                .cdCount,
            1,
          );
          await capture('parity-$label-cd');
          await tap(find.byKey(const Key('detail_drawer_view_all_button')));
          final dialog = find.byType(DetailFullListDialog);
          await until(() => dialog.evaluate().isNotEmpty, 'CD完整列表未出现');
          final fullCard = find.byKey(
            const ValueKey('full_list_cd_visual-parity-cd'),
          );
          await until(() => hasActualCover(fullCard), '完整列表实际封面未显示');
          expect(
            find.descendant(of: dialog, matching: find.byType(CdDrawerCard)),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('full_list_cd_visual-parity-cue')),
            findsNothing,
          );
          expect(
            db.mediaVariants.findById(
              const VariantId.trusted('visual-parity-cue'),
            ),
            isNotNull,
          );
          await capture('parity-$label-cd-full-list');
          evidence['${label}_cd_visible_count'] = 1;
          evidence['${label}_cue_hidden_index_preserved'] = true;
          evidence['${label}_cd_cover_actual_bytes_decoded'] = true;
          await nav.pop();
          await until(() => dialog.evaluate().isEmpty, 'CD完整列表未关闭');
        } else {
          await capture('parity-$label-$tab'.replaceAll('_', '-'));
        }
        expect(tester.takeException(), isNull);
      }
      await tap(find.byKey(const Key('detail_gear_menu_button')));
      await until(() => find.text('重新抓取数据').evaluate().isNotEmpty, '管理菜单未出现');
      await capture('parity-$label-menu');
      await nav.pop();
      await until(() => find.text('重新抓取数据').evaluate().isEmpty, '管理菜单未关闭');
      await nav.pop();
      await until(() => page.evaluate().isEmpty, '对照详情未退出');
    }
  } finally {
    settings.setThemeMode(previous);
  }
  for (final path in [...detailParityFiles, _cuePath]) {
    final file = File('${fixture.path}/$path');
    expect((file.lengthSync(), file.lastModifiedSync()), before[path]);
  }
  evidence['sourceFilesUnchanged'] = true;
  evidence['sameFixtureByteLengths'] = {
    for (final path in before.keys) path: before[path]!.$1,
  };
  return evidence;
}
