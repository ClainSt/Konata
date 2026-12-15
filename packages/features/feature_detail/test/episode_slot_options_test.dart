import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

EditableFileMappingRow _row(String id, int number, {String? episodeId}) =>
    EditableFileMappingRow(
      variant: MediaVariant(
        id: id,
        episodeId: episodeId,
        workId: 'w',
        sourceId: 's',
        fileSize: 100,
        fileName: '$id.mkv',
        relativePath: '$id.mkv',
      ),
      category: EpisodeCategory.main,
      seasonNumber: 1,
      episodeNumber: number,
      extraType: ExtraKind.sp,
    );

Finder _field(String hint) => find.descendant(
  of: find.byWidgetPredicate(
    (w) => w is KonataSoftTextField && w.hintText == hint,
  ),
  matching: find.byType(EditableText),
);

Finder _option(String label) => find.descendant(
  of: find.byType(KonataPopoverOptionTile),
  matching: find.textContaining(label),
);

Future<void> _open(
  WidgetTester tester,
  List<EditableFileMappingRow> rows,
  List<Episode> eps, {
  bool all = false,
}) async {
  tester.view.physicalSize = const Size(1024, 700);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: KonataTheme.lightTheme(),
      home: Scaffold(
        body: FileMappingPanel(
          rows: rows,
          referenceEpisodes: eps,
          defaultMainSeason: 1,
          selectedVariantIds: all
              ? rows.map((r) => r.variant.id).toSet()
              : <String>{},
          saving: false,
          hasLockedMappings: false,
          onChanged: () {},
          onResetAutoMappings: () {},
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, String text, {int index = 0}) async {
  await tester.tap(find.byType(EpisodeSlotPickerButton).at(index));
  await tester.pumpAndSettle();
  await tester.enterText(_field('搜索集数、标题或特典...'), text);
  await tester.pumpAndSettle();
  expect(_option(text), findsOneWidget);
  await tester.tap(_option(text));
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  const episodes = [
    Episode(
      id: 'range',
      workId: 'w',
      seasonNumber: 1,
      episodeNumber: 1,
      episodeNumberEnd: 3,
      title: '合并版',
    ),
    Episode(
      id: 'first',
      workId: 'w',
      seasonNumber: 1,
      episodeNumber: 1,
      title: '单独版',
    ),
    Episode(
      id: 'second',
      workId: 'w',
      seasonNumber: 2,
      episodeNumber: 1,
      title: '第二季首集',
    ),
    Episode(
      id: 'sp',
      workId: 'w',
      category: EpisodeCategory.extra,
      extraType: ExtraKind.sp,
      seasonNumber: 0,
      episodeNumber: 3,
      title: '原有特典',
    ),
  ];
  for (final (title, season) in [('第二季首集', 2), ('单独版', 1), ('合并版', 1)]) {
    testWidgets('同起始集有多个季或区间时能独立选中 $title', (tester) async {
      final row = _row('m', 4);
      await _open(tester, [row], episodes);
      await _choose(tester, title);
      expect(row.seasonNumber, season);
      expect(row.episodeNumber, 1);
    });
  }
  testWidgets('单集按钮不借用同号合并集的结束集号', (tester) async {
    await _open(tester, [_row('m', 1, episodeId: 'first')], episodes);
    expect(find.text('正片 · 第 01 集'), findsOneWidget);
  });
  testWidgets('两次手动转特典避开已有和正在编辑的特典', (tester) async {
    final rows = [_row('a', 1), _row('b', 2)];
    await _open(tester, rows, episodes);
    await _choose(tester, '特典 · ');
    await _choose(tester, '特典 · ', index: 1);
    expect(rows.map((r) => r.episodeNumber), [4, 5]);
    expect(
      rows.every(
        (r) => r.category == EpisodeCategory.extra && r.seasonNumber == 0,
      ),
      isTrue,
    );
  });
  for (final mode in ['集数 -1', '空季号', '集号为零', '无效集号', '整数溢出', '最后一集溢出']) {
    testWidgets('无效的批量输入不应只修改部分文件或按第一集处理 $mode', (tester) async {
      const max = 0x7fffffffffffffff;
      final rows = [_row('a', 1), _row('b', mode == '最后一集溢出' ? max : 8)];
      await _open(tester, rows, episodes, all: true);
      if (mode == '集数 -1' || mode == '最后一集溢出') {
        await tester.tap(find.text(mode == '集数 -1' ? mode : '集数 +1'));
      } else {
        if (mode == '空季号') {
          await tester.enterText(_field('季'), '');
        } else {
          await tester.enterText(_field('起始集'), switch (mode) {
            '集号为零' => '0',
            '无效集号' => 'abcd',
            _ => max.toString(),
          });
        }
        await tester.tap(find.text('顺延编号'));
      }
      await tester.pumpAndSettle();
      expect(rows.any((r) => r.isModified), isFalse);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
  for (final label in ['顺延编号', '设为特典']) {
    testWidgets('批量修改时同一集的两个版本共享目标并保留其他特典 $label', (tester) async {
      final rows = [
        _row('a', 1, episodeId: 'first'),
        _row('b', 3, episodeId: 'next'),
        _row('c', 1, episodeId: 'first'),
      ];
      await _open(tester, rows, episodes, all: true);
      if (label == '顺延编号') {
        await tester.enterText(_field('起始集'), '4');
      }
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(rows.map((r) => r.episodeNumber), [4, 5, 4]);
      expect(
        rows.every(
          (r) =>
              r.category ==
              (label == '顺延编号' ? EpisodeCategory.main : EpisodeCategory.extra),
        ),
        isTrue,
      );
    });
  }
  testWidgets('批量设为正片不会把特典并入已有正片', (tester) async {
    final row = EditableFileMappingRow(
      variant: const MediaVariant(
        id: 's',
        episodeId: 'sp',
        workId: 'w',
        sourceId: 's',
        fileSize: 100,
        fileName: 'sp.mkv',
        relativePath: 'sp.mkv',
      ),
      category: EpisodeCategory.extra,
      seasonNumber: 0,
      episodeNumber: 3,
      extraType: ExtraKind.sp,
      isTmdbSpecial: true,
    );
    await _open(tester, [row], episodes, all: true);
    await tester.tap(find.text('设为正片'));
    await tester.pumpAndSettle();
    expect(row.category, EpisodeCategory.main);
    expect(row.episodeNumber, 4);
    expect(row.isTmdbSpecial, isFalse);
  });
  testWidgets('合并集的多版本共同占据原有跨度，下一集跟在末尾之后', (tester) async {
    final rows = [
      _row('a', 1, episodeId: 'range'),
      _row('b', 1, episodeId: 'range'),
      _row('c', 4, episodeId: 'next'),
    ];
    rows.first.episodeNumberEnd = 3;
    rows[1].episodeNumberEnd = 3;
    await _open(tester, rows, episodes, all: true);
    await tester.enterText(_field('起始集'), '4');
    await tester.tap(find.text('顺延编号'));
    await tester.pumpAndSettle();
    expect(rows.map((r) => r.episodeNumber), [4, 4, 7]);
    expect(rows.map((r) => r.episodeNumberEnd), [6, 6, null]);
    expect(tester.takeException(), isNull);
  });
  testWidgets('先指定具体目标后调整集号能解除旧目标绑定', (tester) async {
    final row = _row('a', 2);
    await _open(tester, [row], episodes, all: true);
    await _choose(tester, '合并版');
    expect(row.targetEpisodeId, 'range');
    await tester.tap(find.text('集数 +1'));
    await tester.pumpAndSettle();
    expect(row.episodeNumber, 2);
    expect(row.episodeNumberEnd, 4);
    expect(row.targetEpisodeId, isNull);
  });
  testWidgets('分集选择器不会按极端集号分配全量选项', (tester) async {
    final row = _row('a', 2);
    await _open(
      tester,
      [row],
      const [
        Episode(
          id: 'max',
          workId: 'w',
          seasonNumber: 1,
          episodeNumber: 0x7fffffffffffffff,
          title: '极端编号',
        ),
      ],
    );
    await _choose(tester, '极端编号');
    expect(row.episodeNumber, 0x7fffffffffffffff);
    expect(row.targetEpisodeId, 'max');
  });
  testWidgets('稀疏大集号既可按片名选取也可按数字指定中间空位', (tester) async {
    final row = _row('m', 4);
    await _open(
      tester,
      [row],
      const [
        Episode(
          id: 'high',
          workId: 'w',
          seasonNumber: 1,
          episodeNumber: 20000,
          title: '末集',
        ),
      ],
    );
    await _choose(tester, '末集');
    expect(row.episodeNumber, 20000);
    await _choose(tester, '13456');
    expect(row.episodeNumber, 13456);
  });
}
