import 'package:engine_scraping/engine_scraping.dart' show LibraryScanBatch;
import 'package:feature_library/feature_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  late KonataDatabaseBundle db;
  late InMemoryDomainEventBus bus;
  late LibraryController controller;

  void save(String id, {String? title, ScrapeStatus status = ScrapeStatus.matched, int time = 1}) {
    db.library.works.upsert(
      WorkRecord(id: WorkId.trusted(id), title: title ?? id, scrapeStatus: status, updatedAtMs: time),
    );
  }

  void prepare() {
    db = KonataDatabaseBundle.openInMemory();
    bus = InMemoryDomainEventBus();
    save('fixed');
    controller = LibraryController(databases: db, scopedPrefs: ScopedPrefsStore(db.userState), eventBus: bus);
  }

  tearDown(() async {
    controller.dispose();
    await bus.dispose();
    await db.close();
  });

  testWidgets('逐部写入只合并可见窗口，持续扫描仍有增量预览，最终核对未通知的改动', (tester) async {
    prepare();
    await controller.reload();
    controller.setSearchQuery('new');
    final fixed = controller.allVisibleItems.single;
    var refreshes = 0;
    controller.addListener(() => refreshes++);
    await LibraryScanBatch(db).run((persisted) async {
      for (var i = 0; i < 8; i++) {
        final id = 'new-$i';
        save(id);
        persisted(id);
        bus.publish(LibraryWorkChangedEvent(workId: WorkId.trusted(id), reason: 'scraped', occurredAtMs: i));
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(refreshes, 0);
      await tester.pump(const Duration(milliseconds: 30));
      expect(refreshes, 1);
      expect(controller.displayedItems, hasLength(8));
      expect(controller.allVisibleItems, contains(same(fixed)));
      save('new-1', status: ScrapeStatus.needsReview);
      persisted('new-1');
      save('new-2', title: 'split', time: 2);
      db.library.works.softDelete(const WorkId.trusted('new-3'), deletedAtMs: 3);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(refreshes, 2);
      expect(controller.reviewWorks.single.id, 'new-1');
      expect(controller.displayedItems, hasLength(5));
      expect(controller.allVisibleItems.first.work.title, 'split');
      // 同时间戳静默更新，预览阶段无主键提示，由结束核对补齐。
      db.library.engine.execute("UPDATE works SET title = 'new-final' WHERE id = 'fixed'");
    });
    await tester.pump();
    expect(refreshes, 3);
    expect(controller.displayedItems, hasLength(6));
    expect(controller.displayedItems.first.work.title, 'new-final');
    expect(controller.readFailure, isNull);
  });

  testWidgets('隐藏海报墙时暂停预览，复核窗口或海报墙恢复后补读，异常退出解除批次', (tester) async {
    prepare();
    await controller.reload();
    var refreshes = 0;
    controller.addListener(() => refreshes++);
    controller.setCatalogVisible(false);
    final batch = LibraryScanBatch(db);
    try {
      await batch.run<void>((persisted) async {
        for (var i = 0; i < 6; i++) {
          save('work-$i', status: ScrapeStatus.needsReview);
          persisted('work-$i');
          await tester.pump(const Duration(seconds: 1));
        }
        expect(refreshes, 0);
        controller.setCatalogVisible(true, review: true);
        await tester.pump();
        expect(controller.reviewWorks, hasLength(6));
        controller.setCatalogVisible(false, review: true);
        save('next');
        await tester.pump();
        controller.setCatalogVisible(true);
        await tester.pump();
        expect(controller.allVisibleItems, hasLength(2));
        await LibraryScanBatch(db).run((inner) async {
          save('last');
          inner('last');
          await tester.pump();
        });
        expect(batch.active, isTrue);
        expect(refreshes, 2);
        throw StateError('扫描中断');
      });
      fail('异常应返回给扫描调用方');
    } on StateError catch (error) {
      expect(error.message, '扫描中断');
    }
    await tester.pump();
    expect(batch.active, isFalse);
    expect(controller.allVisibleItems, hasLength(3));
    expect(refreshes, 3);
    save('manual');
    await tester.pump();
    expect(controller.allVisibleItems, hasLength(4));
    await tester.pump(const Duration(seconds: 1));
    expect(refreshes, 4);
  });
}
