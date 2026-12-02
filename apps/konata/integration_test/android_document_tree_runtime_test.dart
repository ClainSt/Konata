import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:android_file_picker/android_file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_document_tree_gateway.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_contracts/konata_contracts.dart';

/// 使用系统目录选择器授予隔离夹具真实持久读权限，再撤销当前打开的文件。
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('真实系统目录授权撤销、在途读取及重新授权', (tester) async {
    expect(Platform.isAndroid, isTrue);
    final root = await (await createAndroidStorageRoot()).resolveAppRootPath();
    expect(root, contains('com.anime.konata.android_saf_audit.validation'));
    const folder = String.fromEnvironment('KONATA_SAF_FIXTURE');
    expect(folder, matches(RegExp(r'^KonataSAFAudit-[0-9a-f]{32}$')));
    const file = 'KonataSAFMarker.bin';
    const length = 1300000;
    final tree = Uri(
      scheme: 'content',
      host: 'com.android.externalstorage.documents',
      pathSegments: ['tree', 'primary:Documents/$folder'],
    );
    Uri? ownedTree;
    final denied = isA<SourceAccessException>()
        .having((e) => e.kind, '错误分类', SourceAccessProblemKind.permission)
        .having((e) => e.message, '重新授权提示', '目录授权已失效，请重新选择本地目录');

    Future<AndroidDocumentTreeGateway> choose(int round) async {
      debugPrint('ANDROID_SAF_PICK_READY=$folder/$round');
      final picked = await const HostFilePickerAdapter().pickDirectory();
      expect(picked, isNotNull);
      final uri = Uri.parse(picked!);
      expect(uri.scheme, tree.scheme);
      expect(uri.host, tree.host);
      expect(uri.pathSegments, tree.pathSegments, reason: '不得授予夹具以外目录');
      ownedTree = uri;
      return AndroidDocumentTreeGateway.open(uri);
    }

    Future<void> release() async {
      final uri = ownedTree;
      if (uri == null) return;
      await AndroidSAFHandle(
        accessMode: AndroidSAFAccessMode.readOnly,
        uri: uri,
      ).releaseGrant();
      ownedTree = null;
    }

    void verifyBytes(List<int> bytes, int start, int count) {
      expect(bytes.length, count);
      for (var i = 0; i < bytes.length; i++) {
        if (bytes[i] != (start + i) % 251) {
          fail('夹具字节不一致，偏移 ${start + i}');
        }
      }
    }

    Future<void> verifyFile(AndroidDocumentTreeGateway gateway) async {
      final rows = await gateway.listDirectory('');
      expect(rows, hasLength(1));
      expect(rows.single.relativePath, file);
      expect(rows.single.size, length);
      expect(rows.single.isDirectory, isFalse);
      expect(await gateway.probeFileLength(file), length);
      final stream = await gateway.openByteRange(
        file,
        start: 100,
        endInclusive: 800000,
      );
      verifyBytes(await stream.expand((chunk) => chunk).toList(), 100, 799901);
    }

    AndroidDocumentTreeGateway? gateway;
    StreamIterator<List<int>>? iterator;
    try {
      await expectLater(AndroidDocumentTreeGateway.open(tree), throwsA(denied));
      gateway = await choose(1);
      await verifyFile(gateway);
      iterator = StreamIterator(await gateway.openByteRange(file, start: 0));
      expect(await iterator.moveNext(), isTrue);
      verifyBytes(iterator.current, 0, 512 * 1024);
      await release();
      // 旧会话及已打开的描述符不能继续绕过系统持久授权。
      await expectLater(iterator.moveNext(), throwsA(denied));
      await iterator.cancel();
      iterator = null;
      await expectLater(gateway.listDirectory(''), throwsA(denied));
      await expectLater(gateway.probeFileLength(file), throwsA(denied));
      await expectLater(
        AndroidDocumentTreeGateway.open(tree),
        throwsA(denied),
      );
      expect(await gateway.testConnection(), '目录授权已失效，请重新选择本地目录');
      await gateway.close();
      await gateway.close();
      gateway = null;
      gateway = await choose(2);
      await verifyFile(gateway);
      await gateway.close();
      gateway = null;
      await release();
      await expectLater(
        AndroidDocumentTreeGateway.open(tree),
        throwsA(denied),
      );
      expect(tester.takeException(), isNull);
      final view = binding.platformDispatcher.views.first;
      final evidence = {
        'fixture': folder,
        'platform':
            view.physicalSize.shortestSide / view.devicePixelRatio >= 600
            ? 'androidTablet'
            : 'androidPhone',
        'realPersistedGrant': true,
        'crossChunkRead': true,
        'activeFileRevocation': true,
        'oldSessionDenied': true,
        'newSessionDenied': true,
        'permissionMessage': true,
        'regrantedRead': true,
        'finalRelease': true,
      };
      debugPrint('ANDROID_DOCUMENT_TREE_EVIDENCE=${jsonEncode(evidence)}');
    } finally {
      await iterator?.cancel();
      await gateway?.close();
      await release();
    }
  }, timeout: const Timeout(Duration(minutes: 6)));
}
