import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_library/feature_library.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

const _bangumi = 'https://lain.bgm.tv/pic/cover/l/dd/a6/279457_2p2B9.jpg';
const _tmdb = '/hcYRMCTwIe3aOveEBSPwB2QCIAy.jpg';
const _work = Work(
  id: 'alicization',
  title: '刀剑神域 爱丽丝篇 异界战争',
  year: 2019,
  posterPath: _bangumi,
  bangumiPosterPath: _bangumi,
  posterFallback: _tmdb,
);
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
);

class _Posters {
  _Posters(this.read);
  final FutureOr<Uint8List?> Function(String path, String? owner) read;
  final calls = <(String, String?, PhotoSubfolder?, int)>[];

  Future<Uint8List?> load(
    String path, {
    int targetWidth = 384,
    TmdbImageSize imageSize = TmdbImageSize.w500,
    String? ownerWorkId,
    PhotoSubfolder? subfolder,
  }) async {
    calls.add((path, ownerWorkId, subfolder, targetWidth));
    return read(path, ownerWorkId);
  }

  Future<void> show(WidgetTester tester, Work work) => tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Center(
          child: SizedBox(
            width: 176,
            height: 340,
            child: PosterCard(
              item: WorkLibraryItem(work: work, variants: const [], episodeCount: 24, releaseGroups: const []),
              imageLoaderOverride: load,
              onTap: () {},
            ),
          ),
        ),
      ),
    ),
  );
}

final _frame = find.byWidgetPredicate((w) => w is RawImage && w.image != null);

Future<void> _waitForPoster(WidgetTester tester) async {
  // 原生解码在测试时钟之外完成，确认真正绘出首帧，而非仅检查发起了请求。
  final clock = Stopwatch()..start();
  while (_frame.evaluate().isEmpty && clock.elapsed < const Duration(seconds: 2)) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
    await tester.pump();
  }
  expect(_frame, findsOneWidget);
  expect(tester.takeException(), isNull);
}

void main() {
  for (final corrupt in [false, true]) {
    final failure = corrupt ? '解码失败' : '返回空值';
    testWidgets('恢复后 Bangumi 海报$failure，按同作品和原尺寸加载备用海报', (tester) async {
      final posters = _Posters((path, _) => path == _tmdb ? _png : (corrupt ? Uint8List.fromList([1, 2, 3]) : null));
      await posters.show(tester, _work);
      await _waitForPoster(tester);
      expect(posters.calls, [
        (_bangumi, _work.id, PhotoSubfolder.posters, 360),
        (_tmdb, _work.id, PhotoSubfolder.posters, 360),
      ]);
    });
  }

  testWidgets('锁定和未锁定的主图成功时均不请求备用图，空主图仅在未锁定时回退', (tester) async {
    final posters = _Posters((_, _) => _png);
    final empty = _work.copyWith(clearPosterPath: true, clearBangumiPosterPath: true);
    await posters.show(tester, empty.copyWith(posterLocked: true));
    await tester.pumpAndSettle();
    expect(posters.calls, isEmpty);
    await posters.show(tester, empty);
    await _waitForPoster(tester);
    expect(posters.calls.single.$1, _tmdb);
    await posters.show(tester, _work.copyWith(posterLocked: true));
    await _waitForPoster(tester);
    await posters.show(tester, _work.copyWith(posterPath: '/new.jpg'));
    await _waitForPoster(tester);
    expect(posters.calls.map((call) => call.$1), [_tmdb, _bangumi, '/new.jpg']);
  });

  testWidgets('同一 TMDB 海报的相对路径和完整地址只试一次，失败后加载本作 Bangumi 封面', (tester) async {
    final posters = _Posters((path, _) => path == _bangumi ? _png : null);
    await posters.show(
      tester,
      _work.copyWith(posterPath: _tmdb, posterFallback: 'https://image.tmdb.org/t/p/w780$_tmdb'),
    );
    await _waitForPoster(tester);
    expect(posters.calls.map((call) => call.$1), [_tmdb, _bangumi]);
  });

  testWidgets('主图缺失时不加载本机、任意外站或携带查询和片段的备用地址', (tester) async {
    final posters = _Posters((_, _) => null);
    for (final path in [
      r'C:\photos\cover.jpg',
      'file:///storage/emulated/0/cover.jpg',
      'https://unknown.invalid/cover.jpg',
      '$_bangumi?variant=large',
      '$_bangumi#preview',
    ]) {
      await posters.show(tester, _work.copyWith(clearPosterPath: true, posterFallback: path, bangumiPosterPath: path));
      await tester.pumpAndSettle();
    }
    expect(posters.calls, isEmpty);
    expect(_frame, findsNothing);
  });

  testWidgets('同一卡片更换地址和作品时清除旧备用图，旧请求迟到不替换新封面', (tester) async {
    final pending = Completer<Uint8List?>();
    final posters = _Posters((path, owner) {
      if (path == _bangumi) return null;
      if (path == '/next.jpg' && owner == _work.id) return pending.future;
      return _png;
    });
    await posters.show(tester, _work);
    await _waitForPoster(tester);
    await posters.show(tester, _work.copyWith(posterPath: '/next.jpg'));
    await tester.pump();
    expect(_frame, findsNothing);
    await posters.show(tester, const Work(id: 'other', title: '另一部作品', posterPath: '/next.jpg'));
    await _waitForPoster(tester);
    pending.complete(null);
    await tester.pumpAndSettle();
    expect(_frame, findsOneWidget);
    expect(posters.calls.map((call) => (call.$1, call.$2)), [
      (_bangumi, _work.id),
      (_tmdb, _work.id),
      ('/next.jpg', _work.id),
      ('/next.jpg', 'other'),
    ]);
  });
}
