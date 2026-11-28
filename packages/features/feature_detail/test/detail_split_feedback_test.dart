import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final size in [
    const Size(390, 844),
    const Size(844, 390),
    const Size(1280, 800),
  ]) {
    testWidgets('真实拆包弹窗区分归属提交与绑定失败：$size', (tester) async {
      late DetailTestHarness harness;
      late WorkDetailController controller;
      late WorkDetailBundle bundle;
      await tester.runAsync(() async {
        harness = await DetailTestHarness.create(
          httpHandler: (_, uri) {
            if (uri.path.endsWith('/search/tv')) {
              return KonataHttpResponse.text(
                '{"results":[{"id":100,"name":"目标作品","first_air_date":"2025-01-01"}]}',
                statusCode: 200,
              );
            }
            return KonataHttpResponse.text('{}', statusCode: 404);
          },
        );
        final repo = harness.repository;
        await repo.upsertMediaSource(
          MediaSource(
            id: 's',
            kind: MediaSourceKind.local,
            label: '隔离来源',
            location: harness.tempRoot.path,
          ),
        );
        await repo.upsertWork(const Work(id: 'from', title: '源作品'));
        await repo.upsertEpisode(
          const Episode(
            id: 'ep',
            workId: 'from',
            seasonNumber: 1,
            episodeNumber: 1,
          ),
        );
        await repo.upsertMediaVariant(
          const MediaVariant(
            id: 'v',
            workId: 'from',
            episodeId: 'ep',
            sourceId: 's',
            relativePath: '01.mkv',
            fileName: '01.mkv',
            fileSize: 3,
          ),
        );
        controller = harness.createController(const WorkId.trusted('from'));
        bundle = (await controller.load())!;
        await ReleaseGroups.prepare();
      });
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      bool? outcome;
      var returned = false;
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Builder(
            builder: (context) => Center(
              child: KonataPillButton.primary(
                label: '开始',
                onPressed: () async {
                  outcome = await showKonataGlassDialog<bool>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => ManualMatchDialog(
                      controller: controller,
                      bundle: bundle,
                      imageLoader: createStubImageLoader(),
                      splitVariantIds: ['v'],
                    ),
                  );
                  returned = true;
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('开始'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('搜索'));
      for (var i = 0; i < 30 && find.text('目标作品').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
      expect(find.text('目标作品'), findsOneWidget);
      await tester.tap(find.text('绑定'));
      for (var i = 0; i < 30 && find.text('作品归属已提交').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
      expect(returned, isFalse);
      expect(find.text('作品归属已提交'), findsOneWidget);
      expect(find.text('元数据精确绑定'), findsOneWidget);
      expect(find.text('原始媒体文件未受影响，请勿重复拆分。'), findsOneWidget);
      expect(find.text('绑定'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(returned, isFalse);
      await tester.tap(find.text('完成并查看新作品'));
      await tester.pumpAndSettle();
      expect(returned, isTrue);
      expect(outcome, isTrue);
      final works = await harness.repository.getAllWorks();
      expect(works, hasLength(1));
      expect(works.single.id, isNot('from'));
      expect(
        harness.navigator.workDetailCalls.single.workId.value,
        works.single.id,
      );
      expect(
        (await harness.repository.getVariantsByWork(works.single.id)).single.id,
        'v',
      );
      expect(tester.takeException(), isNull);
    });
  }
}
