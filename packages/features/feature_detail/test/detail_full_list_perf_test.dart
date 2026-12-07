import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

void main() {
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
        'src_perf': MediaSource(
          id: 'src_perf',
          kind: MediaSourceKind.local,
          label: 'Local',
          location: 'D:/Perf',
        ),
      },
      latestPlayback: null,
    );

    await tester.pumpWidget(
      wrapDetailTestApp(
        child: Builder(
          builder: (context) => DetailFullListDialog(
            bundle: bundle,
            initialTabId: DetailDrawerTabIds.episodes,
            imageLoader: createStubImageLoader(),
            displayPreferences: const DetailDisplayPreferences(),
            onTapEpisode: (_) {},
            onTapCdVariant: (_) {},
            onInspectEpisodeInfo: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 120 集只挂载当前视口及少量预取区卡片，不一次性实例化全部 120 张卡片。
    final mountedCards = tester
        .widgetList<EpisodeDrawerCard>(find.byType(EpisodeDrawerCard))
        .toList();
    expect(mountedCards.length, lessThan(40));
    expect(mountedCards.every((c) => c.deferTooltipToHover), isTrue);
    expect(mountedCards.every((c) => c.resolvedMaxTextWidth != null), isTrue);

    // 详情缩略回落背景不得开启 2560px 原画通道，避免大列表内存/解码风暴。
    final managedImages = tester
        .widgetList<KonataManagedImage>(find.byType(KonataManagedImage))
        .toList();
    expect(managedImages, isNotEmpty);
    expect(managedImages.every((img) => !img.keepFullResolution), isTrue);

    // 切换到 CD 标签页：仅挂载视口卡片，且非空封面图片限制 cacheWidth。
    await tester.tap(find.textContaining('CD').first);
    await tester.pumpAndSettle();

    final cdCards = tester
        .widgetList<CdDrawerCard>(find.byType(CdDrawerCard))
        .toList();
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
