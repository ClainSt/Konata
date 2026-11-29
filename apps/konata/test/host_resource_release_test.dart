import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
