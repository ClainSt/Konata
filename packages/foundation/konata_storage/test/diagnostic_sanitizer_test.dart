import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

void main() {
  test('循环上下文与异常的字符串转换不影响诊断写入', () {
    final cycle = <Object?>[];
    cycle.addAll([
      cycle,
      {'clientKey': 'sampleHIDDEN', 'ok': 1},
    ]);
    final store = DiagnosticLogStore();
    store.logError(
      subsystem: DiagnosticSubsystem.source,
      code: 'SOURCE_ERROR',
      error: _Unprintable(),
      message: '连接失败',
      context: {'details': cycle, 'count': 12},
    );
    final event = store.snapshotEvents().single;
    expect(event.context['details'], isNot(contains('sampleHIDDEN')));
    expect(event.context['count'], '12');
    expect(event.context['errorDetail'], contains('无法读取'));
  });

  test('保留上下文摘要前完成脱敏，嵌套列表和分组标题不会进入导出明文', () async {
    final store = DiagnosticLogStore();
    store.logError(
      subsystem: DiagnosticSubsystem.source,
      code: 'READ_FAIL',
      source: r'C:\Users\sampleHIDDEN\lib\source.dart',
      error: StateError('https://fixture.invalid/?sig=sampleHIDDEN'),
      message: '网络连接中断',
      context: {
        'address':
            "${'a' * 221} https://user:sampleHIDDEN${'x' * 80}@fixture.invalid",
        'refresh': {'refreshToken': 'sampleHIDDEN', 'status': 503},
        'headers': [
          {'Cookie': 'session=sampleHIDDEN'},
          {'api-key': 'sampleHIDDEN'},
        ],
        'client-key': 'sampleHIDDEN',
        'path': '/home/sampleHIDDEN/sample',
      },
    );
    store.recordBreadcrumb(
      category: 'route',
      source: '?token=sampleHIDDEN',
      label: '详情',
    );
    store.registerSnapshotContributor(
      'report',
      () => const DiagnosticSnapshotSection(
        id: 'report',
        title: '?token=sampleHIDDEN',
        entries: {'signedUrl': 'sampleHIDDEN', 'files': '16'},
      ),
    );
    final event = store.snapshotEvents().single;
    expect(jsonEncode(event.toJson()), isNot(contains('sampleHIDDEN')));
    expect(event.context['refresh'], contains('503'));
    expect(event.context['address']!.length, lessThanOrEqualTo(263));
    expect(
      store.snapshotBreadcrumbs().single.source,
      isNot(contains('sampleHIDDEN')),
    );
    for (final text in [
      await store.buildJsonBundle(),
      await store.buildTextReport(),
    ]) {
      expect(text, isNot(contains('sampleHIDDEN')));
      expect(text, contains('网络连接中断'));
      expect(text, contains('16'));
    }
  });
}

final class _Unprintable {
  @override
  String toString() => throw StateError('sampleHIDDEN');
}
