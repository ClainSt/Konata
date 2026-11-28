import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  for (final failHistory in [false, true]) {
    group('合并结果（历史故障：$failHistory）', () {
      late DetailTestHarness harness;
      late WorkDetailController controller;
      setUp(() async {
        harness = await DetailTestHarness.create();
        final repo = harness.repository;
        await repo.upsertMediaSource(
          MediaSource(
            id: 's',
            kind: MediaSourceKind.local,
            label: '测试',
            location: harness.tempRoot.path,
          ),
        );
        await repo.upsertWork(const Work(id: 'from', title: '源作品'));
        await repo.upsertWork(const Work(id: 'to', title: '目标作品'));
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
        await repo.recordPlayback(
          PlaybackRecord(
            id: 'history',
            workId: 'from',
            episodeId: 'ep',
            variantId: 'v',
            seasonNumber: 1,
            episodeNumber: 1,
            episodeTitle: '第1话',
            sourceType: MediaSourceKind.local,
            playedAt: DateTime.utc(2025),
            positionSeconds: 67,
            durationSeconds: 1441,
          ),
        );
        if (failHistory) {
          harness.databases.userState.engine.execute("""
            CREATE TRIGGER reject_merge_history BEFORE INSERT ON playback_records
            WHEN NEW.work_id = 'to'
            BEGIN SELECT RAISE(ABORT, '注入历史迁移失败'); END;
          """);
        }
        controller = harness.createController(const WorkId.trusted('from'));
        await ReleaseGroups.prepare();
      });

      for (final size in [
        const Size(390, 844),
        const Size(844, 390),
        const Size(1280, 800),
      ]) {
        testWidgets('真实选择弹窗反馈与完成确认：$size', (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          WorkMergeOutcome? outcome;
          var returned = false;
          await tester.pumpWidget(
            wrapDetailTestApp(
              child: Builder(
                builder: (context) => Center(
                  child: KonataPillButton.primary(
                    label: '开始',
                    onPressed: () async {
                      outcome = await showKonataGlassDialog<WorkMergeOutcome>(
                        context: context,
                        barrierDismissible: false,
                        builder: (_) => WorkMergeTargetDialog(
                          controller: controller,
                          sourceWorkId: 'from',
                          sourceWorkTitle: '源作品',
                          imageLoader: createStubImageLoader(),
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
          await tester.tap(find.text('目标作品'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('确认并入目标作品'));
          for (
            var i = 0;
            i < 30 && !returned && find.text('作品归属已提交').evaluate().isEmpty;
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 50));
          }
          await tester.pumpAndSettle();
          if (failHistory) {
            expect(returned, isFalse);
            expect(find.text('作品归属已提交'), findsOneWidget);
            expect(find.text('播放记录迁移'), findsOneWidget);
            expect(find.text('原始媒体文件未受影响，请勿重复并入。'), findsOneWidget);
            expect(find.text('确认并入目标作品'), findsNothing);
            await tester.binding.handlePopRoute();
            await tester.pumpAndSettle();
            expect(returned, isFalse);
            await tester.tap(find.text('完成'));
            await tester.pumpAndSettle();
            expect(outcome?.followUpComplete, isFalse);
          } else {
            expect(outcome?.followUpComplete, isTrue);
          }
          expect(returned, isTrue);
          expect(outcome?.movedVariantCount, 1);
          expect(
            await harness.repository.getVariantsByWork('to'),
            hasLength(1),
          );
          expect(
            await harness.repository.getPlaybacksByWork(
              failHistory ? 'from' : 'to',
            ),
            hasLength(1),
          );
          expect(tester.takeException(), isNull);
          expect(tester.binding.transientCallbackCount, 0);
        });
      }
    });
  }
}
