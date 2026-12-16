import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

const _root = '动画/进击的巨人 OADs (2013) {tmdb-1429}';
const _tv = '动画/进击的巨人 (2013) {tmdb-1429}';
const _stem = '[DMG&EMD&BeanSub&VCB-Studio] Shingeki no Kyojin';
const _labels = ['3.5', '3.25', '3.75', '0.5A', '0.5B', '16.5A', '16.5B', null];
const _bonus = '$_root/SPs/$_stem [NCOP01][Ma10p_1080p][x265_flac].mkv';

String _name(int number) => '$_stem [OAD0$number(${_labels[number - 1] ?? '？？？'})][Ma10p_1080p][x265_flac].mkv';

void main() {
  test('OAD 原序号决定排序，括号内小数仅作播出位置标签', () {
    for (var i = 1; i <= _labels.length; i++) {
      final name = _name(i);
      final parsed = BdripParser.parseFileName(name, relativePath: '$_root/$name');
      expect(parsed.category, EpisodeCategory.extra);
      expect(parsed.extraType, ExtraKind.ova);
      expect(parsed.isWeakExtra, isFalse);
      expect(parsed.season, 0);
      expect(parsed.episode, i);
      expect(parsed.episodeEnd, isNull);
      expect(parsed.fractionalEpisode, _labels[i - 1]);
      expect(parsed.cleanTitle, 'Shingeki no Kyojin');
      expect(CloudMediaFileClassifier.episodeNumberFromName(name), i);
      expect(CloudMediaFileClassifier.isStrongSupplementary('', name), isTrue);
    }
  });

  test('同一 TMDB 编号的 OADs 与第一季各自分组，OADs 独立编入第 0 季', () {
    final groups = groupAndSplitFiles(
      sourceId: 's',
      files: [
        for (var i = _labels.length; i > 0; i--) videoInput('$_root/${_name(i)}'),
        for (var i = 1; i <= 3; i++) videoInput('$_tv/$_stem [0$i][Ma10p_1080p][flac].mkv'),
        videoInput(_bonus),
      ],
    );
    expect(groups, hasLength(2));
    final oad = groups.singleWhere((g) => g.folderRelativePath == _root);
    final tv = groups.singleWhere((g) => g.folderRelativePath == _tv);
    expect(oad.seasonHint, 0);
    expect(oad.isOvaCollection, isTrue);
    expect(oad.cleanTitle, '进击的巨人 OADs');
    expect(oad.titleHints, contains('进击的巨人'));
    expect(oad.explicitTmdbId, 1429);
    expect(tv.explicitTmdbId, 1429);
    expect(oad.mainEpisodeNumbers, [1, 2, 3, 4, 5, 6, 7, 8]);
    expect(oad.slotAssignmentsByPath[_bonus]!.category, EpisodeCategory.extra);
    expect(oad.slotAssignmentsByPath[_bonus]!.extraType, ExtraKind.ncop);
    expect(tv.isOvaCollection, isFalse);
    expect(tv.mainEpisodeNumbers, [1, 2, 3]);
    expect(tv.slotAssignmentsByPath.values.map((s) => s.seasonNumber), everyElement(1));
    for (var i = 1; i <= _labels.length; i++) {
      final slot = oad.slotAssignmentsByPath['$_root/${_name(i)}']!;
      expect(slot.category, EpisodeCategory.main);
      expect(slot.seasonNumber, 0);
      expect(slot.episodeNumber, i);
      expect(slot.fractionalLabel, _labels[i - 1]);
    }
  });

  test('普通正片混放 OAD 或嵌套 SPs，保留特典编号并与正片隔离', () {
    for (final prefix in ['', 'SPs/', 'SPs/特典/']) {
      for (final separator in ['/', '\\']) {
        ScannedFileInput input(String name) => ScannedFileInput(
          relativePath: '$_tv/$name'.replaceAll('/', separator),
          fileName: name.split('/').last,
          fileSize: 900 * 1024 * 1024,
          assetKind: AssetKind.video,
        );
        final files = [for (var i = 1; i <= _labels.length; i++) input('$prefix${_name(i)}')];
        final group = groupAndSplitFiles(
          sourceId: 's',
          files: [...files, input('$_stem [01].mkv'), input('$_stem [02].mkv')],
        ).single;
        expect(group.isOvaCollection, isFalse);
        expect(group.mainEpisodeNumbers, [1, 2]);
        for (var i = 1; i <= _labels.length; i++) {
          final slot = group.slotAssignmentsByPath[files[i - 1].relativePath]!;
          expect(slot.category, EpisodeCategory.extra);
          expect(slot.extraType, ExtraKind.ova);
          expect(slot.seasonNumber, 0);
          expect(slot.episodeNumber, i);
          expect(slot.fractionalLabel, _labels[i - 1]);
        }
      }
    }
  });

  test('单复数与大小写均识别，合装、无母标题和近似词不算独立 OVA', () {
    for (final tag in ['OAD', 'OADs', 'OVA', 'OVAs', 'ovas']) {
      final root = '动画/作品 $tag (2013) {tmdb-123}';
      expect(DirectoryAnalyzer.isOvaCollectionTitle(root), isTrue);
      final group = groupAndSplitFiles(
        sourceId: 's',
        files: [videoInput('$root/Show [${tag}01].mkv'), videoInput('$root/Show [${tag}02].mkv')],
      ).single;
      expect(group.isOvaCollection, isTrue);
      expect(group.mainEpisodeNumbers, [1, 2]);
      expect(group.slotAssignmentsByPath.values.map((s) => s.seasonNumber), everyElement(0));
    }
    for (final title in ['作品 TV + OVA', '作品 ROADs', 'OVA Show', 'Nova', 'Show/OADs']) {
      expect(DirectoryAnalyzer.isOvaCollectionTitle(title), isFalse, reason: title);
    }
  });

  test('未标注年份和 ID 的具名目录以显式发行编号确认，裸目录仅归作附属', () {
    for (final tag in ['OVA', 'OAD', 'OVAs', 'OADs']) {
      final title = '作品 $tag';
      final files = [
        videoInput('$title/Show [${tag}01].mkv'),
        videoInput('$title/Show [${tag}02].mkv'),
        videoInput('$title/SPs/Show [NCOP01].mkv'),
      ];
      for (final group in [
        groupAndSplitFiles(sourceId: 's', files: files).single,
        DirectoryGrouper.groupFiles(sourceId: 's', files: files).single,
      ]) {
        expect(group.isOvaCollection, isTrue, reason: title);
        expect(group.mainEpisodeNumbers, [1, 2]);
      }
      final bonus = '作品/$tag/Show [01].mkv';
      final mixed = groupAndSplitFiles(
        sourceId: 's',
        files: [videoInput('作品/Show [01].mkv'), videoInput(bonus)],
      ).single;
      expect(mixed.isOvaCollection, isFalse);
      expect(mixed.slotAssignmentsByPath[bonus]!.category, EpisodeCategory.extra);
      expect(mixed.slotAssignmentsByPath[bonus]!.extraType, ExtraKind.ova);
    }
  });

  test('具名 OAD 目录中仍含 TV 正片时不强制整组为第 0 季', () {
    const tv = '$_root/Show S01E01.mkv';
    final oad = '$_root/${_name(1)}';
    final mixed = groupAndSplitFiles(sourceId: 's', files: [videoInput(tv), videoInput(oad)]).single;
    expect(mixed.isOvaCollection, isFalse);
    expect(mixed.slotAssignmentsByPath[tv]!.seasonNumber, 1);
    expect(mixed.slotAssignmentsByPath[oad]!.category, EpisodeCategory.extra);
  });

  test('目录由 NFO 指向母剧且文件只写集号，独立 OAD 组仍按特别篇处理', () {
    const title = '作品 OADs';
    final group = groupAndSplitFiles(
      sourceId: 's',
      files: [videoInput('$title/Show [01].mkv'), videoInput('$title/Show [02].mkv')],
      nfoByFolder: const {title: '<tvshow><tmdbid>123</tmdbid></tvshow>'},
    ).single;
    expect(group.explicitTmdbId, 123);
    expect(group.isOvaCollection, isTrue);
    expect(group.mainEpisodeNumbers, [1, 2]);
    expect(group.slotAssignmentsByPath.values.map((s) => s.seasonNumber), everyElement(0));
  });
}
