import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  late DetailTestHarness h;
  late WorkDetailController c;
  late StorageScrapeRepository repo;
  late List<String> notifications;
  const w = 'edited';
  const other = 'another';

  setUp(() async {
    h = await DetailTestHarness.create();
    repo = h.repository;
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'fixture',
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/AuditOnly',
      ),
    );
    await repo.upsertSeriesGroup(
      SeriesGroup(
        id: 'group',
        title: '系列',
        createdAt: DateTime.utc(2025),
        updatedAt: DateTime.utc(2025),
      ),
    );
    for (final (id, season) in [(w, 1), (other, 2), ('outsider', 3)]) {
      await repo.upsertWork(
        Work(
          id: id,
          title: id,
          seriesId: season == 3 ? null : 'group',
          seriesOrder: season,
          matchedSeason: season,
          tmdbId: 19,
          tmdbMediaType: TmdbMediaType.tv,
          bangumiId: 70 + season,
          bangumiScore: 8,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
    }
    for (final (id, num, owner) in [
      ('v1', 1, w),
      ('v2', 2, w),
      ('extra', 3, w),
      ('sibling', 4, other),
      ('range', 5, w),
    ]) {
      final extra = id == 'extra' || id == 'sibling';
      await repo.upsertEpisode(
        Episode(
          id: 'ep-$id',
          workId: owner,
          seasonNumber: extra ? 0 : 1,
          episodeNumber: num,
          episodeNumberEnd: id == 'range' ? 7 : null,
          category: extra ? EpisodeCategory.extra : EpisodeCategory.main,
          extraType: extra ? ExtraKind.sp : null,
        ),
      );
      await repo.upsertMediaVariant(
        MediaVariant(
          id: id,
          workId: owner,
          episodeId: 'ep-$id',
          sourceId: 'fixture',
          relativePath: '$owner/$id.mkv',
          fileName: '$id.mkv',
          fileSize: 123,
          assetScope: extra
              ? SupplementaryAssetScope.seriesShared
              : SupplementaryAssetScope.workExclusive,
        ),
      );
    }
    c = h.createController(const WorkId.trusted(w));
    await c.load();
    notifications = [];
    final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(
      (event) => notifications.add(event.workId.value),
    );
    addTearDown(sub.cancel);
  });

  EpisodeFileMappingEdit map(String id, int n) => EpisodeFileMappingEdit(
    variantId: id,
    category: EpisodeCategory.main,
    seasonNumber: 1,
    episodeNumber: n,
  );
  SupplementaryScopeEdit move(String id, String target) =>
      SupplementaryScopeEdit(
        variantId: id,
        scope: SupplementaryAssetScope.workExclusive,
        targetWorkId: target,
      );

  void reject(String variantId) {
    h.databases.library.engine.execute("""
      CREATE TRIGGER fail_manual BEFORE UPDATE ON media_variants
      WHEN NEW.id = '$variantId'
      BEGIN SELECT RAISE(ABORT, 'manual test failure'); END;
    """);
  }

  Future<void> unchanged({List<String> addedEpisodes = const []}) async {
    final work = (await repo.findWorkById(w))!;
    expect(work.title, w);
    expect(work.isManualLocked, isFalse);
    expect(
      (await repo.getEpisodesByWork(w)).map((e) => e.id),
      unorderedEquals([
        'ep-v1',
        'ep-v2',
        'ep-extra',
        'ep-range',
        ...addedEpisodes,
      ]),
    );
    for (final v in await repo.getVariantsByWork(w)) {
      expect(v.episodeId, 'ep-${v.id}');
      expect(v.mappingLocked, isFalse);
    }
    expect(notifications, isEmpty);
  }

  test('第二个映射写入失败，第一项和新建分集一并撤回', () async {
    reject('v2');
    await expectLater(
      c.saveEpisodeMappings([map('v1', 8), map('v2', 9)]),
      throwsA(
        predicate<Object>(
          (err) => err.toString().contains('manual test failure'),
        ),
      ),
    );
    await unchanged();
  });
  test('文件丢失时不提交其他映射', () async {
    await expectLater(
      c.saveEpisodeMappings([map('v1', 8), map('gone', 9)]),
      throwsStateError,
    );
    await unchanged();
  });
  test('来自其他季度的共享视频不能按本季重编号', () async {
    await expectLater(
      c.saveEpisodeMappings([map('sibling', 8)]),
      throwsStateError,
    );
    await unchanged();
  });
  test('普通视频不能从作用域面板转移给其他季度', () async {
    await expectLater(
      c.updateSupplementaryScopes([move('v1', other)]),
      throwsStateError,
    );
    await unchanged();
  });
  for (final id in ['outsider', 'deleted']) {
    test('作用域归属不再有效时保留原特典 $id', () async {
      await expectLater(
        c.updateSupplementaryScopes([move('extra', id)]),
        throwsStateError,
      );
      await unchanged();
    });
  }
  test('不能在其他系列接管本作品的文件后继续修改它', () async {
    final v = (await repo.findVariantById('extra'))!;
    await repo.upsertMediaVariant(
      v.copyWith(workId: other, episodeId: 'ep-sibling'),
    );
    await expectLater(
      c.updateSupplementaryScopes([move('extra', w)]),
      throwsStateError,
    );
    expect((await repo.findVariantById('extra'))!.workId, other);
  });
  test('同批重复编辑同一文件不能按最后一次静默覆盖', () async {
    await expectLater(
      c.saveEpisodeMappings([map('v1', 8), map('v1', 9)]),
      throwsStateError,
    );
    await unchanged();
  });
  for (final choice in ['特典 · ', '合并版本', '第二季第一集']) {
    testWidgets('在映射弹窗中选中明确的目标并保存 $choice', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final original = c.bundle!.episodes.singleWhere(
        (e) => e.id == 'ep-range',
      );
      await repo.upsertEpisode(original.copyWith(title: '合并版本'));
      await repo.upsertEpisode(
        const Episode(
          id: 'season2',
          workId: w,
          seasonNumber: 2,
          episodeNumber: 1,
          title: '第二季第一集',
        ),
      );
      await c.load();
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Builder(
            builder: (context) => Center(
              child: KonataPillButton.primary(
                label: '打开编辑',
                onPressed: () => showKonataGlassDialog<bool>(
                  context: context,
                  builder: (_) => WorkManualEditDialog(
                    controller: c,
                    bundle: c.bundle!,
                    imageLoader: createStubImageLoader(),
                    initialSection: WorkManualEditSection.mappings,
                    initialMappingEpisodeId: 'ep-v1',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开编辑'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(EpisodeSlotPickerButton).first);
      await tester.pumpAndSettle();
      final query = find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is KonataSoftTextField && w.hintText == '搜索集数、标题或特典...',
        ),
        matching: find.byType(EditableText),
      );
      await tester.enterText(query, choice);
      await tester.pumpAndSettle();
      final option = find.descendant(
        of: find.byType(KonataPopoverOptionTile),
        matching: find.textContaining(choice),
      );
      expect(option, findsOneWidget);
      await tester.tap(option);
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并锁定变更'));
      await tester.pumpAndSettle();
      expect(find.byType(FileMappingPanel), findsNothing);
      final saved = (await repo.findVariantById('v1'))!;
      final ep = (await repo.getEpisodesByWork(
        w,
      )).singleWhere((e) => e.id == saved.episodeId);
      if (choice == '特典 · ') {
        expect(ep.category, EpisodeCategory.extra);
        expect(ep.episodeNumber, 4);
        expect(ep.extraType, ExtraKind.sp);
      } else {
        expect(ep.id, choice == '合并版本' ? 'ep-range' : 'season2');
      }
      expect((await repo.findVariantById('extra'))!.episodeId, 'ep-extra');
      expect(tester.takeException(), isNull);
    });
  }
  for (final label in ['顺延编号', '集数 +1']) {
    testWidgets('合并集批量改号仍然覆盖全部原始集数 $label', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Builder(
            builder: (context) => Center(
              child: KonataPillButton.primary(
                label: '打开编辑',
                onPressed: () => showKonataGlassDialog<bool>(
                  context: context,
                  builder: (_) => WorkManualEditDialog(
                    controller: c,
                    bundle: c.bundle!,
                    imageLoader: createStubImageLoader(),
                    initialSection: WorkManualEditSection.mappings,
                    initialMappingEpisodeId: 'ep-range',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开编辑'));
      await tester.pumpAndSettle();
      if (label == '顺延编号') {
        final query = find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is KonataSoftTextField && w.hintText == '起始集',
          ),
          matching: find.byType(EditableText),
        );
        await tester.enterText(query, '8');
      }
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并锁定变更'));
      await tester.pumpAndSettle();
      expect(find.byType(FileMappingPanel), findsNothing);
      final saved = (await repo.findVariantById('range'))!;
      final ep = (await repo.getEpisodesByWork(
        w,
      )).singleWhere((e) => e.id == saved.episodeId);
      expect(ep.episodeNumber, label == '顺延编号' ? 8 : 6);
      expect(ep.episodeNumberEnd, label == '顺延编号' ? 10 : 8);
      expect(tester.takeException(), isNull);
    });
  }
  test('目标改号后不能悄悄改用其他同号分集', () async {
    final target = c.bundle!.episodes.singleWhere((ep) => ep.id == 'ep-v2');
    await repo.upsertEpisode(target.copyWith(episodeNumber: 10));
    await repo.upsertEpisode(
      const Episode(
        id: 'other-2',
        workId: w,
        seasonNumber: 1,
        episodeNumber: 2,
      ),
    );
    await expectLater(
      c.saveEpisodeMappings(const [
        EpisodeFileMappingEdit(
          variantId: 'v1',
          category: EpisodeCategory.main,
          seasonNumber: 1,
          episodeNumber: 2,
          target: (id: 'ep-v2', end: null),
        ),
      ]),
      throwsStateError,
    );
    await unchanged(addedEpisodes: ['other-2']);
    expect(
      (await repo.getEpisodesByWork(
        w,
      )).singleWhere((ep) => ep.id == 'ep-v2').episodeNumber,
      10,
    );
  });
  test('相同季号和集号的多条记录可按用户明确选择区分', () async {
    await repo.upsertEpisode(
      const Episode(id: 'chosen', workId: w, seasonNumber: 1, episodeNumber: 2),
    );
    await c.load();
    await c.saveEpisodeMappings(const [
      EpisodeFileMappingEdit(
        variantId: 'v1',
        category: EpisodeCategory.main,
        seasonNumber: 1,
        episodeNumber: 2,
        target: (id: 'chosen', end: null),
      ),
    ]);
    expect((await repo.findVariantById('v1'))!.episodeId, 'chosen');
    expect((await repo.findVariantById('v2'))!.episodeId, 'ep-v2');
  });
  test('选择季零的正片时不与同号的特别篇混淆', () async {
    await repo.upsertEpisode(
      const Episode(id: 'main-0', workId: w, seasonNumber: 0, episodeNumber: 3),
    );
    await c.load();
    await c.saveEpisodeMappings(const [
      EpisodeFileMappingEdit(
        variantId: 'v1',
        category: EpisodeCategory.main,
        seasonNumber: 0,
        episodeNumber: 3,
        target: (id: 'main-0', end: null),
      ),
    ]);
    expect((await repo.findVariantById('v1'))!.episodeId, 'main-0');
    expect((await repo.findVariantById('extra'))!.episodeId, 'ep-extra');
  });
  test('明确选同号单集可将合并集改为单集', () async {
    await c.saveEpisodeMappings(const [
      EpisodeFileMappingEdit(
        variantId: 'range',
        category: EpisodeCategory.main,
        seasonNumber: 1,
        episodeNumber: 5,
        target: (id: null, end: null),
      ),
    ]);
    final v = (await repo.findVariantById('range'))!;
    expect(v.episodeId, isNot('ep-range'));
    expect(
      (await repo.getEpisodesByWork(
        w,
      )).singleWhere((e) => e.id == v.episodeId).episodeNumberEnd,
      isNull,
    );
  });
  test('本作原有分集改号仍占用原始主键时分配新标识', () async {
    final id = ScrapeWorkPersister.deterministicId('$w::main:1:8:');
    await repo.upsertEpisode(
      Episode(
        id: id,
        workId: w,
        seasonNumber: 1,
        episodeNumber: 17,
        title: '改号前已有',
      ),
    );
    await c.load();
    await c.saveEpisodeMappings([map('v1', 8)]);
    final eps = await repo.getEpisodesByWork(w);
    final v = (await repo.findVariantById('v1'))!;
    expect(v.episodeId, isNot(id));
    expect(eps.singleWhere((ep) => ep.id == id).title, '改号前已有');
    expect(eps.singleWhere((ep) => ep.id == v.episodeId).episodeNumber, 8);
  });
  test('单集编辑不能合入相同起始集的合并集', () async {
    await c.saveEpisodeMappings([map('v1', 5)]);
    final variant = (await repo.findVariantById('v1'))!;
    final eps = await repo.getEpisodesByWork(w);
    expect(variant.episodeId, isNot('ep-range'));
    expect(
      eps.singleWhere((e) => e.id == variant.episodeId).episodeNumberEnd,
      isNull,
    );
    expect(eps.singleWhere((e) => e.id == 'ep-range').episodeNumberEnd, 7);
  });
  test('两条同号且不同身份的目标分集不能随机选中一条', () async {
    await repo.upsertEpisode(
      const Episode(id: 'second', workId: w, seasonNumber: 1, episodeNumber: 2),
    );
    await c.load();
    await expectLater(c.saveEpisodeMappings([map('v1', 2)]), throwsStateError);
    expect((await repo.findVariantById('v1'))!.episodeId, 'ep-v1');
  });
  test('手动映射的目标主键已被别的作品使用时保护原条目', () async {
    final id = ScrapeWorkPersister.deterministicId('$w::main:1:8:');
    await repo.upsertEpisode(
      Episode(
        id: id,
        workId: other,
        seasonNumber: 2,
        episodeNumber: 17,
        title: '他作',
      ),
    );
    await expectLater(c.saveEpisodeMappings([map('v1', 8)]), throwsStateError);
    expect(
      (await repo.getEpisodesByWork(
        other,
      )).singleWhere((e) => e.id == id).title,
      '他作',
    );
    await unchanged();
  });
  test('打开编辑时的路径已被替换，不能把原有映射写给新文件', () async {
    final v = (await repo.findVariantById('v1'))!;
    await repo.upsertMediaVariant(v.copyWith(relativePath: 'other/new.mkv'));
    await expectLater(c.saveEpisodeMappings([map('v1', 8)]), throwsStateError);
    await unchanged();
  });
  test('用户编辑时后台改绑的作品不会收到原作品的手工锁', () async {
    final initial = c.bundle!.work;
    await repo.upsertWork(initial.copyWith(tmdbId: 857));
    await expectLater(
      c.updateWorkManualMetadata(title: '旧草稿'),
      throwsStateError,
    );
    await unchanged();
  });
  const WorkMetadataEdit details = (
    title: '新标题',
    originalTitle: null,
    year: 2023,
    overview: '新简介',
    lockMetadata: true,
  );

  Future<void> submit(WorkDetailBundle expected) => c.saveManualEdits(
    expected: expected,
    metadata: details,
    mappings: [map('v1', 8), map('v2', 8)],
    scopes: [move('extra', other)],
  );

  test('最后一步特典迁移失败，文字、锁与分集都撤回且不通知', () async {
    final original = c.bundle!;
    reject('extra');
    await expectLater(
      submit(original),
      throwsA(
        predicate<Object>(
          (err) => err.toString().contains('manual test failure'),
        ),
      ),
    );
    await unchanged();
    expect((await repo.getEpisodesByWork(other)).single.id, 'ep-sibling');
    expect((await repo.findVariantById('extra'))!.workId, w);
    expect(c.bundle, same(original));
  });

  test('三个分区统一保存并只通知各受影响作品一次，保留等待时补充的评分', () async {
    final before = c.bundle!;
    final ticks = <Set<String>>[];
    await repo.upsertWork(
      before.work.copyWith(
        bangumiScore: 9,
        posterPath: 'https://example.org/p.jpg',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final sub = h.databases.library.engine.changeBus.stream.listen(ticks.add);
    addTearDown(sub.cancel);
    await submit(before);
    await Future<void>.delayed(Duration.zero);
    expect(notifications, unorderedEquals([w, other]));
    expect(ticks.single, containsAll(['episodes', 'media_variants', 'works']));
    final loaded = c.bundle!;
    expect(loaded.work.title, '新标题');
    expect(loaded.work.year, 2023);
    expect(loaded.work.bangumiScore, 9);
    expect(loaded.work.posterPath, 'https://example.org/p.jpg');
    expect(loaded.work.metadataLocked, isTrue);
    final a = (await repo.findVariantById('v1'))!;
    final b = (await repo.findVariantById('v2'))!;
    expect(a.episodeId, b.episodeId);
    expect(a.mappingLocked && b.mappingLocked, isTrue);
    expect(
      loaded.episodes.singleWhere((e) => e.id == a.episodeId).episodeNumber,
      8,
    );
    expect((await repo.findVariantById('extra'))!.workId, other);
    expect(loaded.variants.any((v) => v.id == 'extra'), isFalse);
  });

  test('刷新控制器后仍按打开弹窗时的旧草稿检查冲突', () async {
    final initial = c.bundle!;
    await repo.upsertWork(initial.work.copyWith(title: '外部更改'));
    await c.load();
    await expectLater(submit(initial), throwsStateError);
    expect((await repo.findWorkById(w))!.title, '外部更改');
    expect((await repo.findVariantById('v1'))!.episodeId, 'ep-v1');
    expect(notifications, isEmpty);
  });
  test('作用域目标季度编辑中离开系列时拒绝整个批次', () async {
    final initial = c.bundle!;
    final target = (await repo.findWorkById(other))!;
    await repo.upsertWork(target.copyWith(clearSeries: true));
    await c.load();
    await expectLater(submit(initial), throwsStateError);
    await unchanged();
  });
  test('共享特典同时改为正片与迁移时拒绝矛盾操作并完整回滚', () async {
    await expectLater(
      c.saveManualEdits(
        expected: c.bundle,
        metadata: details,
        mappings: [map('extra', 11)],
        scopes: [move('extra', other)],
      ),
      throwsStateError,
    );
    await unchanged();
  });
  test('附属特典修改编号与调整归属可以同时保存', () async {
    await c.saveManualEdits(
      expected: c.bundle,
      mappings: [
        const EpisodeFileMappingEdit(
          variantId: 'extra',
          category: EpisodeCategory.extra,
          extraType: ExtraKind.pv,
          seasonNumber: 0,
          episodeNumber: 7,
        ),
      ],
      scopes: [move('extra', other)],
    );
    final v = (await repo.findVariantById('extra'))!;
    expect(v.workId, other);
    final ep = (await repo.getEpisodesByWork(
      other,
    )).singleWhere((e) => e.id == v.episodeId);
    expect(ep.category, EpisodeCategory.extra);
    expect(ep.extraType, ExtraKind.pv);
    expect(ep.episodeNumber, 7);
    expect(v.mappingLocked && v.scopeLocked, isTrue);
  });
  test('迁移目标主键指向不同分集时禁止接管', () async {
    final id = ScrapeWorkPersister.deterministicId(
      '$other::scope_extra_episode:ep-extra',
    );
    await repo.upsertEpisode(
      Episode(
        id: id,
        workId: other,
        seasonNumber: 2,
        episodeNumber: 3,
        title: '原有正片',
      ),
    );
    await expectLater(
      c.updateSupplementaryScopes([move('extra', other)]),
      throwsStateError,
    );
    expect(
      (await repo.getEpisodesByWork(
        other,
      )).singleWhere((e) => e.id == id).title,
      '原有正片',
    );
    await unchanged();
  });
  test('打开弹窗后存量分集区间改变时不能覆盖该文件', () async {
    final ep = c.bundle!.episodes.singleWhere((e) => e.id == 'ep-v1');
    await repo.upsertEpisode(ep.copyWith(episodeNumberEnd: 4));
    await expectLater(c.saveEpisodeMappings([map('v1', 8)]), throwsStateError);
    await unchanged();
  });
  test('编辑未变动的合并集时保留其原始区间', () async {
    await c.saveEpisodeMappings([map('range', 5)]);
    expect((await repo.findVariantById('range'))!.episodeId, 'ep-range');
    expect(
      c.bundle!.episodes
          .singleWhere((e) => e.id == 'ep-range')
          .episodeNumberEnd,
      7,
    );
  });
  for (final size in const [
    Size(1440, 900),
    Size(1024, 700),
    Size(390, 780),
    Size(780, 390),
  ]) {
    testWidgets('分集面板只编辑本季视频，窄屏仍能看到选中项并完成保存 $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final start = c.bundle!;
      expect(start.variants.any((v) => v.id == 'sibling'), isTrue);
      bool? result;
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Builder(
            builder: (context) => Center(
              child: KonataPillButton.primary(
                label: '打开编辑',
                onPressed: () async {
                  result = await showKonataGlassDialog<bool>(
                    context: context,
                    builder: (_) => WorkManualEditDialog(
                      controller: c,
                      bundle: start,
                      imageLoader: createStubImageLoader(),
                      initialSection: WorkManualEditSection.mappings,
                      initialMappingEpisodeId: 'ep-v1',
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开编辑'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final panel = tester.widget<FileMappingPanel>(
        find.byType(FileMappingPanel),
      );
      expect(
        panel.rows.map((r) => r.variant.id),
        unorderedEquals(['v1', 'v2', 'range', 'extra']),
      );
      expect(panel.referenceEpisodes.every((ep) => ep.workId == w), isTrue);
      expect(panel.selectedVariantIds, {'v1'});
      final selected = find.byKey(const ValueKey('mapping_file_info_v1'));
      expect(selected, findsOneWidget);
      await tester.ensureVisible(selected);
      await tester.pumpAndSettle();
      expect(selected.hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.text('集数 +1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('集数 +1'));
      await tester.pumpAndSettle();
      expect(panel.rows.first.episodeNumber, 2);
      await tester.tap(find.text('保存并锁定变更'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(result, isTrue);
      expect((await repo.findVariantById('v1'))!.episodeId, 'ep-v2');
      expect((await repo.findVariantById('sibling'))!.workId, other);
    });
  }
  for (final (size, keyboard) in [
    (const Size(390, 780), 312.0),
    (const Size(780, 390), 166.0),
  ]) {
    testWidgets('分集映射筛选时弹出键盘仍能输入及继续操作 $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        wrapDetailTestApp(
          materialHost: true,
          child: Builder(
            builder: (ctx) => Center(
              child: KonataPillButton.primary(
                label: '映射',
                onPressed: () => showKonataGlassDialog<bool>(
                  context: ctx,
                  builder: (_) => WorkManualEditDialog(
                    controller: c,
                    bundle: c.bundle!,
                    imageLoader: createStubImageLoader(),
                    initialSection: WorkManualEditSection.mappings,
                    initialMappingEpisodeId: 'ep-v1',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('映射'));
      await tester.pumpAndSettle();
      final filter = find.byType(EditableText).first;
      await tester.showKeyboard(filter);
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await tester.enterText(filter, 'v1');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        tester.getRect(filter).bottom,
        lessThanOrEqualTo(size.height - keyboard),
      );
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('集数 +1'));
      await tester.pumpAndSettle();
      expect(find.text('集数 +1').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  Future<void> played(
    String variant,
    int seconds, {
    bool complete = false,
    int time = 1,
    String? id,
    String? owner,
    String? episode,
    bool audio = false,
  }) async {
    final v = (await repo.findVariantById(variant))!;
    final from = owner ?? v.workId;
    final ep = episode ?? v.episodeId!;
    await repo.recordPlayback(
      PlaybackRecord(
        id: id ?? '$from::$ep',
        workId: from,
        episodeId: ep,
        variantId: variant,
        seasonNumber: audio ? 0 : 1,
        episodeNumber: 1,
        episodeTitle: '原编号',
        sourceType: MediaSourceKind.local,
        playedAt: DateTime.utc(2026, 1, 1, 0, time),
        positionSeconds: seconds,
        durationSeconds: 1400,
        isCompleted: complete,
      ),
    );
  }

  test('改号后保留断点、事件时间和新编号，详情页立即看到进度', () async {
    await played('v1', 348);
    await c.saveEpisodeMappings([map('v1', 8)]);
    final next = (await repo.findVariantById('v1'))!.episodeId!;
    final record = (await repo.getPlaybacksByWork(w)).single;
    expect(record.episodeId, next);
    expect(record.episodeNumber, 8);
    expect(record.positionSeconds, 348);
    expect(record.playedAt.toUtc(), DateTime.utc(2026, 1, 1, 0, 1));
    expect(c.bundle!.playbackByEpisodeId[next]!.positionSeconds, 348);
    expect(c.bundle!.playbackByEpisodeId.containsKey('ep-v1'), isFalse);
  });

  test('两集互换编号时不能相互覆盖断点和完播', () async {
    await played('v1', 401, complete: true, time: 2);
    await played('v2', 402, time: 1);
    await c.saveEpisodeMappings([map('v1', 2), map('v2', 1)]);
    final items = {
      for (final rec in await repo.getPlaybacksByWork(w)) rec.episodeId: rec,
    };
    expect(items, hasLength(2));
    expect(items['ep-v1']!.positionSeconds, 402);
    expect(items['ep-v1']!.variantId, 'v2');
    expect(items['ep-v1']!.isCompleted, isFalse);
    expect(items['ep-v2']!.positionSeconds, 401);
    expect(items['ep-v2']!.variantId, 'v1');
    expect(items['ep-v2']!.isCompleted, isTrue);
  });

  for (final newer in [true, false]) {
    test('并入已有正片时仅保留时间较新的断点 $newer', () async {
      await played('v1', 303, time: newer ? 3 : 1);
      await played('v2', 777, time: 2);
      await c.saveEpisodeMappings([map('v1', 2)]);
      final rec = (await repo.getPlaybacksByWork(w)).single;
      expect(rec.episodeId, 'ep-v2');
      expect(rec.positionSeconds, newer ? 303 : 777);
      expect(rec.variantId, newer ? 'v1' : 'v2');
    });
  }

  test('两个版本同时改到同一集时按播放时间保留最新断点', () async {
    await played('v1', 99, time: 2);
    await played('v2', 405, time: 3, complete: true);
    await c.saveEpisodeMappings([map('v1', 10), map('v2', 10)]);
    final rec = (await repo.getPlaybacksByWork(w)).single;
    expect(rec.episodeNumber, 10);
    expect(rec.positionSeconds, 405);
    expect(rec.isCompleted, isTrue);
    expect(rec.variantId, 'v2');
  });

  test('移动特典前后的断点跟随视频，其他季度同号特典不变', () async {
    await played('extra', 602, complete: true);
    await played('sibling', 701);
    await c.updateSupplementaryScopes([move('extra', other)]);
    expect(await repo.getPlaybacksByWork(w), isEmpty);
    final history = await repo.getPlaybacksByWork(other);
    expect(history, hasLength(2));
    final moved = history.singleWhere((item) => item.variantId == 'extra');
    expect(moved.positionSeconds, 602);
    expect(moved.isCompleted, isTrue);
    expect(moved.episodeId, (await repo.findVariantById('extra'))!.episodeId);
    expect(
      history
          .singleWhere((item) => item.variantId == 'sibling')
          .positionSeconds,
      701,
    );
  });

  test('互换特典归属时两边记录各自跟随文件', () async {
    await played('extra', 314);
    await played('sibling', 159);
    await c.updateSupplementaryScopes([
      move('extra', other),
      move('sibling', w),
    ]);
    expect((await repo.getPlaybacksByWork(w)).single.positionSeconds, 159);
    expect((await repo.getPlaybacksByWork(other)).single.positionSeconds, 314);
  });

  test('其他作品占用拟生成的播放编号时不能覆盖原记录', () async {
    final target = ScrapeWorkPersister.deterministicId('$w::main:1:8:');
    await played('sibling', 888, id: '$w::$target');
    await played('v1', 111);
    await c.saveEpisodeMappings([map('v1', 8)]);
    final rec = (await repo.getPlaybacksByWork(w)).single;
    expect(rec.episodeId, target);
    expect(rec.positionSeconds, 111);
    expect((await repo.getPlaybacksByWork(other)).single.positionSeconds, 888);
  });

  test('只修改一个版本时其他版本的播放进度不动', () async {
    final v = (await repo.findVariantById('v2'))!;
    await repo.upsertMediaVariant(v.copyWith(episodeId: 'ep-v1'));
    await c.load();
    await played('v2', 306);
    await c.saveEpisodeMappings([map('v1', 8)]);
    final rec = (await repo.getPlaybacksByWork(w)).single;
    expect(rec.episodeId, 'ep-v1');
    expect(rec.variantId, 'v2');
    expect(rec.positionSeconds, 306);
  });

  test('CD 转移季度时所有分轨分别保留进度', () async {
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'music',
        workId: w,
        sourceId: 'fixture',
        assetKind: AssetKind.cdAlbum,
        fileName: 'track.flac',
        relativePath: 'CD/track.flac',
        fileSize: 456,
      ),
    );
    await c.load();
    await played('music', 12, episode: 'cd::track1', audio: true);
    await played('music', 34, episode: 'cd::track2', audio: true);
    await c.updateSupplementaryScopes([move('music', other)]);
    expect(await repo.getPlaybacksByWork(w), isEmpty);
    final moved = await repo.getPlaybacksByWork(other);
    expect(
      {for (final rec in moved) rec.episodeId: rec.positionSeconds},
      {'cd::track1': 12, 'cd::track2': 34},
    );
  });

  test('用户库拒绝写入时同时撤回分集、文字和作用域', () async {
    await played('v1', 321);
    h.databases.userState.engine.execute("""
      CREATE TRIGGER reject_new_record BEFORE INSERT ON playback_records
      WHEN NEW.variant_id='v1'
      BEGIN SELECT RAISE(ABORT, 'manual playback test'); END;
    """);
    await expectLater(
      submit(c.bundle!),
      throwsA(
        predicate<Object>(
          (err) => err.toString().contains('manual playback test'),
        ),
      ),
    );
    await unchanged();
    final record = (await repo.getPlaybacksByWork(w)).single;
    expect(record.episodeId, 'ep-v1');
    expect(record.positionSeconds, 321);
    expect((await repo.findVariantById('extra'))!.workId, w);
  });
}
