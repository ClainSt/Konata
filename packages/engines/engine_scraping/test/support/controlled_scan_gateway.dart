import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart'
    show DirectoryScanSnapshotStore;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';

final class ControlledScanGateway implements MediaSourceGateway {
  final entered = Completer<String>();
  final reply = Completer<List<RemoteEntry>>();
  Future<List<RemoteEntry>> Function(String path)? again;

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) {
    if (entered.isCompleted) {
      if (again != null) return again!(relativePath);
      throw const SourceAccessException(
        SourceAccessProblemKind.path,
        '上级目录不可达',
      );
    }
    entered.complete(relativePath);
    return reply.future;
  }

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async => throw StateError('清理阶段不得读取文件内容');

  @override
  Future<String?> testConnection() async => null;

  @override
  Future<void> close() async {}
}

ScrapePipeline offlineScanPipeline(
  StorageScrapeRepository repo,
  ControlledScanGateway gateway, {
  DirectoryScanSnapshotStore? cache,
}) => ScrapePipeline(
  snapshotStore: cache,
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
