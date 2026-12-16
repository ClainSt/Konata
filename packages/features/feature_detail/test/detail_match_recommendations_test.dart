import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _sizes = [Size(1440, 900), Size(1024, 700), Size(1180, 820), Size(390, 780), Size(780, 390)];

Future<DetailTestHarness> _open(
  WidgetTester tester,
  HttpTestHandler handler, {
  Size size = const Size(1440, 900),
  bool recommended = false,
  String? state,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final (h, ctrl, bundle) = (await tester.runAsync(() async {
    final h = await DetailTestHarness.create(httpHandler: handler);
    final repo = h.repository;
    if (state != null) {
      final work = Work(
        id: 'item',
        title: '已入库作品',
        tmdbId: state == '待补充' ? null : 42,
        tmdbMediaType: state == '待补充' ? null : TmdbMediaType.tv,
        bangumiId: state == '待补充' ? 457 : null,
        scrapeStatus: state == '待复核' ? ScrapeStatus.needsReview : ScrapeStatus.matched,
      );
      await repo.upsertWork(work);
      await repo.saveScrapeCandidates(work.id, [
        ScrapeCandidateSummary(
          workId: 'item',
          tmdbId: state == '同一条目' || state == '同号电影' ? 42 : 70,
          mediaType: state == '同号电影' ? TmdbMediaType.movie : TmdbMediaType.tv,
          title: '先前候选',
          score: 85,
          rank: 1,
        ),
      ]);
    } else {
      const work = Work(id: 'item', title: '原作品', scrapeStatus: ScrapeStatus.needsReview);
      await repo.upsertWork(work);
      if (recommended) {
        await repo.saveScrapeCandidates(work.id, const [
          ScrapeCandidateSummary(
            workId: 'item',
            tmdbId: 70,
            mediaType: TmdbMediaType.tv,
            title: '最初推荐',
            score: 85,
            rank: 1,
          ),
        ]);
      }
    }
    final ctrl = h.createController(
      const WorkId.trusted('item'),
      platform: size.width == 1180
          ? KonataPlatform.androidTablet
          : size.width >= 1000
          ? KonataPlatform.windows
          : KonataPlatform.androidPhone,
    );
    final bundle = (await ctrl.load())!;
    await ReleaseGroups.prepare();
    return (h, ctrl, bundle);
  }))!;
  await tester.pumpWidget(
    wrapDetailTestApp(
      child: Builder(
        builder: (context) => Center(
          child: KonataPillButton.primary(
            label: '打开',
            onPressed: () async {
              await showKonataGlassDialog<bool>(
                context: context,
                builder: (_) =>
                    ManualMatchDialog(controller: ctrl, bundle: bundle, imageLoader: createStubImageLoader()),
              );
            },
          ),
        ),
      ),
    ),
  );
  await _tap(tester, '打开');
  return h;
}

Future<void> _tap(WidgetTester tester, String label, {bool pending = false}) async {
  final found = find.text(label);
  expect(found, findsOneWidget);
  await tester.ensureVisible(found);
  await tester.tap(found);
  if (pending) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  } else {
    await tester.pumpAndSettle();
  }
}

KonataHttpResponse _ok(String data) => KonataHttpResponse.text(data, statusCode: 200);

KonataHttpResponse _response(String method, Uri uri) {
  if (uri.path.endsWith('/search/subjects')) {
    return _ok('{"data":[{"id":11,"name":"新番组","type":2}]}');
  }
  if (uri.path.endsWith('/search/tv')) {
    return _ok('{"results":[{"id":70,"name":"新结果","first_air_date":"2025-01-01"}]}');
  }
  if (uri.path.endsWith('/tv/70')) {
    return _ok('{"id":70,"name":"新剧集","seasons":[{"season_number":1,"name":"正片","episode_count":12}]}');
  }
  return _ok('{"results":[]}');
}

Future<void> _hybrid(WidgetTester tester) async {
  await _tap(tester, '双源混合');
  await _tap(tester, '搜 Bangumi');
  await _tap(tester, '选定 BGM');
}

void main() {
  for (final hybrid in [false, true]) {
    testWidgets('提交${hybrid ? "双源" : "番组"}绑定前原作品被修改，旧弹窗不能覆盖新版本', (tester) async {
      var requests = 0;
      final h = await _open(tester, (method, uri) {
        requests++;
        return _response(method, uri);
      }, recommended: true);
      if (hybrid) {
        await _hybrid(tester);
        await _tap(tester, '搜 TMDB');
        await _tap(tester, '选择作为底图源');
      } else {
        await _tap(tester, 'Bangumi');
        await _tap(tester, '搜索 Bangumi');
      }
      final before = requests;
      final repo = h.repository;
      final current = (await repo.findWorkById('item'))!;
      await repo.upsertWork(current.copyWith(title: '另一窗口改名', metadataLocked: true));
      await _tap(tester, hybrid ? '确认双源混合绑定' : '绑定纯 BGM');
      expect(requests, before);
      final saved = (await repo.findWorkById('item'))!;
      expect(saved.title, '另一窗口改名');
      expect(saved.metadataLocked, isTrue);
      expect(saved.bangumiId, isNull);
      expect((await repo.getScrapeCandidates('item')).single.tmdbId, 70);
      expect(find.byType(ManualMatchDialog), findsOneWidget);
      expect(find.textContaining('作品或候选已变化'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });
  }
  for (final field in ['直接编号', '搜索母系列', '起始集', '搜索标题', '搜索番组']) {
    testWidgets('手机横屏键盘弹出和收起时保留$field输入和焦点', (tester) async {
      await _open(tester, _response, size: const Size(780, 390));
      if (field == '起始集' || field == '搜索母系列') {
        await _hybrid(tester);
        await _tap(tester, '搜 TMDB');
        await _tap(tester, '选择作为底图源');
      } else if (field == '搜索番组') {
        await _tap(tester, '双源混合');
      }
      final text = field == '直接编号'
          ? ''
          : field == '起始集'
          ? '1'
          : '原作品';
      final input = find.byWidgetPredicate((w) => w is EditableText && w.controller.text == text);
      expect(input, findsOneWidget);
      await tester.ensureVisible(input);
      await tester.showKeyboard(input);
      await tester.pumpAndSettle();
      final controller = tester.widget<EditableText>(input).controller;
      final same = find.byWidgetPredicate((w) => w is EditableText && identical(w.controller, controller));
      for (final height in [205.0, 260.0, 0.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: height);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(same, findsOneWidget);
        expect(tester.widget<EditableText>(same).focusNode.hasFocus, isTrue);
        expect(tester.getBottomLeft(same).dy, lessThanOrEqualTo(390 - height + 1));
        await tester.enterText(same, '128');
        await tester.pump();
        expect(controller.text, '128');
      }
    });
  }

  for (final bgm in [false, true]) {
    testWidgets('修改${bgm ? "番组" : "剧集"}关键词立即允许新搜索，旧请求最后返回不覆盖', (tester) async {
      final gate = Completer<KonataHttpResponse>();
      var reached = false;
      await _open(tester, (method, uri) {
        if (!reached && uri.path.endsWith(bgm ? '/search/subjects' : '/search/tv')) {
          reached = true;
          return gate.future;
        }
        return _response(method, uri);
      });
      if (bgm) await _tap(tester, 'Bangumi');
      final button = bgm ? '搜索 Bangumi' : '搜索';
      await _tap(tester, button, pending: true);
      expect(reached, isTrue);
      await tester.enterText(find.byType(EditableText).first, '新的作品');
      await tester.pump();
      final enabled = find.text(button).evaluate().isNotEmpty;
      if (enabled) await _tap(tester, button, pending: true);
      gate.complete(_ok(bgm ? '{"data":[{"id":89,"name":"旧番组","type":2}]}' : '{"results":[{"id":89,"name":"旧剧集"}]}'));
      await tester.pumpAndSettle();
      expect(enabled, isTrue);
      expect(find.text(bgm ? '新番组' : '新结果'), findsOneWidget);
      expect(find.text(bgm ? '旧番组' : '旧剧集'), findsNothing);
    });
  }

  testWidgets('普通与双源匹配各自保留关键词和已搜索结果', (tester) async {
    await _open(tester, _response, recommended: true);
    await tester.enterText(find.byType(EditableText).first, '别的作品');
    await tester.pump();
    expect(find.text('最初推荐'), findsNothing);
    await _tap(tester, '搜索');
    expect(find.text('新结果'), findsOneWidget);
    await _hybrid(tester);
    expect(find.text('新结果'), findsNothing);
    await _tap(tester, 'TMDB');
    expect(find.text('新结果'), findsOneWidget);
  });

  testWidgets('重选番组后丢弃之前正在加载的母系列详情', (tester) async {
    final gate = Completer<KonataHttpResponse>();
    var reached = false;
    await _open(tester, (method, uri) {
      if (uri.path.endsWith('/tv/70')) {
        reached = true;
        return gate.future;
      }
      return _response(method, uri);
    });
    await _hybrid(tester);
    await _tap(tester, '搜 TMDB');
    await _tap(tester, '选择作为底图源', pending: true);
    expect(reached, isTrue);
    await _tap(tester, '重选 BGM', pending: true);
    gate.complete(_ok('{"id":70,"name":"旧剧集","seasons":[]}'));
    await tester.pumpAndSettle();
    expect(find.textContaining('旧剧集'), findsNothing);
    expect(find.textContaining('母系列：未选择'), findsOneWidget);
  });

  for (final size in _sizes) {
    testWidgets('已选底图源后改关键词不允许继续提交旧选择 $size', (tester) async {
      await _open(tester, _response, size: size);
      await _hybrid(tester);
      await _tap(tester, '搜 TMDB');
      await _tap(tester, '选择作为底图源');
      expect(tester.takeException(), isNull);
      expect(find.textContaining('母系列：新剧集'), findsOneWidget);
      final input = find.byWidgetPredicate((w) => w is EditableText && w.controller.text == '原作品');
      await tester.enterText(input, '新关键词');
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('母系列：未选择'), findsOneWidget);
      final confirm = find.ancestor(of: find.text('确认双源混合绑定'), matching: find.byType(KonataPillButton));
      expect(tester.widget<KonataPillButton>(confirm).onPressed, isNull);
    });
  }
  for (final size in _sizes) {
    for (final state in ['已匹配', '待复核', '待补充', '同一条目', '同号电影']) {
      testWidgets('手动匹配按 TMDB 绑定状态过滤过期推荐 $state $size', (tester) async {
        await _open(tester, _response, size: size, state: state);
        if (state == '待补充') {
          await tester.tap(find.text('TMDB'));
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull);
        expect(find.text('先前候选'), (state == '已匹配' || state == '同号电影') ? findsNothing : findsOneWidget);
      });
    }
  }
}
