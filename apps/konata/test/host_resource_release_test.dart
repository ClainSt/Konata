import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('原生表面释放异常不阻断后续关闭，并发退出只执行一次', () async {
    final root = Directory.systemTemp.createTempSync('konata_host_release_');
    addTearDown(() => root.deleteSync(recursive: true));
    final surface = _FailingSurface();
    final boot = await KonataBootstrapContext.initialize(
      platform: KonataPlatform.androidPhone,
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
      secureStorage: InMemorySecureStorage(),
      androidSurfacePort: surface,
      useInMemoryDatabases: true,
      autoStartDetailWarmupAndBackfill: false,
      autoStartOngoingWorksSync: false,
    );
    final pool = boot.webDavPool;
    final origin = Uri.parse('https://dav.example.invalid/');
    pool.acquireClient(rootUri: origin);
    final first = boot.dispose();
    final second = boot.dispose();
    final results = await Future.wait([
      for (final future in [first, second])
        future.then<Object?>((_) => null, onError: (Object error) => error),
    ]);
    expect(results, [same(surface.failure), same(surface.failure)]);
    expect(surface.disposeCount, 1);
    expect(pool.activeHostCount, 0);
    expect(() => pool.acquireClient(rootUri: origin), throwsStateError);
    expect(boot.databases.library.engine.isClosed, isTrue);
    expect(boot.databases.userState.engine.isClosed, isTrue);
  });

  for (final platform in KonataPlatform.values) {
    test('宿主 ${platform.name} 退出后释放共享 WebDAV 连接池', () async {
      final root = Directory.systemTemp.createTempSync('konata_host_release_');
      addTearDown(() => root.deleteSync(recursive: true));
      final boot = await KonataBootstrapContext.initialize(
        platform: platform,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      final pool = boot.webDavPool;
      final origin = Uri.parse('https://dav.example.invalid/');
      try {
        pool.acquireClient(rootUri: origin);
        expect(pool.activeHostCount, 1);
        expect(boot.databases.isCacheOpen, isFalse);
      } finally {
        await boot.dispose();
      }
      expect(pool.activeHostCount, 0);
      expect(() => pool.acquireClient(rootUri: origin), throwsStateError);
    });
  }
}

final class _FailingSurface implements AndroidVideoSurfacePort {
  final failure = StateError('fixture surface release failure');
  int disposeCount = 0;

  @override
  Future<void> dispose() async {
    disposeCount++;
    await Future<void>.delayed(Duration.zero);
    throw failure;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
