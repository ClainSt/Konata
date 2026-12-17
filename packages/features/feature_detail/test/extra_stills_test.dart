import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import 'support/detail_test_fixtures.dart';

void main() {
  late DetailTestHarness h;
  late WorkDetailController controller;
  late List<FakeSoftwareFrameMpvClient> clients;
  Future<void> Function()? duringEncode;
  const id = WorkId.trusted('one');

  test('短特典的抽帧时间不超出片长', () {
    for (final duration in [0.25, 3.0, 8.5, 12.0]) {
      final times = VideoFrameSamplePlan.buildAutoPriorityTimestamps(duration);
      final candidates = VideoFrameSamplePlan.buildTimestamps(duration, count: 8);
      expect(candidates, hasLength(8));
      expect(candidates, everyElement(inClosedOpenRange(0, duration)));
      expect(times, isNotEmpty);
      expect(times, everyElement(inClosedOpenRange(0, duration)));
    }
  });

  setUp(() async {
    h = await DetailTestHarness.create();
    clients = [];
    duringEncode = null;
    await h.repository.upsertSeriesGroup(
      SeriesGroup(id: 'series', title: '系列', createdAt: DateTime.utc(2025), updatedAt: DateTime.utc(2025)),
    );
    for (final owner in ['one', 'two']) {
      await h.repository.upsertWork(Work(id: owner, title: owner, seriesId: 'series'));
    }
    await h.repository.upsertMediaSource(
      MediaSource(id: 'src', kind: MediaSourceKind.local, label: '测试', location: h.tempRoot.path),
    );
    for (final (index, key) in ['IV01', 'IV02', 'NCOP01', 'official', 'main'].indexed) {
      final owner = key == 'IV02' ? 'two' : 'one';
      final fileName = '$key.mkv';
      File(p.join(h.tempRoot.path, fileName)).writeAsBytesSync(Uint8List(256));
      await h.repository.upsertEpisode(
        Episode(
          id: key,
          title: key,
          workId: owner,
          seasonNumber: key == 'main' ? 1 : 0,
          episodeNumber: index + 1,
          category: key == 'main' ? EpisodeCategory.main : EpisodeCategory.extra,
          extraType: key == 'main'
              ? null
              : key == 'NCOP01'
              ? ExtraKind.ncop
              : ExtraKind.sp,
          stillPath: key == 'official' ? '/official.jpg' : null,
        ),
      );
      await h.repository.upsertMediaVariant(
        MediaVariant(
          id: 'file_$key',
          workId: owner,
          episodeId: key,
          sourceId: 'src',
          assetScope: owner == 'two' ? SupplementaryAssetScope.seriesShared : SupplementaryAssetScope.workExclusive,
          relativePath: fileName,
          fileName: fileName,
          fileSize: 256,
        ),
      );
    }
    controller = h.createController(
      id,
      extractor: MainEpisodeFrameExtractor(
        streamBridge: h.streamBridge,
        gatewayFactory: h.gatewayFactory,
        frameEncoder: (_) async {
          await duringEncode?.call();
          return kMinimalValidPngBytes;
        },
        clientFactory: () {
          final client = FakeSoftwareFrameMpvClient(
            seekDelay: const Duration(milliseconds: 1),
            onEnterSession: () {},
            onExitSession: () {},
          );
          clients.add(client);
          return client;
        },
      ),
    );
    await controller.load();
  });

  Future<List<Episode>> current() => h.repository.getEpisodesByIds(['IV01', 'IV02', 'main', 'official', 'NCOP01']);

  test('勾选的特典复用会话，跨季按原归属写入，跳过正片和已有图，并可在缓存清理后恢复', () async {
    final options = await controller.missingEpisodeStills(controller.bundle!.extraEpisodes);
    expect(options.map((item) => item.episode.id), unorderedEquals(['IV01', 'IV02', 'NCOP01']));
    expect(clients, isEmpty);
    final saved = <String>[];
    await controller.fillSelectedEpisodeStills(
      options.where((item) => item.episode.id.startsWith('IV')).toList(),
      isCancelled: () => false,
      onSaved: saved.add,
    );
    expect(saved, unorderedEquals(['IV01', 'IV02']));
    expect(clients.single.loadedTargets.map(p.basename), unorderedEquals(['IV01.mkv', 'IV02.mkv']));
    final eps = {for (final e in await current()) e.id: e};
    expect(eps['official']!.stillPath, '/official.jpg');
    expect(eps['main']!.stillPath, isNull);
    expect(eps['NCOP01']!.stillPath, isNull);
    for (final key in saved) {
      final ep = eps[key]!;
      expect(ep.workId, key == 'IV01' ? 'one' : 'two');
      expect(File(ep.stillPath!).readAsBytesSync(), kMinimalValidPngBytes);
      expect((await h.repository.findWorkById(ep.workId))!.backdropPath, isNull);
    }
    expect((await controller.missingEpisodeStills(controller.bundle!.extraEpisodes)).single.episode.id, 'NCOP01');
    File(eps['IV02']!.stillPath!).deleteSync();
    final missing = await controller.missingEpisodeStills([eps['IV02']!]);
    expect(missing.single.episode.id, 'IV02');
    await controller.fillSelectedEpisodeStills(missing, isCancelled: () => false, onSaved: saved.add);
    expect(File(eps['IV02']!.stillPath!).readAsBytesSync(), kMinimalValidPngBytes);
    expect(saved.length, 3);
  });

  test('停止抽帧后不继续读取其他特典，不提交在途画面', () async {
    final options = await controller.missingEpisodeStills(controller.bundle!.extraEpisodes);
    var stop = false;
    duringEncode = () async {
      stop = true;
    };
    final saved = <String>[];
    await controller.fillSelectedEpisodeStills(options, isCancelled: () => stop, onSaved: saved.add);
    expect(clients.single.loadedTargets, hasLength(1));
    expect(saved, isEmpty);
    expect((await current()).where((e) => e.stillPath != null).single.id, 'official');
  });

  test('抽帧期间写入的正式剧照不被覆盖', () async {
    final ep = controller.bundle!.extraEpisodes.firstWhere((e) => e.id == 'IV01');
    final options = await controller.missingEpisodeStills([ep]);
    duringEncode = () => h.repository.upsertEpisode(ep.copyWith(stillPath: '/new.png'));
    final saved = <String>[];
    await controller.fillSelectedEpisodeStills(options, isCancelled: () => false, onSaved: saved.add);
    expect(saved, isEmpty);
    expect((await current()).firstWhere((e) => e.id == 'IV01').stillPath, '/new.png');
  });

  test('正片的批量补图仅解码已勾选的正片，不改作品横图', () async {
    final main = controller.bundle!.episodes.singleWhere((e) => e.id == 'main');
    final items = await controller.missingEpisodeStills([main]);
    final saved = <String>[];
    await controller.fillSelectedEpisodeStills(items, isCancelled: () => false, onSaved: saved.add);
    expect(saved, ['main']);
    expect(clients.single.loadedTargets.map(p.basename), ['main.mkv']);
    expect((await h.repository.findWorkById('one'))!.backdropPath, isNull);
    expect(await controller.missingEpisodeStills([main]), isEmpty);
  });

  test('手选帧只写目标分集，已有正式剧照则拒绝覆盖', () async {
    final main = controller.bundle!.episodes.singleWhere((e) => e.id == 'main');
    await controller.pickEpisodeStill(main, (item) async {
      final frames = await controller.episodeCandidates(item, 0, () => false);
      expect(frames, hasLength(8));
      expect((await current()).singleWhere((e) => e.id == 'main').stillPath, isNull);
      expect(await controller.savePickedStill(item, frames.last, () => false), isTrue);
      final picked = controller.bundle!.episodes.singleWhere((e) => e.id == 'main');
      expect(picked.stillPath, contains('_pick_'));
      expect(await controller.missingEpisodeStills([picked]), isEmpty);
      await controller.pickEpisodeStill(picked, (updated) async {
        expect(updated.needsStill, isFalse);
        await h.repository.upsertEpisode(picked.copyWith(stillPath: '/new.png'));
        expect(await controller.savePickedStill(updated, frames.first, () => false), isFalse);
      });
      expect((await current()).singleWhere((e) => e.id == 'main').stillPath, '/new.png');
      expect((await h.repository.findWorkById('one'))!.backdropPath, isNull);
    });
  });

  for (final size in [const Size(360, 740), const Size(1280, 800)]) {
    final mobile = size.width < 600;
    Future<void> open(WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = mobile ? TargetPlatform.android : TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        wrapDetailTestApp(
          dependencies: h.buildDependencies(),
          child: WorkDetailPage(
            workId: id,
            controllerOverride: controller,
            imageLoaderOverride: createStubImageLoader(),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> save(WidgetTester tester, Finder action, String key) async {
      await tester.runAsync(() async {
        await tester.tap(action);
        for (var i = 0; i < 100; i++) {
          if (controller.bundle!.episodes.any((e) => e.id == key && e.stillPath != null)) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(controller.bundle!.episodes.singleWhere((e) => e.id == key).stillPath, isNotNull);
    }

    testWidgets('单集菜单可预览、换批并保存，详情页没有批量入口 $size', (tester) async {
      await open(tester);
      await tester.tap(find.byKey(const ValueKey('detail_tab_extras')));
      await tester.pumpAndSettle();
      expect(find.text('抽帧补图'), findsNothing);
      if (!mobile) {
        await tester.tap(find.byKey(const Key('detail_drawer_view_all_button')));
        await tester.pumpAndSettle();
      }
      final card = find.byKey(ValueKey(mobile ? 'episode_card_IV01' : 'full_list_episode_IV01'));
      await tester.ensureVisible(card);
      if (mobile) {
        await tester.longPress(card);
      } else {
        await tester.tapAt(tester.getCenter(card), buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
      }
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('episode_menu_fill_still')));
      Future<void> waitForPicker() async {
        for (var i = 0; i < 50; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          if (find.text('换一批').evaluate().isNotEmpty) break;
        }
        expect(find.text('换一批'), findsOneWidget);
        await tester.pumpAndSettle();
      }

      await waitForPicker();
      await tester.tap(find.text('换一批'));
      await waitForPicker();
      expect(clients, hasLength(2));
      expect(clients.expand((c) => c.loadedTargets).map(p.basename), ['IV01.mkv', 'IV01.mkv']);
      final chosen = find.byKey(const ValueKey('still_frame_1'));
      await tester.tap(chosen);
      await tester.pumpAndSettle();
      expect(find.descendant(of: chosen, matching: find.text('已选')), findsOneWidget);
      expect(tester.widget<EpisodeDrawerCard>(card).episode.stillPath, isNull);
      await save(tester, find.text('设为缩略图'), 'IV01');
      expect(find.text('设为缩略图'), findsNothing);
      expect(tester.widget<EpisodeDrawerCard>(card).episode.stillPath, contains('_pick_'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('完整列表按正片、特典和搜索结果就地勾选，仅确认后读取视频 $size', (tester) async {
      await open(tester);
      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      final button = find.byKey(const Key('detail_fill_stills'));
      expect(button, findsNothing);
      await tap(find.byKey(const ValueKey('detail_tab_episodes')));
      await tap(find.byKey(const Key('detail_drawer_view_all_button')));
      final list = find.byType(DetailFullListDialog);
      final main = find.byKey(const ValueKey('full_list_episode_main'));
      await tap(button);
      expect(find.text('全选'), findsOneWidget);
      await tap(main);
      expect(find.text('取消全选'), findsOneWidget);
      await tap(find.text('取消全选'));
      expect(find.text('抽帧补图 (0)'), findsOneWidget);
      await tap(find.byKey(const Key('detail_cancel_stills')));
      expect(clients, isEmpty);
      await tap(find.descendant(of: list, matching: find.byKey(const ValueKey('detail_tab_extras'))));
      await tap(find.descendant(of: list, matching: find.textContaining('特别篇与花絮')));
      await tap(button);
      await tap(find.byKey(const ValueKey('full_list_episode_IV01')));
      expect(find.text('抽帧补图 (1)'), findsOneWidget);
      await tap(find.text('全选'));
      expect(find.text('抽帧补图 (2)'), findsOneWidget);
      expect(tester.getCenter(find.text('取消全选')).dx, lessThan(tester.getCenter(find.text('抽帧补图 (2)')).dx));
      await tester.enterText(find.descendant(of: list, matching: find.byType(EditableText)), 'IV02');
      await tester.pumpAndSettle();
      await tap(button);
      await tap(find.text('全选'));
      expect(find.text('抽帧补图 (1)'), findsOneWidget);
      expect(clients, isEmpty);
      await save(tester, find.text('抽帧补图 (1)'), 'IV02');
      final card = find.byKey(const ValueKey('full_list_episode_IV02'));
      expect(tester.widget<EpisodeDrawerCard>(card).episode.stillPath, isNotNull);
      expect(clients.single.loadedTargets.map(p.basename), ['IV02.mkv']);
      expect(tester.takeException(), isNull);
    });
  }
}
