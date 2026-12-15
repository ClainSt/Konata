import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

const _a = SeriesMemberEdit(workId: 'a', order: 1, label: '前篇');
const _b = SeriesMemberEdit(workId: 'b', order: 2, label: '后篇');

Future<DetailTestHarness> _prepare() async {
  final h = await DetailTestHarness.create();
  final repo = h.repository;
  final time = DateTime(2026);
  await repo.upsertSeriesGroup(
    SeriesGroup(
      id: 'old',
      title: '原系列',
      rootFolderHint: '收藏/原系列',
      createdAt: time,
      updatedAt: time,
    ),
  );
  for (final member in [_a, _b]) {
    await repo.upsertWork(
      Work(
        id: member.workId,
        title: member.label,
        seriesId: 'old',
        seriesOrder: member.order,
        seriesLocked: true,
        seriesLabel: member.label,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
  }
  return h;
}

void main() {
  for (final change in ['新增成员', '改系列名', '移出成员', '重排', '仅更新简介']) {
    test('编辑窗口打开期间$change，保存时复核系列状态', () async {
      final h = await _prepare();
      final repo = h.repository;
      final ctrl = h.createController(const WorkId.trusted('a'));
      final loaded = (await ctrl.load())!;
      final group = loaded.seriesGroup!;
      final initial = loaded.seriesMembers;
      final b = initial.firstWhere((w) => w.id == 'b');
      switch (change) {
        case '新增成员':
          await repo.upsertWork(
            const Work(
              id: 'c',
              title: '新增成员',
              seriesId: 'old',
              seriesOrder: 3,
              seriesLocked: true,
            ),
          );
        case '改系列名':
          await repo.upsertSeriesGroup(group.copyWith(title: '新系列名'));
        case '移出成员':
          await repo.upsertWork(b.copyWith(clearSeries: true));
        case '重排':
          await repo.upsertWork(b.copyWith(seriesOrder: 3));
        case '仅更新简介':
          await repo.upsertWork(b.copyWith(overview: '新简介'));
      }
      final bus = h.databases.library.engine.changeBus;
      final revision = bus.revision;
      final save = ctrl.saveSeriesGroupConfig(
        seriesId: 'old',
        title: '窗口里的新名称',
        expected: (group: group, members: initial),
        members: const [_a, _b],
      );
      if (change == '仅更新简介') {
        await save;
        expect((await repo.findWorkById('b'))?.overview, '新简介');
        expect((await repo.findSeriesGroupById('old'))?.title, '窗口里的新名称');
      } else {
        await expectLater(save, throwsStateError);
        expect(bus.revision, revision);
        expect(
          (await repo.findSeriesGroupById('old'))?.title,
          change == '改系列名' ? '新系列名' : '原系列',
        );
        if (change == '新增成员') {
          expect((await repo.findWorkById('c'))?.seriesId, 'old');
        }
        if (change == '移出成员') {
          expect((await repo.findWorkById('b'))?.seriesId, isNull);
        }
        if (change == '重排') {
          expect((await repo.findWorkById('b'))?.seriesOrder, 3);
        }
      }
    });
  }

  test('编辑系列时第二个成员写入失败，标题和已写入的标签也回滚', () async {
    final h = await _prepare();
    final repo = h.repository;
    final db = h.databases.library.engine;
    final ctrl = h.createController(const WorkId.trusted('a'));
    db.execute(
      "CREATE TEMP TRIGGER fail_update BEFORE UPDATE ON works WHEN NEW.id='b' BEGIN SELECT RAISE(ABORT,'写入中断'); END;",
    );
    final revision = db.changeBus.revision;
    await expectLater(
      ctrl.saveSeriesGroupConfig(
        seriesId: 'old',
        title: '修改标题',
        members: const [
          SeriesMemberEdit(workId: 'a', order: 1, label: '改名'),
          _b,
        ],
      ),
      throwsA(predicate<Object>((e) => e.toString().contains('写入中断'))),
    );
    expect((await repo.findSeriesGroupById('old'))?.title, '原系列');
    expect((await repo.findWorkById('a'))?.seriesLabel, '前篇');
    expect(db.changeBus.revision, revision);
  });

  test('保存系列名称保留原目录，同次保存只通知一次', () async {
    final h = await _prepare();
    final repo = h.repository;
    final ctrl = h.createController(const WorkId.trusted('a'));
    final bus = h.databases.library.engine.changeBus;
    final revision = bus.revision;
    await ctrl.saveSeriesGroupConfig(
      seriesId: 'old',
      title: '改名',
      members: const [_a, _b],
    );
    final group = await repo.findSeriesGroupById('old');
    expect(group?.title, '改名');
    expect(group?.rootFolderHint, '收藏/原系列');
    expect(bus.revision - revision, 1);
  });

  test('同时移动旧系列全部成员后不遗留空系列', () async {
    final h = await _prepare();
    final repo = h.repository;
    final ctrl = h.createController(const WorkId.trusted('a'));
    await ctrl.saveSeriesGroupConfig(title: '新系列', members: const [_a, _b]);
    expect(await repo.findSeriesGroupById('old'), isNull);
    final group = (await repo.getAllSeriesGroups()).single;
    expect(group.title, '新系列');
    expect(
      (await repo.getWorksBySeries(group.id)).map((w) => w.id),
      unorderedEquals(['a', 'b']),
    );
  });

  test('新建系列不能复用仍有其他成员的旧系列编号', () async {
    final h = await _prepare();
    final repo = h.repository;
    final ctrl = h.createController(const WorkId.trusted('a'));
    final id = ScrapeWorkPersister.deterministicId('manual_series::a');
    await repo.upsertSeriesGroup(
      SeriesGroup(
        id: id,
        title: '另一个系列',
        createdAt: DateTime(2025),
        updatedAt: DateTime(2025),
      ),
    );
    await repo.upsertWork(
      Work(id: 'c', title: '第三部', seriesId: id, seriesLocked: true),
    );
    await ctrl.saveSeriesGroupConfig(title: '新系列', members: const [_a]);
    expect((await repo.findSeriesGroupById(id))?.title, '另一个系列');
    expect((await repo.findWorkById('c'))?.seriesId, id);
    expect((await repo.findWorkById('a'))?.seriesId, isNot(id));
    expect((await repo.findWorkById('b'))?.seriesId, 'old');
  });

  for (final invalid in ['成员已移除', '重复成员']) {
    test('系列名单含$invalid 时不能悄悄移除其他成员', () async {
      final h = await _prepare();
      final repo = h.repository;
      final ctrl = h.createController(const WorkId.trusted('a'));
      await expectLater(
        ctrl.saveSeriesGroupConfig(
          seriesId: 'old',
          title: '新系列',
          members: [
            _a,
            invalid == '重复成员'
                ? _a
                : const SeriesMemberEdit(workId: 'gone', order: 2, label: '失效'),
          ],
        ),
        throwsStateError,
      );
      expect((await repo.findSeriesGroupById('old'))?.title, '原系列');
      expect((await repo.findWorkById('b'))?.seriesId, 'old');
    });
  }
}
