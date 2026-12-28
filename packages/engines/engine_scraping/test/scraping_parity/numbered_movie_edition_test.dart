import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

void main() {
  SubWorkCluster split(List<String> movies) {
    final groups = MultiWorkSplitter.split('星之旅 (2025) {tmdb-258000}', [
      for (var n = 1; n <= 12; n++)
        {
          'id': 'tv$n',
          'relative_path': '[A-Raws] Star Trip - ${n.toString().padLeft(2, '0')} (BD 1920x1080).mkv',
          'file_size': 1200 * 1024 * 1024,
        },
      for (final (index, path) in movies.indexed)
        {'id': 'cut$index', 'relative_path': path, 'file_size': 3200 * 1024 * 1024},
    ]);
    expect(groups, hasLength(2));
    final series = groups.singleWhere((c) => c.inventory.tmdbId == 258000);
    expect(series.inventory.main, hasLength(12));
    final cut = groups.singleWhere((c) => c != series);
    expect(cut.inventory.tmdbId, isNull);
    return cut;
  }

  test('合辑按文件中明确的集数区间分段，独立于电视版', () {
    final cut = split([
      '[Moozzi2] Movie Edition - 02 [ EP.05~08 ] (BD 1920x1080 x.264 DTS-HDMA).mkv',
      '[Moozzi2] Movie Edition - 01 [ EP.01~04 ] (BD 1920x1080 x.264 DTS-HDMA).mkv',
      '[Moozzi2] Movie Edition - 03 [ EP.09~12 ] (BD 1920x1080 x.264 DTS-HDMA).mkv',
    ]);
    expect(cut.inventory.main.map((i) => (i.episode, i.episodeEnd)), [(1, 4), (5, 8), (9, 12)]);
    expect(cut.assignments.map((i) => (i.episode, i.episodeEnd)), unorderedEquals([(5, 8), (1, 4), (9, 12)]));
    expect(cut.inventory.episodes, hasLength(12));
    expect(cut.inventory.title, contains('星之旅'));
  });

  test('只有合辑序号时按卷保留，不虚构正片范围，不以版本目录作为片名', () {
    final cut = split([
      for (final n in ['04 END', '02', '01', '03'])
        'Movie Edition/[Shiniori-Raws] Star Trip Movie Edition - $n (BD 1920x1080 x265 10bit FLAC).mkv',
    ]);
    expect(cut.inventory.main.map((i) => i.episode), [1, 2, 3, 4]);
    expect(cut.assignments.map((i) => i.episodeEnd), everyElement(isNull));
    expect(cut.inventory.title, contains('星之旅'));
    expect(cut.inventory.title, isNot('Movie Edition'));
  });

  test('同段不同压制仍是一个播放单元，不能按文件顺序补号', () {
    final cut = split([
      '[Moozzi2] Movie Edition - 01 [ EP.01~04 ] (BD 1920x1080).mkv',
      '[A-Raws] Movie Edition - 01 [ EP.01~04 ] (BD 1280x720).mkv',
      '[Moozzi2] Movie Edition - 02 [ EP.05~08 ] (BD 1920x1080).mkv',
    ]);
    expect(cut.inventory.main.map((i) => i.files.length), [2, 1]);
    expect(cut.assignments.map((i) => i.episode), unorderedEquals([1, 1, 5]));
  });

  test('同一部电影多个分辨率不拆为不同集', () {
    final cut = split([
      '[A-Raws] Star Trip Movie Edition (BD 1920x1080).mkv',
      '[B-Raws] Star Trip Movie Edition (BD 1280x720).mkv',
    ]);
    expect(cut.inventory.main, hasLength(1));
    expect(cut.inventory.main.single.files, hasLength(2));
    expect(cut.assignments.map((i) => i.episode), everyElement(isNull));
  });
}
