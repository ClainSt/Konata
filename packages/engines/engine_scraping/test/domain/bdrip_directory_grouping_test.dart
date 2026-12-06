import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  group('BDRip 目录抗碎裂与单集多版本计算测试', () {
    test('《86》复杂 BDRip 合集（含 Vol.01~08 / SPs / VVCL-1867 / 广播剧 / Scan）仅聚合为 1 部作品', () {
      const root = '[VCB-Studio] 86 -Eighty Six- [Ma10p_1080p]';

      final files = <ScannedFileInput>[
        // 正片 1~23 集放在根目录
        for (var ep = 1; ep <= 23; ep++)
          ScannedFileInput(
            relativePath:
                '$root/[VCB-Studio] 86 -Eighty Six- [${ep.toString().padLeft(2, '0')}][Ma10p_1080p][x265_flac].mkv',
            fileName:
                '[VCB-Studio] 86 -Eighty Six- [${ep.toString().padLeft(2, '0')}][Ma10p_1080p][x265_flac].mkv',
            fileSize: 1024,
            assetKind: AssetKind.video,
          ),
        // Vol.01 ~ Vol.08 特典视频
        for (var vol = 1; vol <= 8; vol++)
          ScannedFileInput(
            relativePath:
                '$root/Vol.0$vol/[VCB-Studio] 86 [NCOP0$vol][Ma10p_1080p].mkv',
            fileName: '[VCB-Studio] 86 [NCOP0$vol][Ma10p_1080p].mkv',
            fileSize: 1024,
            assetKind: AssetKind.video,
          ),
        // SPs 子目录
        const ScannedFileInput(
          relativePath: '$root/SPs/[VCB-Studio] 86 [SP01][Ma10p_1080p].mkv',
          fileName: '[VCB-Studio] 86 [SP01][Ma10p_1080p].mkv',
          fileSize: 1024,
          assetKind: AssetKind.video,
        ),
        const ScannedFileInput(
          relativePath: '$root/SPs/Menu/[VCB-Studio] 86 [Menu01].mkv',
          fileName: '[VCB-Studio] 86 [Menu01].mkv',
          fileSize: 1024,
          assetKind: AssetKind.video,
        ),
        // VVCL-1867 CD 音轨与扫图
        const ScannedFileInput(
          relativePath: '$root/VVCL-1867/01. Avid.flac',
          fileName: '01. Avid.flac',
          fileSize: 1024,
          assetKind: AssetKind.cdAlbum,
        ),
        // 官方广播特典目录样例（AAC 音频格式）
        const ScannedFileInput(
          relativePath:
              '$root/[210322] Official Radio Program (aac)/Radio #01.aac',
          fileName: 'Radio #01.aac',
          fileSize: 1024,
          assetKind: AssetKind.cdAlbum,
        ),
        // 无损特典专辑目录样例（FLAC 与扫图）
        const ScannedFileInput(
          relativePath:
              '$root/[210602] 86 Original Soundtrack (flac+webp)/Disc 1/01.flac',
          fileName: '01.flac',
          fileSize: 1024,
          assetKind: AssetKind.cdAlbum,
        ),
        // 特别篇广播剧 CD 样例标签
        const ScannedFileInput(
          relativePath: '$root/SPECIAL DRAMA CD/Drama 01.flac',
          fileName: 'Drama 01.flac',
          fileSize: 1024,
          assetKind: AssetKind.cdAlbum,
        ),
        // Scans / Booklet 图片
        const ScannedFileInput(
          relativePath: '$root/Scans/Booklet_01.jpg',
          fileName: 'Booklet_01.jpg',
          fileSize: 1024,
          assetKind: AssetKind.scanGallery,
        ),
      ];

      final groups = DirectoryGrouper.groupFiles(
        sourceId: 'src_bd',
        files: files,
      );

      expect(groups.length, 1);
      expect(groups.first.folderRelativePath, root);
      expect(groups.first.cleanTitle, contains('86'));
      expect(groups.first.variants.length, files.length);
    });

    test('无父级视频作品的顶层孤立广播剧/CD 目录将被忽略，不会生成幽灵卡片', () {
      final groups = DirectoryGrouper.groupFiles(
        sourceId: 'src_audio_only',
        files: const [
          ScannedFileInput(
            relativePath: '[210322] Official Radio Program (flac)/01.flac',
            fileName: '01.flac',
            fileSize: 1024,
            assetKind: AssetKind.cdAlbum,
          ),
          ScannedFileInput(
            relativePath: 'VVCL-1867/cover.jpg',
            fileName: 'cover.jpg',
            fileSize: 1024,
            assetKind: AssetKind.scanGallery,
          ),
        ],
      );
      expect(groups, isEmpty);
    });

    test('《86》全量归集并持久化：SPs 下无标签视频强制归类为特典，且抑制标题数字 86 误判', () async {
      const root = '[VCB-Studio] 86 -Eighty Six- [Ma10p_1080p]';
      final files = <ScannedFileInput>[
        for (var ep = 1; ep <= 11; ep++)
          ScannedFileInput(
            relativePath:
                '$root/[VCB-Studio] 86 -Eighty Six- [${ep.toString().padLeft(2, '0')}][Ma10p_1080p][x265_flac].mkv',
            fileName:
                '[VCB-Studio] 86 -Eighty Six- [${ep.toString().padLeft(2, '0')}][Ma10p_1080p][x265_flac].mkv',
            fileSize: 900 * 1024 * 1024,
            assetKind: AssetKind.video,
          ),
        // SPs 目录内各种命名（包括不带 SP 标签的普通文件名 01.mkv、Menu、NCOP）
        const ScannedFileInput(
          relativePath: '$root/SPs/01.mkv',
          fileName: '01.mkv',
          fileSize: 80 * 1024 * 1024,
          assetKind: AssetKind.video,
        ),
        const ScannedFileInput(
          relativePath:
              '$root/SPs/[VCB-Studio] 86 -Eighty Six- [NCOP1][Ma10p_1080p].mkv',
          fileName: '[VCB-Studio] 86 -Eighty Six- [NCOP1][Ma10p_1080p].mkv',
          fileSize: 90 * 1024 * 1024,
          assetKind: AssetKind.video,
        ),
        const ScannedFileInput(
          relativePath: '$root/Vol.01/SPs/Menu_Disc1.mkv',
          fileName: 'Menu_Disc1.mkv',
          fileSize: 45 * 1024 * 1024,
          assetKind: AssetKind.video,
        ),
        const ScannedFileInput(
          relativePath: '$root/VVCL-1867/01.flac',
          fileName: '01.flac',
          fileSize: 20 * 1024 * 1024,
          assetKind: AssetKind.cdAlbum,
        ),
        const ScannedFileInput(
          relativePath: '$root/Scans/Booklet_01.webp',
          fileName: 'Booklet_01.webp',
          fileSize: 2 * 1024 * 1024,
          assetKind: AssetKind.scanGallery,
        ),
      ];

      final groups = DirectoryGrouper.groupFiles(
        sourceId: 'src_86',
        files: files,
      );
      expect(groups.length, 1);

      final testDb = openTestScrapeDatabase();
      final repo = testDb.repository;
      await repo.upsertMediaSource(
        const MediaSource(
          id: 'src_86',
          kind: MediaSourceKind.local,
          label: 'Local',
          location: 'D:/Anime',
        ),
      );

      const work = Work(
        id: 'w_86_persisted',
        title: '86 -不存在的战区-',
        scrapeStatus: ScrapeStatus.matched,
      );
      await repo.upsertWork(work);

      final persister = ScrapeWorkPersister(repo);
      await persister.syncEpisodesAndVariants(
        work: work,
        folder: groups.first,
        tmdbEpisodes: const [],
      );

      final episodes = await repo.getEpisodesByWork(work.id);
      final mainEps = episodes
          .where((e) => e.category == EpisodeCategory.main)
          .toList();
      final extraEps = episodes
          .where((e) => e.category == EpisodeCategory.extra)
          .toList();

      expect(mainEps.length, 11);
      expect(mainEps.any((e) => e.episodeNumber == 86), isFalse);
      expect(extraEps.length, 3);

      final variants = await repo.getVariantsByWork(work.id);
      expect(variants.length, files.length);
    });

    test('ORD-SP 普通版正片01与同源特典01独立持久化并保留光盘菜单', () async {
      const sourceId = 'ord_sp_synthetic';
      const root = 'Aチャンネル (2011)';
      const specialName = '+Aチャンネル #01.mkv';
      const originalName = '[ANK-Raws] Aチャンネル 01 (1920x1080 x264 FLAC).mkv';
      const secondName = '[VCB-Studio] Aチャンネル 01 [1080p][x265_flac].mkv';
      String num(int ep) => ep.toString().padLeft(2, '0');
      ScannedFileInput entry(String path, String name, int size) =>
          ScannedFileInput(
            relativePath: '$root/$path',
            fileName: name,
            fileSize: size,
            assetKind: AssetKind.video,
          );

      for (final sizes in [(864000000, 60400000), (60400000, 864000000)]) {
        final files = <ScannedFileInput>[
          entry(originalName, originalName, sizes.$1),
          entry(secondName, secondName, sizes.$1),
          for (var ep = 2; ep <= 12; ep++)
            entry(
              '[ANK-Raws] Aチャンネル ${num(ep)} (1920x1080 x264 FLAC).mkv',
              '[ANK-Raws] Aチャンネル ${num(ep)} (1920x1080 x264 FLAC).mkv',
              sizes.$1,
            ),
          entry(specialName, specialName, sizes.$2),
          for (var ep = 2; ep <= 11; ep++)
            entry(
              'SPs/+Aチャンネル #${num(ep)}.mkv',
              '+Aチャンネル #${num(ep)}.mkv',
              sizes.$2,
            ),
          for (var disc = 1; disc <= 3; disc++)
            for (var menu = 1; menu <= 2; menu++)
              entry(
                'BOX$disc/MENU/MENU${num(menu)}.mkv',
                'MENU${num(menu)}.mkv',
                12000000,
              ),
        ];
        final groups = groupAndSplitFiles(
          sourceId: sourceId,
          files: files,
        );
        final group = groups.singleWhere(
          (candidate) => candidate.variants.any(
            (variant) => variant.relativePath == '$root/$originalName',
          ),
        );
        expect(group.inventory, isNotNull);
        final otherGroups = groups.where((candidate) => candidate != group);
        for (final candidate in otherGroups) {
          expect(
            candidate.variants.every(
              (variant) => variant.fileName.startsWith('MENU'),
            ),
            isTrue,
            reason:
                '独立桶只允许光盘菜单：'
                '${candidate.variants.map((variant) => variant.relativePath).toList()}',
          );
        }
        final db = openTestScrapeDatabase();
        final repo = db.repository;
        await repo.upsertMediaSource(
          const MediaSource(
            id: sourceId,
            kind: MediaSourceKind.webdav,
            label: '合成源',
            location: 'https://example.invalid/media',
          ),
        );
        const work = Work(
          id: 'ord_sp_work',
          title: 'Aチャンネル',
          scrapeStatus: ScrapeStatus.matched,
        );
        await repo.upsertWork(work);
        await ScrapeWorkPersister(repo).syncEpisodesAndVariants(
          work: work,
          folder: group,
          tmdbEpisodes: const [],
          bangumiEpisodes: [
            for (var ep = 1; ep <= 12; ep++)
              BangumiEpisodeEntry(
                id: ep,
                ep: ep.toDouble(),
                name: '合成正片 ${num(ep)}',
              ),
            for (var ep = 1; ep <= 11; ep++)
              BangumiEpisodeEntry(
                id: 100 + ep,
                ep: ep.toDouble(),
                type: 1,
                name: '+Aチャンネル #${num(ep)}',
              ),
          ],
        );
        for (final candidate in otherGroups) {
          await ScrapeWorkPersister(repo).syncEpisodesAndVariants(
            work: work,
            folder: candidate,
            tmdbEpisodes: const [],
          );
        }
        final episodes = await repo.getEpisodesByWork(work.id);
        final variants = await repo.getVariantsByWork(work.id);
        final main = episodes
            .where((episode) => episode.category == EpisodeCategory.main)
            .toList();
        expect(
          main.map((episode) => episode.episodeNumber).toSet(),
          equals({for (var ep = 1; ep <= 12; ep++) ep}),
        );
        final first = main.singleWhere((episode) => episode.episodeNumber == 1);
        final pickerFiles = variants.where(
          (variant) => variant.episodeId == first.id,
        );
        expect(
          pickerFiles.map((variant) => variant.fileName),
          unorderedEquals([originalName, secondName]),
        );
        final companion = variants.singleWhere(
          (variant) => variant.relativePath == '$root/$specialName',
        );
        final sp = episodes.singleWhere(
          (episode) => episode.id == companion.episodeId,
        );
        expect(sp.category, EpisodeCategory.extra);
        expect(sp.extraType, ExtraKind.sp);
        expect(sp.episodeNumber, 1);
        expect(
          episodes.where((episode) => episode.extraType == ExtraKind.sp),
          hasLength(11),
        );
        final menuEpisodeIds = {
          for (final episode in episodes)
            if (episode.extraType == ExtraKind.menu) episode.id,
        };
        final menus = variants.where(
          (variant) => menuEpisodeIds.contains(variant.episodeId),
        );
        expect(
          menus.map((variant) => variant.relativePath),
          unorderedEquals([
            for (var disc = 1; disc <= 3; disc++)
              for (var menu = 1; menu <= 2; menu++)
                '$root/BOX$disc/MENU/MENU${num(menu)}.mkv',
          ]),
        );
        expect(
          variants.map((variant) => variant.id).toSet(),
          hasLength(files.length),
        );
      }
    });

    test('ORD-SP 不凭单加号、其他作品的特典或正文加号改类', () {
      final inventory = DirectoryAnalyzer.analyze('Aチャンネル (2011)', [
        for (final label in ['01', '02', '03'])
          (path: '[ANK-Raws] Aチャンネル $label.mkv', size: 864000000),
        (path: '+Aチャンネル #01.mkv', size: 60400000),
        (path: 'SPs/+无关作品 #02.mkv', size: 60400000),
        (path: 'A+チャンネル #02.mkv', size: 60400000),
      ]);
      expect(inventory.extras, contains('SPs/+无关作品 #02.mkv'));
      expect(inventory.extras, isNot(contains('+Aチャンネル #01.mkv')));
      expect(inventory.extras, isNot(contains('A+チャンネル #02.mkv')));

      final independent = DirectoryAnalyzer.analyze('+单独作品 (2011)', [
        for (final label in ['01', '02', '03'])
          (path: '+单独作品 #$label.mkv', size: 60400000),
      ]);
      expect(independent.extras, isEmpty);
      expect(independent.episodes, equals({1, 2, 3}));

      final differentTitle = DirectoryAnalyzer.analyze('A+チャンネル (2011)', [
        for (final label in ['01', '02', '03'])
          (path: 'A+チャンネル #$label.mkv', size: 60400000),
        (path: 'SPs/+Aチャンネル #02.mkv', size: 60400000),
        (path: '+Aチャンネル #01.mkv', size: 60400000),
      ]);
      expect(differentTitle.extras, isNot(contains('+Aチャンネル #01.mkv')));
    });


    test('ORD-SP 不借用另一季的同名特别篇锚点', () async {
      const root = 'Aチャンネル (2011)';
      const sourceId = 'ord_sp_seasons';
      const target = '$root/Season 2/+Aチャンネル #01.mkv';
      const witness = '$root/Season 1/SPs/+Aチャンネル #02.mkv';
      String num(int value) => value.toString().padLeft(2, '0');
      ScannedFileInput video(String fullPath) => ScannedFileInput(
        relativePath: fullPath,
        fileName: fullPath.split('/').last,
        fileSize: 72000000,
        assetKind: AssetKind.video,
      );
      final groups = groupAndSplitFiles(
        sourceId: sourceId,
        files: [
          for (var season = 1; season <= 2; season++)
            for (var e = 1; e <= 3; e++)
              video('$root/Season $season/Aチャンネル S${num(season)}E${num(e)}.mkv'),
          video(witness),
          video(target),
        ],
      );
      final group = groups.single;
      const firstMain = '$root/Season 1/Aチャンネル S01E01.mkv';
      const secondMain = '$root/Season 2/Aチャンネル S02E01.mkv';
      expect(group.slotAssignmentsByPath[firstMain]?.seasonNumber, 1);
      expect(group.slotAssignmentsByPath[secondMain]?.seasonNumber, 2);
      expect(group.slotAssignmentsByPath[witness]?.category, EpisodeCategory.extra);

      final testDb = openTestScrapeDatabase();
      final repo = testDb.repository;
      await repo.upsertMediaSource(
        const MediaSource(
          id: sourceId,
          kind: MediaSourceKind.webdav,
          label: '合成源',
          location: 'https://example.invalid/media',
        ),
      );
      const work = Work(
        id: 'ord_sp_season_work',
        title: 'Aチャンネル',
        scrapeStatus: ScrapeStatus.matched,
      );
      await repo.upsertWork(work);
      await ScrapeWorkPersister(repo).syncEpisodesAndVariants(
        work: work,
        folder: group,
        tmdbEpisodes: const [],
      );
      final episodeById = {
        for (final ep in await repo.getEpisodesByWork(work.id)) ep.id: ep,
      };
      final variants = {
        for (final variant in await repo.getVariantsByWork(work.id))
          variant.relativePath: variant,
      };
      expect(variants.keys, containsAll([firstMain, secondMain, witness, target]));
      final witnessEpisode = episodeById[variants[witness]!.episodeId];
      expect(witnessEpisode?.category, EpisodeCategory.extra);
      expect(witnessEpisode?.extraType, ExtraKind.sp);
      final targetEpisode = episodeById[variants[target]!.episodeId];
      expect(
        targetEpisode?.category,
        isNot(EpisodeCategory.extra),
        reason: '第二季未取得独立特典证据，不能借用第一季的同名SP目录',
      );
    });

    test('TitleNormalizer.expandQueryVariants 生成中英副标题与扩展检索词', () {
      final variants = TitleNormalizer.expandQueryVariants('86 -Eighty Six-');
      expect(variants, contains('86'));
      expect(variants, contains('Eighty Six'));
    });
  });
}
