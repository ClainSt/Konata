import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

Future<DetailTestHarness> _prepare() async {
  await ReleaseGroups.prepare();
  final h = await DetailTestHarness.create(
    httpHandler: (method, uri) {
      if (uri.path == '/3/tv/999') {
        return KonataHttpResponse.text(
          '{"id":999,"name":"原作品","original_name":"原作品","overview":"测试简介","seasons":[{"season_number":1,"episode_count":1}]}',
        );
      }
      if (uri.path == '/3/tv/999/season/1') {
        return KonataHttpResponse.text(
          '{"season_number":1,"episodes":[{"episode_number":1,"name":"第一集"}]}',
        );
      }
      return KonataHttpResponse.text('{}', statusCode: 404);
    },
  );
  final repo = h.repository;
  await repo.upsertMediaSource(
    MediaSource(
      id: 's',
      kind: MediaSourceKind.local,
      label: '测试盘',
      location: h.tempRoot.path,
    ),
  );
  for (final id in ['old', 'dest']) {
    await repo.upsertWork(
      Work(
        id: id,
        title: id == 'old' ? '原作品' : '保留作品',
        tmdbId: 999,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        isManualLocked: id == 'dest',
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertEpisode(
      Episode(
        id: 'ep_$id',
        workId: id,
        seasonNumber: 1,
        episodeNumber: 1,
        title: '第一集',
      ),
    );
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'vid_$id',
        workId: id,
        episodeId: 'ep_$id',
        sourceId: 's',
        relativePath: '$id/01.mkv',
        fileName: '01.mkv',
        fileSize: 10,
      ),
    );
  }
  return h;
}

void main() {
  for (final partial in [true, false]) {
    for (final split in [false, true]) {
      testWidgets('从分集映射移出后按剩余文件决定详情去向 部分$partial 拆分$split', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1440, 900);
        addTearDown(tester.view.reset);
        final (h, ctrl) = (await tester.runAsync(() async {
          final h = await _prepare();
          if (partial) {
            await h.repository.upsertEpisode(
              const Episode(
                id: 'ep2',
                workId: 'old',
                seasonNumber: 1,
                episodeNumber: 2,
                title: '第二集',
              ),
            );
            await h.repository.upsertMediaVariant(
              const MediaVariant(
                id: 'v2',
                workId: 'old',
                episodeId: 'ep2',
                sourceId: 's',
                relativePath: 'old/02.mkv',
                fileName: '02.mkv',
                fileSize: 10,
              ),
            );
          }
          final ctrl = h.createController(const WorkId.trusted('old'));
          await ctrl.load();
          return (h, ctrl);
        }))!;
        await tester.pumpWidget(
          wrapDetailTestApp(
            materialHost: true,
            dependencies: h.buildDependencies(platform: KonataPlatform.windows),
            child: Material(
              type: MaterialType.transparency,
              child: WorkDetailPage(
                workId: const WorkId.trusted('old'),
                controllerOverride: ctrl,
                imageLoaderOverride: createStubImageLoader(),
              ),
            ),
          ),
        );
        Future<void> tap(String label) async {
          final target = find.text(label);
          expect(target, findsOneWidget);
          await tester.ensureVisible(target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
        await tester.pumpAndSettle();
        await tap('手动编辑信息');
        await tap(partial ? '分集映射 (2)' : '分集映射 (1)');
        await tap('全选可见');
        if (partial) {
          await tester.enterText(find.byType(EditableText).first, '01.mkv');
          await tester.pumpAndSettle();
        }
        await tap(split ? '拆为独立作品' : '移至已有作品');
        if (split) {
          final field = find
              .descendant(
                of: find.byType(ManualMatchDialog),
                matching: find.byType(EditableText),
              )
              .last;
          await tester.enterText(field, '999');
          await tester.pumpAndSettle();
          await tester.tap(find.text('直绑 ID'));
        } else {
          await tap('保留作品');
          await tester.tap(find.text('确认并入目标作品'));
        }
        for (var n = 0; n < 24; n++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }
        expect(tester.takeException(), isNull);
        expect(find.byType(WorkManualEditDialog), findsNothing);
        final moved = (await h.repository.findVariantById('vid_old'))!;
        expect(moved.workId, isNot('old'));
        if (!split) expect(moved.workId, 'dest');
        if (partial) {
          expect((await h.repository.getVariantsByWork('old')).single.id, 'v2');
          expect(find.text('原作品'), findsWidgets);
        } else {
          expect(await h.repository.findWorkById('old'), isNull);
          expect(
            find.text((await h.repository.findWorkById(moved.workId))!.title),
            findsWidgets,
          );
        }
        expect(h.navigator.workDetailCalls.map((e) => e.workId.value), [
          if (partial && split) moved.workId,
        ]);
        expect(h.navigator.popCount, 0);
        expect(
          find.byKey(const Key('detail_primary_play_button')),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    }
  }
  test('重新抓取后移出的作品和接收文件的作品都会通知更新', () async {
    final h = await _prepare();
    final ctrl = h.createController(const WorkId.trusted('old'));
    await ctrl.load();
    final ids = <String>{};
    final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(
      (event) => ids.add(event.workId.value),
    );
    addTearDown(sub.cancel);
    final result = await ctrl.rescrapeMetadata();
    expect(result, isA<WorkRescrapeSucceeded>());
    final success = result as WorkRescrapeSucceeded;
    expect(success.redirectedWorkId?.value, 'dest');
    expect(success.updatedWork?.id, 'dest');
    await Future<void>.delayed(Duration.zero);
    expect(ids, containsAll(['old', 'dest']));
  });

  for (final (platform, size) in [
    (KonataPlatform.windows, const Size(1440, 900)),
    (KonataPlatform.androidPhone, const Size(390, 780)),
  ]) {
    for (final manual in [true, false]) {
      testWidgets('原作品退出后直接呈现目标详情，不叠加失效页面 $platform 手动$manual', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        final (h, ctrl) = (await tester.runAsync(() async {
          final h = await _prepare();
          final ctrl = h.createController(
            const WorkId.trusted('old'),
            platform: platform,
          );
          await ctrl.load();
          return (h, ctrl);
        }))!;
        await tester.pumpWidget(
          wrapDetailTestApp(
            materialHost: true,
            dependencies: h.buildDependencies(platform: platform),
            child: Material(
              type: MaterialType.transparency,
              child: WorkDetailPage(
                workId: const WorkId.trusted('old'),
                controllerOverride: ctrl,
                imageLoaderOverride: createStubImageLoader(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('原作品'), findsWidgets);
        await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
        await tester.pumpAndSettle();
        final option = find.text(manual ? '并入其他作品' : '重新抓取数据');
        await tester.ensureVisible(option);
        await tester.tap(option);
        if (manual) {
          await tester.pumpAndSettle();
          await tester.tap(find.text('保留作品'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('确认并入目标作品'));
        }
        for (var i = 0; i < 24; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }
        expect(tester.takeException(), isNull);
        expect(await h.repository.findWorkById('old'), isNull);
        expect(await h.repository.getVariantsByWork('dest'), hasLength(2));
        expect(h.navigator.workDetailCalls, isEmpty);
        expect(h.navigator.popCount, 0);
        expect(find.text('保留作品'), findsWidgets);
        expect(
          find.byKey(const Key('detail_primary_play_button')),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    }
  }
}
