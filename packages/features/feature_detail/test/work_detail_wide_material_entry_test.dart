import 'dart:async';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart' show Work;
import 'package:feature_detail/feature_detail.dart';
import 'package:feature_detail/src/ui/wide_detail_material_provider.dart';
import 'package:feature_detail/src/ui/wide_hero_scroll_controller.dart';
import 'package:feature_detail/src/ui/work_detail_stage_layouts.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _workA = WorkId.trusted('owned-entry-a');
const _workB = WorkId.trusted('owned-entry-b');
const _pageA = ValueKey('owned-wide-entry-a');
const _pageB = ValueKey('owned-wide-entry-b');
const _asset = 'shaders/detail_owned_canvas_composition.frag';
const _hostAsset =
    'packages/feature_detail/shaders/detail_owned_canvas_composition.frag';

void main() {
  testWidgets(
    '真实宽详情入口默认不加载且退场不会接回迟到材质',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 820);
      addTearDown(tester.view.reset);
      final data = (await tester.runAsync(() async {
        final harness = await DetailTestHarness.create();
        await harness.repository.upsertWork(
          const Work(
            id: 'owned-entry-a',
            title: 'Scene A',
            backdropPath: 'https://synthetic.invalid/a-wide.jpg',
          ),
        );
        await harness.repository.upsertWork(
          const Work(
            id: 'owned-entry-b',
            title: 'Scene B',
            backdropPath: 'https://synthetic.invalid/b-wide.jpg',
          ),
        );
        final a = harness.createController(
          _workA,
          platform: KonataPlatform.windows,
          autoStartWarmupAndBackfill: false,
        );
        final b = harness.createController(
          _workB,
          platform: KonataPlatform.windows,
          autoStartWarmupAndBackfill: false,
        );
        await a.load();
        await b.load();
        return (harness, a, b, await ui.FragmentProgram.fromAsset(_asset));
      }))!;
      final (harness, a, b, program) = data;
      final navigation = GlobalKey<NavigatorState>();
      final highContrast = ValueNotifier(false);
      addTearDown(highContrast.dispose);
      final pending = Completer<ui.FragmentProgram?>();
      final loads = <String>[];

      Widget app({required bool optIn}) => ProviderScope(
        overrides: [
          featureDetailDependenciesProvider.overrideWithValue(
            harness.buildDependencies(
              platform: KonataPlatform.windows,
              autoStartWarmupAndBackfill: false,
            ),
          ),
          if (optIn) wideDetailMaterialOptInProvider.overrideWithValue(true),
          wideDetailMaterialLoaderProvider.overrideWithValue((key) {
            loads.add(key);
            return pending.future;
          }),
        ],
        child: KonataBottomClearanceScope(
          bottomClearance: 16,
          child: MaterialApp(
            navigatorKey: navigation,
            theme: KonataTheme.darkTheme(),
            builder: (context, child) => ValueListenableBuilder<bool>(
              valueListenable: highContrast,
              child: child,
              builder: (_, enabled, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(highContrast: enabled),
                child: child!,
              ),
            ),
            home: const SizedBox.shrink(),
          ),
        ),
      );

      // SQLite 提交返回不等于真实流已更新两页的偏好快照。
      Future<void> setBackdrop(
        WorkDetailController writer,
        bool enabled,
      ) async {
        final acknowledged = await tester.runAsync(() async {
          expect(a.displayPreferences.showMainHeroBackdrop, isNot(enabled));
          expect(b.displayPreferences.showMainHeroBackdrop, isNot(enabled));
          final delivered = Completer<void>();
          void onPreferenceChanged() {
            if (!delivered.isCompleted &&
                a.displayPreferences.showMainHeroBackdrop == enabled &&
                b.displayPreferences.showMainHeroBackdrop == enabled) {
              delivered.complete();
            }
          }

          a.addListener(onPreferenceChanged);
          b.addListener(onPreferenceChanged);
          try {
            await writer.setShowMainHeroBackdrop(enabled);
            expect(
              DetailDisplayPreferencesStore(
                harness.scopedPrefs,
              ).read().showMainHeroBackdrop,
              enabled,
              reason: '真实 SQLite 提交应先完成',
            );
            await delivered.future.timeout(
              const Duration(seconds: 2),
              onTimeout: () => throw StateError(
                '两页未收到真实偏好通知：目标 $enabled，'
                'A 为 ${a.displayPreferences.showMainHeroBackdrop}，'
                'B 为 ${b.displayPreferences.showMainHeroBackdrop}',
              ),
            );
            return true;
          } finally {
            a.removeListener(onPreferenceChanged);
            b.removeListener(onPreferenceChanged);
          }
        });
        expect(acknowledged, isTrue, reason: '真实偏好通知屏障未完成');
      }

      Future<void> open(
        Key key,
        WorkId id,
        WorkDetailController controller,
      ) async {
        unawaited(
          navigation.currentState!.push<void>(
            CupertinoPageRoute<void>(
              settings: RouteSettings(name: 'work_detail/${id.value}'),
              builder: (_) => Material(
                type: MaterialType.transparency,
                child: WorkDetailPage(
                  key: key,
                  workId: id,
                  controllerOverride: controller,
                  imageLoaderOverride: createStubImageLoader(),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      Finder stages(Key page) => find.descendant(
        of: find.byKey(page, skipOffstage: false),
        matching: find.byType(DetailWideOverlayStageLayout, skipOffstage: false),
        skipOffstage: false,
      );

      DetailWideOverlayStageLayout stage(Key page) =>
          tester.widget<DetailWideOverlayStageLayout>(stages(page));

      await tester.pumpWidget(app(optIn: false));
      await open(_pageA, _workA, a);
      expect(stage(_pageA).wideOwnedMaterialEnabled, isFalse);
      expect(
        stage(_pageA).heroScrollController,
        isNot(isA<WideHeroScrollController>()),
      );
      expect(stage(_pageA).wideOwnedMaterialProgram, isNull);
      expect(loads, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.physicalSize = const Size(620, 760);
      await tester.pumpWidget(app(optIn: true));
      await open(_pageA, _workA, a);
      expect(stages(_pageA), findsNothing);
      expect(loads, isEmpty);

      tester.view.physicalSize = const Size(1280, 820);
      await tester.pumpAndSettle();
      final scrollA = stage(_pageA).heroScrollController;
      expect(scrollA, isA<WideHeroScrollController>());
      expect(stage(_pageA).wideOwnedMaterialEnabled, isTrue);
      expect(stage(_pageA).wideOwnedMaterialProgram, isNull);
      expect(loads, [_hostAsset]);

      await open(_pageB, _workB, b);
      final scrollB = stage(_pageB).heroScrollController;
      expect(scrollB, isA<WideHeroScrollController>());
      expect(scrollB, isNot(same(scrollA)));
      expect(loads, [_hostAsset]);

      // 异步结果到达前撤回前景资格，旧路由也没有资格。
      highContrast.value = true;
      await tester.pumpAndSettle();
      pending.complete(program);
      await tester.pumpAndSettle();
      expect(stage(_pageA).wideOwnedMaterialProgram, isNull);
      expect(stage(_pageB).wideOwnedMaterialProgram, isNull);
      expect(stage(_pageA).heroScrollController, same(scrollA));
      expect(stage(_pageB).heroScrollController, same(scrollB));

      highContrast.value = false;
      await tester.pumpAndSettle();
      expect(stage(_pageA).wideOwnedMaterialProgram, isNull);
      expect(stage(_pageB).wideOwnedMaterialProgram, same(program));
      expect(loads, [_hostAsset]);

      // 使用真实控制器的原画偏好，不替换舞台结构或另启加载。
      await setBackdrop(b, false);
      await tester.pumpAndSettle();
      expect(stage(_pageB).wideOwnedMaterialEnabled, isTrue);
      expect(stage(_pageB).wideOwnedMaterialProgram, isNull);
      expect(stage(_pageB).heroScrollController, same(scrollB));

      navigation.currentState!.pop();
      await tester.pumpAndSettle();
      expect(stage(_pageA).wideOwnedMaterialProgram, isNull);
      await setBackdrop(a, true);
      await tester.pumpAndSettle();
      expect(stage(_pageA).wideOwnedMaterialProgram, same(program));
      expect(stage(_pageA).heroScrollController, same(scrollA));
      expect(loads, [_hostAsset]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );
}
