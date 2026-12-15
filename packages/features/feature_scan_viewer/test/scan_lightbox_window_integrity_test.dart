import 'dart:typed_data';

import 'package:feature_scan_viewer/feature_scan_viewer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final released = <String>[];
  ScanMemoryWindowEntry page(String id, int size, {int index = 1}) =>
      ScanMemoryWindowEntry(
        variantId: id,
        pageIndex: index,
        bytes: Uint8List(size),
        onEvict: () => released.add(id),
      );
  setUp(released.clear);
  test('固定当前页时不能同时保留两张超过总额度的图', () {
    final w = ScanLightboxMemoryWindow(
      maxTotalBytes: 96,
      maxSingleFrameBytes: 64,
    );
    expect(w.put(page('current', 64), pinnedVariantId: 'current'), isTrue);
    expect(
      w.put(page('prefetch', 64, index: 2), pinnedVariantId: 'current'),
      isFalse,
    );
    expect(w.totalBytes, 64);
    expect(w.length, 1);
    expect(w.contains('current'), isTrue);
    expect(released, ['prefetch']);
  });
  test('总上限小于单张上限时超出总量也不能入窗', () {
    final w = ScanLightboxMemoryWindow(
      maxTotalBytes: 32,
      maxSingleFrameBytes: 64,
    );
    expect(w.put(page('one', 40)), isFalse);
    expect(w.totalBytes, 0);
    expect(released, ['one']);
  });
  test('仅容纳一页的窗口不能被预加载冲破条数上限', () {
    final w = ScanLightboxMemoryWindow(maxEntries: 1);
    w.put(page('here', 1));
    expect(w.put(page('there', 1), pinnedVariantId: 'here'), isFalse);
    expect(w.length, 1);
    expect(w.contains('here'), isTrue);
    expect(released, ['there']);
  });
  test('拒绝放不下的新图时完好保留窗口内的其他图片', () {
    final w = ScanLightboxMemoryWindow(
      maxTotalBytes: 96,
      maxSingleFrameBytes: 64,
    );
    w.put(page('here', 60));
    w.put(page('far', 20, index: 8));
    expect(w.put(page('new', 50, index: 2), pinnedVariantId: 'here'), isFalse);
    expect(w.totalBytes, 80);
    expect(w.contains('far'), isTrue);
    expect(released, ['new']);
  });
  test('同一缓存条目重复放入不应提前通知释放', () {
    final w = ScanLightboxMemoryWindow();
    final item = page('one', 21);
    w.put(item);
    w.put(item);
    expect(released, isEmpty);
    w.clear();
    expect(released, ['one']);
  });
  test('替换正在看的同页时只扣除一次原字节数', () {
    final w = ScanLightboxMemoryWindow(
      maxTotalBytes: 96,
      maxSingleFrameBytes: 64,
    );
    w.put(page('here', 60));
    expect(w.put(page('here', 61), pinnedVariantId: 'here'), isTrue);
    expect(w.totalBytes, 61);
    expect(released, ['here']);
  });
  test('连续浏览长画册时诊断历史保持有界且仍保留最新淘汰', () {
    final w = ScanLightboxMemoryWindow(maxEntries: 1);
    for (var i = 0; i < 10000; i++) {
      w.put(page('p$i', 1, index: i));
    }
    expect(w.evictedVariantIds.length, 256);
    expect(w.evictedVariantIds.last, 'p9998');
    expect(w.totalBytes, 1);
    expect(released.length, 9999);
  });
}
