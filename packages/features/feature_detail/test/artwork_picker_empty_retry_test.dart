import 'dart:async';
import 'dart:convert';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _subject = 1606;
const _id = WorkId.trusted('artwork-empty-retry');
const _cover = 'https://lain.bgm.tv/pic/cover/l/test.jpg';
const _manual = 'https://invalid.example/manual.png';

final _dialog = find.byType(WorkArtworkPickerDialog);

Finder _inside(Finder target) => find.descendant(of: _dialog, matching: target);

Finder get _retry => _inside(find.widgetWithText(KonataPillButton, '重新加载候选'));

Finder get _field => _inside(find.byType(EditableText));

String _path(WidgetTester tester) =>
    tester.widget<EditableText>(_field).controller.text;

/// 使用真实控制器和候选服务，网络端口只返回本测试控制的条目响应。
final class _Fixture {
  final requests = <Completer<KonataHttpResponse>>[];

  Future<KonataHttpResponse> respond(String method, Uri uri) {
    if (method == 'GET' &&
        uri.host == 'api.bgm.tv' &&
        uri.path == '/v0/subjects/$_subject') {
      final pending = Completer<KonataHttpResponse>();
      requests.add(pending);
      return pending.future;
    }
    return Future.value(KonataHttpResponse.text('{}', statusCode: 404));
  }

  void empty(int index) {
    requests[index].complete(KonataHttpResponse.text('{}', statusCode: 503));
  }

  void candidate(int index) {
    requests[index].complete(
      KonataHttpResponse.text(
        jsonEncode({
          'id': _subject,
          'name': '封面候选夹具',
          'images': {'large': _cover},
        }),
      ),
    );
  }

  Future<void> open(
    WidgetTester tester, {
    Size size = const Size(1280, 900),
  }) async {
    final (harness, controller) = (await tester.runAsync(() async {
      final harness = await DetailTestHarness.create(httpHandler: respond);
      await harness.repository.upsertWork(
        Work(
          id: _id.value,
          title: '匿名作品',
          bangumiId: _subject,
          metadataLocked: true,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      final controller = harness.createController(_id);
      await controller.load();
      return (harness, controller);
    }))!;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      wrapDetailTestApp(
        materialHost: true,
        dependencies: harness.buildDependencies(),
        child: WorkDetailPage(
          workId: _id,
          controllerOverride: controller,
          imageLoaderOverride: createStubImageLoader(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await tester.tap(find.byKey(const Key('detail_gear_menu_button')));
    await tester.pumpAndSettle();
    final menu = find.text('编辑封面海报');
    await tester.ensureVisible(menu);
    await tester.pumpAndSettle();
    await tester.tap(menu.hitTestable());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(_dialog, findsOneWidget);
    expect(requests, hasLength(1));
    empty(0);
    await tester.pumpAndSettle();
  }
}

void main() {
  for (final (name, size) in const [
    ('常规视口', Size(1280, 900)),
    ('短窄视口 520×390', Size(520, 390)),
  ]) {
    testWidgets('空候选显示中性状态，重试和本地入口仍可到达：$name', (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester, size: size);
      expect(_inside(find.text('TMDB 官方候选图集 (0)')), findsNothing);
      expect(_inside(find.text('暂无在线候选图片')), findsOneWidget);
      expect(fixture.requests, hasLength(1));
      for (final entry in [_field, _inside(find.text('本地图片')), _retry]) {
        await tester.ensureVisible(entry);
        await tester.pumpAndSettle();
        expect(entry.hitTestable(), findsOneWidget);
      }
      await tester.tap(_retry.hitTestable());
      await tester.pump();
      expect(fixture.requests, hasLength(2));
      fixture.empty(1);
      await tester.pumpAndSettle();
      expect(_inside(find.text('暂无在线候选图片')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('同帧重复点击只加载一次，返回真实服务候选且不清空手动路径', (tester) async {
    final fixture = _Fixture();
    await fixture.open(tester);
    await tester.enterText(_field, _manual);
    await tester.pumpAndSettle();
    expect(_retry.hitTestable(), findsOneWidget);
    await tester.tap(_retry);
    await tester.tap(_retry);
    await tester.pump();
    expect(fixture.requests, hasLength(2));
    expect(_retry, findsNothing);
    expect(_inside(find.text('本地图片')).hitTestable(), findsOneWidget);
    expect(_path(tester), _manual);
    fixture.candidate(1);
    await tester.pumpAndSettle();
    expect(_inside(find.text('Bangumi 官方候选图片 (1)')), findsOneWidget);
    expect(_inside(find.byKey(const ValueKey(_cover))), findsOneWidget);
    expect(_retry, findsNothing);
    expect(_path(tester), _manual);
    expect(_inside(find.text('本地图片')).hitTestable(), findsOneWidget);
    await tester.tap(_inside(find.byKey(const ValueKey(_cover))));
    await tester.pumpAndSettle();
    expect(_path(tester), _cover);
    expect(fixture.requests, hasLength(2));
  });

  testWidgets('重复请求仍无候选时只等待下次人工动作，不自动重试', (tester) async {
    final fixture = _Fixture();
    await fixture.open(tester);
    await tester.tap(_retry);
    await tester.pump();
    expect(fixture.requests, hasLength(2));
    fixture.empty(1);
    await tester.pumpAndSettle();
    expect(_retry.hitTestable(), findsOneWidget);
    expect(_inside(find.text('暂无在线候选图片')), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(fixture.requests, hasLength(2));
  });

  for (final respondDuringPop in [false, true]) {
    final phase = respondDuringPop ? '关闭动画中' : '完全退出后';
    testWidgets('$phase返回的候选不更新已退出的弹窗', (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester);
      await tester.tap(_retry);
      await tester.pump();
      expect(fixture.requests, hasLength(2));
      final state = tester.state(_dialog);
      await tester.tap(_inside(find.text('取消')));
      if (respondDuringPop) {
        await tester.pump();
        expect(state.mounted, isTrue, reason: '应在退场动画完成前送达');
        fixture.candidate(1);
        await tester.pump();
        expect(state.mounted, isTrue, reason: '响应必须在状态仍存活时处理');
        expect(
          find.text('Bangumi 官方候选图片 (1)', skipOffstage: false),
          findsNothing,
        );
      } else {
        await tester.pumpAndSettle();
        expect(state.mounted, isFalse);
        expect(_dialog, findsNothing);
        fixture.candidate(1);
      }
      await tester.pumpAndSettle();
      expect(state.mounted, isFalse);
      expect(_dialog, findsNothing);
      expect(tester.takeException(), isNull);
      expect(fixture.requests, hasLength(2));
    });
  }
}
