import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final duringRequest in [false, true]) {
    testWidgets('候选在${duringRequest ? "拉取详情时" : "点击前"}被替换，不采纳旧条目并重新显示有效候选', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const id = WorkId.trusted('review');
      final h = (await tester.runAsync(() => DetailTestHarness.create()))!;
      await h.repository.upsertWork(
        const Work(
          id: 'review',
          title: '测试',
          scrapeStatus: ScrapeStatus.needsReview,
        ),
      );
      Future<void> change(int target) =>
          h.repository.saveScrapeCandidates('review', [
            ScrapeCandidateSummary(
              workId: 'review',
              tmdbId: target,
              mediaType: TmdbMediaType.movie,
              title: '候选$target',
              score: .91,
              rank: 1,
            ),
          ]);
      await change(123);
      final ctrl = h.createController(id, platform: KonataPlatform.windows);
      await tester.runAsync(() => ctrl.load());
      await tester.pumpWidget(
        wrapDetailTestApp(
          materialHost: true,
          dependencies: h.buildDependencies(platform: KonataPlatform.windows),
          child: Material(
            type: MaterialType.transparency,
            child: WorkDetailPage(
              workId: id,
              controllerOverride: ctrl,
              imageLoaderOverride: createStubImageLoader(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      var calls = 0;
      h.httpClient.handler = (method, uri) async {
        if (uri.path.endsWith('/movie/123')) {
          calls++;
          if (duringRequest) await change(456);
          return KonataHttpResponse.text(
            '{"id":123,"title":"已过期","vote_count":50}',
            statusCode: 200,
          );
        }
        return KonataHttpResponse.text('{}', statusCode: 404);
      };
      final old = find.text('候选123');
      await tester.ensureVisible(old);
      await tester.pumpAndSettle();
      if (!duringRequest) await change(456);
      await tester.tap(old);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
      expect(calls, duringRequest ? 1 : 0);
      expect((await h.repository.findWorkById('review'))!.tmdbId, isNull);
      expect(
        (await h.repository.getScrapeCandidates('review')).single.tmdbId,
        456,
      );
      expect(find.text('候选456'), findsOneWidget);
      expect(old, findsNothing);
    });
  }

  for (final size in const [
    Size(1440, 900),
    Size(1024, 700),
    Size(1180, 820),
    Size(390, 780),
    Size(780, 390),
  ]) {
    testWidgets('确认保留原名保存失败时提示并允许重试 $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      const id = WorkId.trusted('review');
      final platform = size.width == 1180
          ? KonataPlatform.androidTablet
          : size.width >= 1000
          ? KonataPlatform.windows
          : KonataPlatform.androidPhone;
      final (h, ctrl) = (await tester.runAsync(() async {
        final h = await DetailTestHarness.create();
        await h.repository.upsertWork(
          const Work(
            id: 'review',
            title: '测试',
            scrapeStatus: ScrapeStatus.needsReview,
          ),
        );
        await h.repository.saveScrapeCandidates('review', const [
          ScrapeCandidateSummary(
            workId: 'review',
            tmdbId: 123,
            mediaType: TmdbMediaType.tv,
            title: '先前候选',
            score: .91,
            rank: 1,
          ),
        ]);
        final ctrl = h.createController(id, platform: platform);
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
              workId: id,
              controllerOverride: ctrl,
              imageLoaderOverride: createStubImageLoader(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final keep = find.text('忽略并保留原名');
      expect(keep, findsOneWidget);
      await tester.ensureVisible(keep);
      await tester.pumpAndSettle();
      h.databases.library.engine.execute(
        "CREATE TRIGGER busy_review BEFORE UPDATE ON works BEGIN SELECT RAISE(ABORT,'模拟数据库异常'); END;",
      );
      await tester.tap(keep);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('保留原名失败'), findsOneWidget);
      expect(find.textContaining('模拟数据库异常'), findsNothing);
      expect(
        (await h.repository.getScrapeCandidates('review')).single.tmdbId,
        123,
      );
      h.databases.library.engine.execute('DROP TRIGGER busy_review;');
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      await tester.ensureVisible(keep);
      await tester.tap(keep);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(keep, findsNothing);
      expect(
        (await h.repository.findWorkById('review'))!.metadataLocked,
        isTrue,
      );
      expect(await h.repository.getScrapeCandidates('review'), isEmpty);
    });
  }
}
