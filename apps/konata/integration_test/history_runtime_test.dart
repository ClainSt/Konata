import 'package:feature_history/feature_history.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/runtime_screen_probe.dart';

const _captureKey = ValueKey('native_history_capture');
const _title = '动画收藏作品长名称完整显示与响应式播放记录第一季特别篇剧场版纪念合集';
const _otherTitle = '同日另一部动画作品及播放进度';
const _androidPackage = 'com.anime.konata.android_history_audit.validation';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实宿主播放记录排版与交互', (tester) async {
    const run = String.fromEnvironment('KONATA_HISTORY_RUN');
    const outputPath = String.fromEnvironment('KONATA_HISTORY_CAPTURE');
    final probe = RuntimeScreenProbe(
      tester,
      id: 'history',
      ackId: 'history',
      marker: 'HISTORY',
      run: run,
      outputPath: outputPath,
      captureKey: _captureKey,
      androidPackage: _androidPackage,
    );
    final windows = probe.windows;
    final root = await probe.createRoot();
    KonataBootstrapContext? boot;
    final records = <Map<String, Object?>>[];

    final view = tester.view;
    try {
      final bootstrap = await probe.start(root);
      boot = bootstrap;
      final platform = bootstrap.platform;
      final db = bootstrap.databases;
      final today = DateTime.now();
      final now = DateTime(today.year, today.month, today.day, 12).millisecondsSinceEpoch;
      const work = WorkId.trusted('history-fixture-long');
      const other = WorkId.trusted('history-fixture-other');
      db.library.works.upsert(const WorkRecord(id: work, title: _title));
      db.library.works.upsert(const WorkRecord(id: other, title: _otherTitle));
      for (var i = 0; i < 4; i++) {
        db.userState.playbackRecords.upsert(
          PlaybackRecordEntity(
            id: 'history-fixture-$i',
            workId: i < 3 ? work : other,
            episodeId: EpisodeId.trusted('history-ep-$i'),
            variantId: VariantId.trusted('history-variant-$i'),
            episodeNumber: i + 1,
            episodeTitle: '第${i + 1}话 真实宿主记录长名称',
            playedAtMs: now - i * 60000,
            positionSeconds: 180 + i * 120,
            durationSeconds: 1440,
          ),
        );
      }
      saveAppearancePrefs(bootstrap.scopedPrefs, const HostAppearanceState(themeMode: ThemeMode.dark));
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: KonataBootstrapApp(
            bootstrap: bootstrap,
            platformLabel: platform.name,
            windowHost: windows ? WindowsWindowHost() : null,
          ),
        ),
      );
      final navPrefix = windows ? 'desktop_nav_' : 'capsule_nav_';
      final page = find.byType(PlaybackHistoryPage);
      final title = find.text(_title);
      final otherTitle = find.text(_otherTitle);
      final heading = find.descendant(of: find.byType(AdaptiveActionHeader), matching: find.text('播放记录'));
      final cards = find.byType(HistoryWorkTimelineCard);
      final episodes = find.byType(HistoryExpandedEpisodeRow);
      await probe.tap(find.byKey(ValueKey('${navPrefix}history')));
      await probe.until(() => page.evaluate().length == 1 && title.evaluate().length == 1, '真实播放记录未出现');
      final providers = ProviderScope.containerOf(tester.element(page));
      final controller = providers.read(historyControllerProvider);
      expect(controller.totalCount, 4);
      if (!windows) debugPrint('HISTORY_READY=$run');
      await probe.tap(title);
      expect(controller.expandedGroupKeys.length, 1);
      final expanded = Set<String>.of(controller.expandedGroupKeys);
      final nativeFontScale = tester.platformDispatcher.textScaleFactor;
      final nativeScaler = MediaQueryData.fromView(view).textScaler;
      const normal = KonataPlaybackTokens.desktopNormalWindowMinSize;
      const wide = Size(1280, 800);

      Future<void> inspect(String stage, ThemeMode theme, Size? requested) async {
        providers.read(settingsControllerProvider).setThemeMode(theme);
        if (requested != null) {
          await probe.resize(requested, stage);
        }
        await probe.frames();
        await tester.ensureVisible(title);
        await probe.frames();
        expect(controller.expandedGroupKeys, expanded);
        expect(cards, findsNWidgets(2));
        expect(episodes, findsWidgets);
        expect(tester.element(page).palette.isDark, theme == ThemeMode.dark);
        final scaler = MediaQuery.textScalerOf(tester.element(page));
        for (final size in [10.0, 14.0, 26.0]) {
          expect(scaler.scale(size), closeTo(nativeScaler.scale(size), .01));
        }
        expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
        probe.assertFullText(title, _title);
        probe.assertFullText(otherTitle, _otherTitle);
        expect(tester.takeException(), isNull, reason: stage);
        final first = tester.getRect(cards.first);
        final second = tester.getRect(cards.last);
        expect(first.overlaps(second), isFalse);
        final header = tester.getRect(find.byType(AdaptiveActionHeader));
        expect(first.top, greaterThanOrEqualTo(header.bottom));
        await probe.capture(stage);
        records.add({
          'stage': stage,
          'font_scale': nativeFontScale,
          ...probe.dimensions,
          'page_title_font_size': tester.widget<Text>(heading.first).style?.fontSize,
          'work_title_font_size': tester.widget<Text>(title).style?.fontSize,
          'card': probe.geometry(cards.first),
          'two_columns': (first.top - second.top).abs() < 2,
          'expanded_count': controller.expandedGroupKeys.length,
          if (requested != null) 'requested_outer_width': requested.width,
          if (requested != null) 'requested_outer_height': requested.height,
        });
      }

      await inspect('dark', ThemeMode.dark, windows ? normal : null);
      if (windows) {
        await inspect('wide-dark', ThemeMode.dark, wide);
        await inspect('wide-light', ThemeMode.light, wide);
      }
      await inspect('light', ThemeMode.light, windows ? normal : null);
      final headerMark = find.descendant(
        of: find.byType(AdaptiveActionHeader),
        matching: find.byIcon(Icons.done_all_rounded),
      );
      await probe.tap(headerMark);
      expect(controller.isSelectionMode, isTrue);
      await probe.tap(find.text('全选当前'));
      expect(controller.selectedRecordIds.length, 4);
      expect(tester.takeException(), isNull);
      await probe.capture('selection');
      await probe.tap(find.text('标为已完播 (4)'));
      await probe.until(() => !controller.isSelectionMode, '批量标记未退出');
      final stored = db.userState.playbackRecords.listAllWithTombstones();
      expect(stored.length, 4);
      expect(stored.every((record) => record.isCompleted && !record.isDeleted), isTrue);
      await probe.frames();
      expect(tester.takeException(), isNull);
      await probe.capture('completed');
      final result = {
        'run': run,
        'platform': platform.name,
        'fixture': '隔离持久化数据库的合成播放记录，不启动真实解码',
        'capture_kind': windows ? 'native-window-flutter-client' : 'physical-display',
        'font_scale_is_local_override': false,
        'system_font_scale': nativeFontScale,
        'full_titles': true,
        'expanded_state_preserved': true,
        'selection_completed': true,
        'persisted_count': stored.length,
        'cases': records,
      };
      await probe.report(binding, result);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await probe.frames();
      await boot?.dispose();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
