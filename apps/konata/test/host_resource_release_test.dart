import 'dart:io';

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_sources/engine_sources.dart';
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

  test('装配失败释放已取得资源且保留原始异常', () async {
    final root = Directory.systemTemp.createTempSync('konata_host_init_');
    addTearDown(() => root.deleteSync(recursive: true));
    final failure = StateError('fixture initialization failure');
    final surface = _FailingSurface();
    final client = _TrackingHttpClient();
    KonataDatabaseBundle? acquired;
    addTearDown(() async {
      final databases = acquired;
      if (databases != null && !databases.library.engine.isClosed) {
        await databases.close();
      }
      if (client.closeCount == 0) client.close();
    });
    await expectLater(
      KonataBootstrapContext.initialize(
        platform: KonataPlatform.androidPhone,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        httpClient: client,
        androidSurfacePort: surface,
        useInMemoryDatabases: true,
        externalPlayerStoreBuilder: (databases) {
          acquired = databases;
          throw failure;
        },
      ),
      throwsA(same(failure)),
    );
    expect(acquired, isNotNull);
    expect(acquired!.library.engine.isClosed, isTrue);
    expect(acquired!.userState.engine.isClosed, isTrue);
    expect(acquired!.isCacheOpen, isFalse);
    expect(surface.disposeCount, 1);
    expect(client.closeCount, 1);
  });

  test('根路径解析提前失败也释放已移交的平台与网络资源', () async {
    final root = _FailingStorageRoot();
    final surface = _FailingSurface();
    final client = _TrackingHttpClient();
    addTearDown(() {
      if (client.closeCount == 0) client.close();
    });
    await expectLater(
      KonataBootstrapContext.initialize(
        platform: KonataPlatform.androidPhone,
        storageRoot: root,
        secureStorage: InMemorySecureStorage(),
        httpClient: client,
        androidSurfacePort: surface,
        useInMemoryDatabases: true,
      ),
      throwsA(same(root.failure)),
    );
    expect(surface.disposeCount, 1);
    expect(client.closeCount, 1);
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

final class _TrackingHttpClient extends KonataHttpClient {
  _TrackingHttpClient() : super(config: const KonataNetworkConfig());

  int closeCount = 0;

  @override
  void close() {
    closeCount++;
    super.close();
  }
}

final class _FailingStorageRoot implements StorageRootPort {
  final failure = StateError('fixture root resolution failure');

  @override
  Future<String> resolveAppRootPath() async => throw failure;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
