import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final size in const [
    Size(1440, 900),
    Size(1024, 700),
    Size(390, 780),
    Size(780, 390),
  ]) {
    for (final state in ['已匹配', '待复核', '待补充', '同一条目', '同号电影']) {
      testWidgets('手动匹配按 TMDB 绑定状态过滤过期推荐 $state $size', (tester) async {
        late WorkDetailController controller;
        late WorkDetailBundle bundle;
        await tester.runAsync(() async {
          final h = await DetailTestHarness.create();
          final repo = h.repository;
          final work = Work(
            id: 'item',
            title: '已入库作品',
            tmdbId: state == '待补充' ? null : 42,
            tmdbMediaType: state == '待补充' ? null : TmdbMediaType.tv,
            bangumiId: state == '待补充' ? 457 : null,
            scrapeStatus: state == '待复核'
                ? ScrapeStatus.needsReview
                : ScrapeStatus.matched,
          );
          await repo.upsertWork(work);
          await repo.saveScrapeCandidates(work.id, [
            ScrapeCandidateSummary(
              workId: 'item',
              tmdbId: state == '同一条目' || state == '同号电影' ? 42 : 70,
              mediaType: state == '同号电影'
                  ? TmdbMediaType.movie
                  : TmdbMediaType.tv,
              title: '先前候选',
              score: 85,
              rank: 1,
            ),
          ]);
          controller = h.createController(const WorkId.trusted('item'));
          bundle = (await controller.load())!;
        });
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          wrapDetailTestApp(
            child: Builder(
              builder: (context) => Center(
                child: KonataPillButton.primary(
                  label: '手动匹配',
                  onPressed: () async {
                    await showKonataGlassDialog<bool>(
                      context: context,
                      builder: (_) => ManualMatchDialog(
                        controller: controller,
                        bundle: bundle,
                        imageLoader: createStubImageLoader(),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('手动匹配'));
        await tester.pumpAndSettle();
        if (state == '待补充') {
          await tester.tap(find.text('TMDB'));
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull);
        expect(
          find.text('先前候选'),
          (state == '已匹配' || state == '同号电影') ? findsNothing : findsOneWidget,
        );
      });
    }
  }
}
