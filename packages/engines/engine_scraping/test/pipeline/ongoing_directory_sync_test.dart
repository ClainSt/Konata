import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

final class _Gateway implements MediaSourceGateway {
  final roots = <String>[];
  final files = <String, List<RemoteEntry>>{};
  void Function()? onList;

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    roots.add(relativePath);
    onList?.call();
    return files[relativePath] ?? (throw StateError('意外目录 $relativePath'));
  }

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) => throw StateError('巡检不能读取媒体内容');

  @override
  Future<String?> testConnection() async => null;

  @override
  Future<void> close() async {}
}

ScrapePipeline _pipeline(StorageScrapeRepository repo, _Gateway gateway) =>
    ScrapePipeline(
      repository: repo,
      tmdbService: TmdbService(
        httpClient: TmdbHttpClient(
          config: const TmdbNetworkConfig(credential: 'fixture'),
          scheduler: PriorityHttpScheduler(),
          httpClient: MockClient((_) async => throw StateError('不应访问外部网络')),
        ),
      ),
      gatewayBuilder: (_) async => gateway,
      computeWorker: const ScrapeComputeWorker(useIsolate: false),
    );

void main() {
  for (final mode in ['兄弟季', '范围外', '并发占用', '多根', '源根']) {
    test('$mode目录只保留本作归属，不接管兄弟作品的文件和锁', () async {
      final (:bundle, :repository) = openTestScrapeDatabase();
      final library = bundle.library;
      const source = SourceId.trusted('s');
      const own = WorkId.trusted('own');
      const sibling = WorkId.trusted('sibling');
      library.mediaSources.upsert(
        const MediaSourceRecord(
          id: source,
          label: '测试',
          kind: MediaSourceKind.local,
          location: 'D:/测试',
        ),
      );
      library.works.upsert(const WorkRecord(id: own, title: 'Show'));
      library.works.upsert(const WorkRecord(id: sibling, title: 'Other'));
      final gateway = _Gateway();
      const parent = "动画/Show_100%'";
      final folder = switch (mode) {
        '兄弟季' => '$parent/Season 1',
        '源根' => '',
        _ => parent,
      };
      String path(String dir, String file) => dir.isEmpty ? file : '$dir/$file';
      RemoteEntry entry(String file) => RemoteEntry(
        name: file.split('/').last,
        relativePath: file,
        isDirectory: false,
        size: 4096,
      );
      void save(WorkId work, String id, String file) {
        library.mediaVariants.upsert(
          MediaVariantRecord(
            id: VariantId(id),
            workId: work,
            sourceId: source,
            fileName: file.split('/').last,
            relativePath: file,
            fileSize: 4096,
            workLocked: true,
            mappingLocked: true,
          ),
        );
      }

      for (var i = 1; i <= 3; i++) {
        final dir = mode == '多根' && i == 3 ? '多根目录' : folder;
        final file = path(dir, 'Show - 0$i.mkv');
        save(own, 'v$i', file);
        (gateway.files[dir] ??= []).add(entry(file));
      }
      final other = switch (mode) {
        '兄弟季' => '$parent/Season 2/Other.mkv',
        '范围外' => '无关目录/Other.mkv',
        _ => path(folder, 'Show - 04.mkv'),
      };
      void occupy() => save(sibling, 'locked', other.replaceAll('/', '\\'));
      if (mode == '并发占用') {
        gateway.onList = occupy;
      } else {
        occupy();
      }
      if (mode != '兄弟季') gateway.files[folder]!.add(entry(other));
      final result = await _pipeline(
        repository,
        gateway,
      ).syncSingleWorkDirectory(own.value);
      expect(result.changed, isFalse);
      expect(result.skippedDueToError, mode == '并发占用');
      expect(gateway.roots, unorderedEquals(gateway.files.keys));
      expect(
        (await repository.getVariantsByWork(own.value)).map((v) => v.id),
        unorderedEquals(['v1', 'v2', 'v3']),
      );
      final protected = (await repository.getVariantsByWork(
        sibling.value,
      )).single;
      expect(protected.id, 'locked');
      expect(protected.workLocked, isTrue);
      expect(protected.mappingLocked, isTrue);
    });
  }

  test('同源十二部目录未变时仅访问各作品范围，保留所有版本', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    const source = SourceId.trusted('s');
    final gateway = _Gateway();
    final library = bundle.library;
    library.mediaSources.upsert(
      const MediaSourceRecord(
        id: source,
        label: '测试',
        kind: MediaSourceKind.local,
        location: 'D:/测试',
      ),
    );
    library.engine.runTransaction((tx) {
      for (var i = 0; i < 300; i++) {
        final work = WorkId('work-$i');
        library.works.upsertInTx(tx, WorkRecord(id: work, title: '作品$i'));
        final folder = '动画/作品$i';
        for (var j = 1; j <= 12; j++) {
          final filename = '作品$i - $j.mkv';
          final path = '$folder/$filename';
          library.mediaVariants.upsertInTx(
            tx,
            MediaVariantRecord(
              id: VariantId('v-$i-$j'),
              workId: work,
              sourceId: source,
              relativePath: path,
              fileName: filename,
              fileSize: 4096,
              assetKind: AssetKind.video,
            ),
          );
          if (i < 12) {
            (gateway.files[folder] ??= []).add(
              RemoteEntry(
                name: filename,
                relativePath: path,
                isDirectory: false,
                size: 4096,
              ),
            );
          }
        }
      }
    });
    final samples = <int>[];
    for (var round = 0; round <= 5; round++) {
      gateway.roots.clear();
      final pipeline = _pipeline(repository, gateway);
      final timer = Stopwatch()..start();
      final results = [
        for (var i = 0; i < 12; i++)
          await pipeline.syncSingleWorkDirectory('work-$i'),
      ];
      if (round > 0) samples.add(timer.elapsedMicroseconds);
      expect(results.every((r) => !r.changed && !r.skippedDueToError), isTrue);
      expect(gateway.roots, [for (var i = 0; i < 12; i++) '动画/作品$i']);
    }
    expect(await repository.getVariantsBySource(source.value), hasLength(3600));
    stdout.writeln('同源 3600 版本巡检 12 部无变更耗时（微秒）$samples');
  });
}
