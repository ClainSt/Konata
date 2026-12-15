import 'dart:async';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

DiagnosticSnapshotSection _sample(String id) => DiagnosticSnapshotSection(
  id: id,
  title: '诊断分节 $id',
  entries: const {'state': '正常'},
);

void main() {
  test('慢项只报告采集超时，后续异常不会破坏已导出结果', () async {
    final store = DiagnosticLogStore(
      snapshotTimeout: const Duration(milliseconds: 20),
    );
    final unfinished = Completer<DiagnosticSnapshotSection?>();
    store.registerSnapshotContributor('slow', () => unfinished.future);
    store.registerSnapshotContributor('working', () => _sample('working'));
    final sections = await store.collectRuntimeSnapshot().timeout(
      const Duration(seconds: 2),
    );
    expect(sections.map((s) => s.id), ['slow', 'working']);
    expect(sections.first.entries['collectorError'], '采集超时');
    expect(sections.last.entries['state'], '正常');
    unfinished.completeError(StateError('晚到异常'));
    await Future<void>.delayed(Duration.zero);
    expect(sections.first.entries['collectorError'], '采集超时');
  });

  test('单次采集固定注册顺序，其他分节在异步慢项结束前就能读取', () async {
    final store = DiagnosticLogStore();
    final barrier = Completer<void>();
    final order = <String>[];
    store.registerSnapshotContributor('first', () async {
      order.add('first');
      await barrier.future;
      return _sample('first');
    });
    store.registerSnapshotContributor('second', () {
      order.add('second');
      return _sample('second');
    });
    final result = store.collectRuntimeSnapshot();
    await Future<void>.delayed(Duration.zero);
    final early = order.toList();
    barrier.complete();
    expect((await result).map((s) => s.id), ['first', 'second']);
    expect(early, ['first', 'second']);
  });

  test('采集过程中页面替换快照贡献者不破坏当次及下一次报告', () async {
    final store = DiagnosticLogStore();
    var first = true;
    store.registerSnapshotContributor('page', () {
      if (first) {
        first = false;
        store.registerSnapshotContributor('late', () => _sample('late'));
      }
      return _sample('page');
    });
    store.registerSnapshotContributor(
      'broken',
      () => throw StateError('连接失败 ?token=badSample'),
    );
    store.registerSnapshotContributor('skip', () => null);
    final sections = await store.collectRuntimeSnapshot();
    expect(sections.map((s) => s.id), ['page', 'broken']);
    expect(
      sections.last.entries['collectorError'],
      isNot(contains('badSample')),
    );
    expect((await store.collectRuntimeSnapshot()).map((s) => s.id), [
      'page',
      'broken',
      'late',
    ]);
  });

  test('关闭时间线或分类环不干扰其他日志环', () {
    final store = DiagnosticLogStore(
      maxEntries: 0,
      verboseMaxEntries: 0,
      maxEntriesPerSubsystem: 0,
      maxBreadcrumbs: 0,
    );
    store.recordBreadcrumb(category: 'test', label: '跳过轨迹');
    store.setVerbose(true);
    store.logError(
      subsystem: DiagnosticSubsystem.app,
      code: 'FAILED',
      message: '错误',
      error: StateError('异常'),
    );
    expect(store.summaryCounts.totalEvents, 0);
    expect(store.snapshotBreadcrumbs(), isEmpty);
    expect(store.snapshotEvents().single.code, 'FAILED');
    expect(store.summarizeFaults(), hasLength(1));
    final other = DiagnosticLogStore(
      maxErrorEntries: 0,
      maxEntriesPerSubsystem: 0,
    );
    other.logError(
      subsystem: DiagnosticSubsystem.app,
      code: 'FAILED',
      message: '已记录',
      error: StateError('异常'),
    );
    expect(other.summarizeFaults(), isEmpty);
    expect(other.snapshotEvents().single.message, '已记录');
  });
}
