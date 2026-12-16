import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  testWidgets('完整列表按专辑过滤并搜索，数据更换时保留有效选择，失效则回退全部', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final loader = createStubImageLoader();
    Widget dialog(List<String> albums) => wrapDetailTestApp(
      child: DetailFullListDialog(
        initialTabId: DetailDrawerTabIds.cd,
        content: DetailMediaListContent(
          bundle: WorkDetailBundle(
            work: const Work(id: 'test', title: '原声集'),
            episodes: const [],
            variants: const [],
            variantsByEpisodeId: const {},
            cdVariants: [
              for (final n in [1, 2])
                for (final album in albums)
                  MediaVariant(
                    id: '$album$n',
                    workId: 'test',
                    sourceId: 'local',
                    relativePath: 'CD/$album/Disc $n/Track$n.flac',
                    fileName: 'Track$n.flac',
                    fileSize: 10,
                    assetKind: AssetKind.cdAlbum,
                  ),
            ],
            sourcesById: const {},
            latestPlayback: null,
          ),
          imageLoader: loader,
          displayPreferences: const DetailDisplayPreferences(),
          onTapEpisode: (_) {},
          onTapCdVariant: (_) {},
          onInspectEpisodeInfo: (_) {},
        ),
      ),
    );
    Finder card(String id) => find.byKey(ValueKey('full_list_cd_$id'));
    await tester.pumpWidget(dialog(['春天', '夏天']));
    await tester.pumpAndSettle();
    await tester.tap(find.text('夏天 (2)'));
    await tester.pumpAndSettle();
    expect(card('春天1'), findsNothing);
    expect(card('夏天1'), findsOneWidget);
    expect(tester.getTopLeft(card('夏天1')).dx, lessThan(tester.getTopLeft(card('夏天2')).dx));
    final search = find.byKey(const ValueKey('detail_full_list_search'));
    await tester.enterText(search, 'disc 2');
    await tester.pumpAndSettle();
    expect(card('夏天1'), findsNothing);
    expect(card('夏天2'), findsOneWidget);
    expect(card('春天2'), findsNothing);
    await tester.pumpWidget(dialog(['夏天', '秋天']));
    await tester.pumpAndSettle();
    expect(card('夏天2'), findsOneWidget);
    expect(card('秋天2'), findsNothing);
    await tester.pumpWidget(dialog(['秋天']));
    await tester.pumpAndSettle();
    expect(card('秋天2'), findsOneWidget);
    expect(card('秋天1'), findsNothing);
    await tester.enterText(search, 'TRACK1');
    await tester.pumpAndSettle();
    expect(card('秋天1'), findsOneWidget);
    expect(card('秋天2'), findsNothing);
  });

  testWidgets('完整列表在搜索和更换作品数据后同步特典分类与结果', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final loader = createStubImageLoader();

    Widget dialog(int count, {bool endingsOnly = false}) {
      final episodes = [
        for (var i = 0; i < count; i++)
          Episode(
            id: 'extra_$i',
            workId: 'test',
            seasonNumber: 0,
            category: EpisodeCategory.extra,
            episodeNumber: i + 1,
            title: '特典 #$i',
          ),
      ];
      final videos = [
        for (var i = 0; i < count; i++)
          MediaVariant(
            id: 'video_$i',
            workId: 'test',
            sourceId: 'local',
            episodeId: episodes[i].id,
            fileName: '[${!endingsOnly && i.isEven ? 'NCOP' : 'NCED'}] Clip-$i.mkv',
            relativePath: 'Extras/Clip-$i.mkv',
            fileSize: 1024,
            assetKind: AssetKind.video,
          ),
      ];
      return wrapDetailTestApp(
        child: DetailFullListDialog(
          initialTabId: DetailDrawerTabIds.extras,
          content: DetailMediaListContent(
            bundle: WorkDetailBundle(
              work: const Work(id: 'test', title: '特典合集'),
              episodes: episodes,
              variants: videos,
              variantsByEpisodeId: {
                for (final v in videos) v.episodeId!: [v],
              },
              cdVariants: [
                for (var i = 0; i < count; i++)
                  MediaVariant(
                    id: 'cd_$i',
                    workId: 'test',
                    sourceId: 'local',
                    relativePath: 'CD/Track_$i.flac',
                    fileName: 'Track_$i.flac',
                    fileSize: 2048,
                    assetKind: AssetKind.cdAlbum,
                  ),
              ],
              sourcesById: const {},
              latestPlayback: null,
            ),
            imageLoader: loader,
            displayPreferences: const DetailDisplayPreferences(),
            onTapEpisode: (_) {},
            onTapCdVariant: (_) {},
            onInspectEpisodeInfo: (_) {},
          ),
        ),
      );
    }

    await tester.pumpWidget(dialog(300));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('detail_full_list_search'));
    Finder card(int i) => find.byKey(ValueKey('full_list_episode_extra_$i'));
    final opening = find.text('无字幕片头 (150)');
    expect(opening, findsOneWidget);
    await tester.tap(opening);
    await tester.pumpAndSettle();
    expect(card(0), findsOneWidget);
    expect(card(1), findsNothing);

    final times = <int>[];
    for (var round = 0; round <= 5; round++) {
      final watch = Stopwatch()..start();
      await tester.enterText(search, '  cLiP-298.MKV ');
      await tester.pump();
      watch.stop();
      expect(card(298), findsOneWidget);
      expect(card(0), findsNothing);
      watch.start();
      await tester.enterText(search, '特典 #296');
      await tester.pump();
      watch.stop();
      expect(card(296), findsOneWidget);
      expect(card(298), findsNothing);
      if (round > 0) times.add(watch.elapsedMicroseconds);
    }
    stdout.writeln('特典分类内连续两次搜索（微秒）$times');
    await tester.pumpWidget(dialog(4));
    await tester.pumpAndSettle();
    expect(find.text('无字幕片头 (2)'), findsOneWidget);
    expect(card(296), findsNothing);
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(card(2), findsOneWidget);
    expect(card(1), findsNothing);
    await tester.enterText(search, 'Clip-1.mkv');
    await tester.pumpAndSettle();
    expect(card(1), findsNothing);
    await tester.pumpWidget(dialog(4, endingsOnly: true));
    await tester.pumpAndSettle();
    expect(card(1), findsOneWidget);
    expect(card(2), findsNothing);
  });

  testWidgets('完整列表大数量集数使用受限缩略解码、按需虚拟化及延迟 Tooltip', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final episodes = List<Episode>.generate(
      120,
      (i) => Episode(
        id: 'ep_$i',
        workId: 'work_perf',
        seasonNumber: 1,
        category: EpisodeCategory.main,
        episodeNumber: i + 1,
        title: '第 ${i + 1} 话 测试剧集',
      ),
    );
    final variants = List<MediaVariant>.generate(
      120,
      (i) => MediaVariant(
        id: 'var_$i',
        workId: 'work_perf',
        sourceId: 'src_perf',
        episodeId: 'ep_$i',
        relativePath: 'EP/Video_${i + 1}_1080p_HEVC.mkv',
        fileName: 'Video_${i + 1}_1080p_HEVC.mkv',
        fileSize: 1024,
        assetKind: AssetKind.video,
      ),
    );
    final byEp = {
      for (var i = 0; i < 120; i++) 'ep_$i': [variants[i]],
    };
    final cdVariants = List<MediaVariant>.generate(
      60,
      (i) => MediaVariant(
        id: 'cd_$i',
        workId: 'work_perf',
        sourceId: 'src_perf',
        relativePath: 'CD/Track_${i + 1}.flac',
        fileName: 'Track_${i + 1}.flac',
        fileSize: 2048,
        assetKind: AssetKind.cdAlbum,
      ),
    );

    final bundle = WorkDetailBundle(
      work: const Work(
        id: 'work_perf',
        title: '长篇测试作品',
        backdropPath: 'https://example.com/backdrop.jpg',
        posterPath: 'https://example.com/poster.jpg',
      ),
      episodes: episodes,
      variants: variants,
      variantsByEpisodeId: byEp,
      cdVariants: cdVariants,
      sourcesById: const {
        'src_perf': MediaSource(id: 'src_perf', kind: MediaSourceKind.local, label: 'Local', location: 'D:/Perf'),
      },
      latestPlayback: null,
    );

    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Builder(
          builder: (context) => DetailFullListDialog(
            initialTabId: DetailDrawerTabIds.episodes,
            content: DetailMediaListContent(
              bundle: bundle,
              imageLoader: createStubImageLoader(),
              displayPreferences: const DetailDisplayPreferences(),
              onTapEpisode: (_) {},
              onTapCdVariant: (_) {},
              onInspectEpisodeInfo: (_) {},
              onMarkEpisodeWatched: (ep) async => PlaybackRecord(
                id: 'watched',
                workId: ep.workId,
                episodeId: ep.id,
                variantId: byEp[ep.id]!.single.id,
                seasonNumber: ep.seasonNumber,
                episodeNumber: ep.episodeNumber,
                episodeTitle: ep.title!,
                sourceType: MediaSourceKind.local,
                playedAt: DateTime.utc(2026),
                isCompleted: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 120 集只挂载当前视口及少量预取区卡片，不一次性实例化全部 120 张卡片。
    final mountedCards = tester.widgetList<EpisodeDrawerCard>(find.byType(EpisodeDrawerCard)).toList();
    expect(mountedCards.length, lessThan(40));
    expect(mountedCards.every((c) => c.deferTooltipToHover), isTrue);
    expect(mountedCards.every((c) => c.resolvedMaxTextWidth != null), isTrue);
    final firstCard = find.byKey(const ValueKey('full_list_episode_ep_0'));
    final first = tester.widget<EpisodeDrawerCard>(firstCard);
    expect(first.playback, isNull);
    await first.onMarkWatched!();
    await tester.pumpAndSettle();
    final watched = tester.widget<EpisodeDrawerCard>(firstCard).playback;
    expect(watched?.isCompleted, isTrue);
    expect(watched?.episodeId, 'ep_0');
    expect(watched?.variantId, 'var_0');
    expect(
      tester.widgetList<EpisodeDrawerCard>(find.byType(EpisodeDrawerCard)).where((c) => c.playback != null),
      hasLength(1),
    );

    // 详情缩略回落背景不得开启 2560px 原画通道，避免大列表内存/解码风暴。
    final managedImages = tester.widgetList<KonataManagedImage>(find.byType(KonataManagedImage)).toList();
    expect(managedImages, isNotEmpty);
    expect(managedImages.every((img) => !img.keepFullResolution), isTrue);

    // 切换到 CD 标签页：仅挂载视口卡片，且非空封面图片限制 cacheWidth。
    await tester.tap(find.textContaining('CD').first);
    await tester.pumpAndSettle();

    final cdCards = tester.widgetList<CdDrawerCard>(find.byType(CdDrawerCard)).toList();
    expect(cdCards.length, lessThan(40));
    expect(cdCards.every((c) => c.deferTooltipToHover), isTrue);

    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Center(
          child: SizedBox(
            width: 176,
            child: CdDrawerCard(
              variant: cdVariants.first,
              source: bundle.sourcesById.values.single,
              coverLoader: (_, _) async => kMinimalValidPngBytes,
              showSeriesSharedBadge: false,
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final memImage = tester.widget<Image>(find.byType(Image).first);
    expect(memImage.image, isA<ResizeImage>());
    expect((memImage.image as ResizeImage).width, inInclusiveRange(160, 420));
  });
}
