import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_scraping/src/pipeline/scoped_ghost_work_pruner.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

final class _ControlledGateway implements MediaSourceGateway {
  final entered = Completer<String>();
  final reply = Completer<List<RemoteEntry>>();

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) {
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

void main() {
  for (final scenario in ['取消', '确实缺失', '权限错误', '目录存在']) {
    test('局部清理等待源端目录期间：$scenario', () async {
      final db = openTestScrapeDatabase();
      final repository = db.repository;
      const sourceId = 'fixture-source';
      await repository.upsertMediaSource(
        const MediaSource(
          id: sourceId,
          kind: MediaSourceKind.webdav,
          label: '隔离源',
          location: 'https://fixture.invalid/dav',
        ),
      );
      await repository.upsertWork(const Work(id: 'old', title: '同名作品'));
      await repository.upsertWork(const Work(id: 'new', title: '同名作品'));
      await repository.upsertMediaVariant(
        const MediaVariant(
          id: 'old-file',
          workId: 'old',
          sourceId: sourceId,
          relativePath: 'Old/Anime/episode01.mkv',
          fileName: 'episode01.mkv',
          fileSize: 1,
        ),
      );
      await repository.upsertMediaVariant(
        const MediaVariant(
          id: 'new-file',
          workId: 'new',
          sourceId: sourceId,
          relativePath: 'New/Anime/episode01.mkv',
          fileName: 'episode01.mkv',
          fileSize: 1,
        ),
      );
      final gateway = _ControlledGateway();
      var cancelled = false;
      final pending = pruneMovedOutOfScopeGhostWorks(
        repository: repository,
        gateway: gateway,
        sourceId: sourceId,
        sourceKind: MediaSourceKind.webdav,
        newlyActiveWorkIds: {'new'},
        scopedRoots: ['New'],
        isCancelled: () => cancelled,
      );
      expect(await gateway.entered.future, 'Old');
      if (scenario == '取消') cancelled = true;
      if (scenario == '权限错误') {
        gateway.reply.completeError(
          const SourceAccessException(
            SourceAccessProblemKind.permission,
            '夹具权限不足',
          ),
        );
      } else {
        gateway.reply.complete([
          if (scenario == '目录存在')
            const RemoteEntry(
              name: 'Anime',
              relativePath: 'Old/Anime',
              isDirectory: true,
            ),
        ]);
      }
      await pending;
      final shouldRetain = scenario != '确实缺失';
      expect(
        await repository.findWorkById('old'),
        shouldRetain ? isNotNull : isNull,
      );
      expect(
        await repository.getVariantsByWork('old'),
        shouldRetain ? hasLength(1) : isEmpty,
      );
      expect(await repository.findWorkById('new'), isNotNull);
      expect(await repository.getVariantsByWork('new'), hasLength(1));
    });
  }
}
