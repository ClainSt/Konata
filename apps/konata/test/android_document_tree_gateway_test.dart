import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/android_document_tree_gateway.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('konata/document_tree_test');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  const fileLength = 2 * 1024 * 1024;
  final tree = Uri.parse('content://test/tree/root');

  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final args = call.arguments as Map<Object?, Object?>;
      return switch (call.method) {
        'openRoot' => 1,
        'list' => [
          {
            'name': '01.mkv',
            'directory': false,
            'size': fileLength,
            'modified': 1,
          },
        ],
        'stat' => {'size': fileLength, 'modified': 1},
        'openFile' => {'handle': 2, 'size': fileLength},
        'readFile' => Uint8List.fromList(
          List.generate(
            args['count'] as int,
            (i) => ((args['offset'] as int) + i) % 251,
          ),
        ),
        'closeFile' || 'closeRoot' => null,
        _ => throw MissingPluginException(),
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('授权目录枚举、版本与跨块精确读取，不复制整个文件', () async {
    final gateway = await AndroidDocumentTreeGateway.open(
      tree,
      channel: channel,
    );
    addTearDown(gateway.close);
    final entries = await gateway.listDirectory('');
    expect(entries.single.relativePath, '01.mkv');
    expect(entries.single.size, fileLength);
    expect(await gateway.probeFileMetadata('01.mkv'), (
      length: fileLength,
      validator: 'mtime:1000',
    ));
    final bytes = await (await gateway.openByteRange(
      '01.mkv',
      start: 100,
      endInclusive: 800000,
    )).expand((v) => v).toList();
    expect(bytes.length, 799901);
    expect(bytes.first, 100 % 251);
    expect(bytes.last, 800000 % 251);
    final reads = calls.where((c) => c.method == 'readFile').toList();
    expect(reads, hasLength(2));
    expect(
      (reads.first.arguments as Map<Object?, Object?>)['count'],
      512 * 1024,
    );
    expect(calls.last.method, 'closeFile');
  });

  test('取消范围订阅释放文件，路径越界在发起原生请求前拒绝', () async {
    final gateway = await AndroidDocumentTreeGateway.open(
      tree,
      channel: channel,
    );
    await expectLater(gateway.listDirectory('../outside'), throwsArgumentError);
    expect(calls.map((c) => c.method), ['openRoot']);
    final stream = await gateway.openByteRange('01.mkv', start: 0);
    await stream.take(1).drain<void>();
    expect(calls.last.method, 'closeFile');
    await gateway.close();
    await gateway.close();
    expect(calls.where((c) => c.method == 'closeRoot'), hasLength(1));
  });

  test('关闭后取消迟到预取，不再打开原生句柄', () async {
    final gateway = await AndroidDocumentTreeGateway.open(
      tree,
      channel: channel,
    );
    final lazy = await gateway.openByteRange('01.mkv', start: 0);
    await gateway.close();
    await lazy.listen(null).cancel();
    expect(calls.map((c) => c.method), ['openRoot', 'closeRoot']);
    await expectLater(
      gateway.openByteRange('01.mkv', start: 0),
      throwsStateError,
    );
  });

  test('关闭时在途读取完成不交付字节', () async {
    final started = Completer<void>();
    final read = Completer<Uint8List>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'openRoot':
          return 1;
        case 'openFile':
          return {'handle': 2, 'size': fileLength};
        case 'readFile':
          started.complete();
          return read.future;
        case 'closeRoot':
          return null;
        default:
          throw MissingPluginException();
      }
    });
    final gateway = await AndroidDocumentTreeGateway.open(
      tree,
      channel: channel,
    );
    final stream = await gateway.openByteRange('01.mkv', start: 0);
    final data = stream.toList();
    await started.future;
    await gateway.close();
    read.completeError(PlatformException(code: 'io'));
    expect(await data, isEmpty);
    expect(calls.where((c) => c.method == 'closeRoot'), hasLength(1));
    expect(calls.where((c) => c.method == 'closeFile'), isEmpty);
  });

  test('活跃读取失败不能变成正常文件结尾', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'openRoot' => 1,
        'openFile' => {'handle': 2, 'size': fileLength},
        'readFile' => throw PlatformException(code: 'io'),
        'closeFile' || 'closeRoot' => null,
        _ => throw MissingPluginException(),
      };
    });
    final gateway = await AndroidDocumentTreeGateway.open(
      tree,
      channel: channel,
    );
    final stream = await gateway.openByteRange('01.mkv', start: 0);
    await expectLater(
      stream.drain<void>(),
      throwsA(isA<SourceAccessException>()),
    );
    expect(calls.last.method, 'closeFile');
    await gateway.close();
  });

  for (final failRead in [true, false]) {
    test('句柄释放失败保留首要异常：读取失败=$failRead', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'openRoot' => 1,
          'openFile' => {'handle': 2, 'size': fileLength},
          'readFile' =>
            failRead
                ? throw PlatformException(
                    code: 'permission',
                    message: 'fixture-read-secret',
                  )
                : Uint8List.fromList([1, 2, 3, 4]),
          'closeFile' => throw PlatformException(
            code: 'path',
            message: 'fixture-release-secret',
          ),
          'closeRoot' => null,
          _ => throw MissingPluginException(),
        };
      });
      final log = DiagnosticLogStore();
      final gateway = await AndroidDocumentTreeGateway.open(
        tree,
        channel: channel,
        diagnosticLog: log,
      );
      addTearDown(gateway.close);
      final stream = await gateway.openByteRange(
        '01.mkv',
        start: 0,
        endInclusive: 3,
      );
      await expectLater(
        stream.drain<void>(),
        throwsA(
          isA<SourceAccessException>().having(
            (e) => e.kind,
            '首要故障分类',
            failRead
                ? SourceAccessProblemKind.permission
                : SourceAccessProblemKind.path,
          ),
        ),
      );
      expect(calls.where((c) => c.method == 'closeFile'), hasLength(1));
      final event = log.snapshotEvents().singleWhere(
        (event) => event.code == 'DOCUMENT_TREE_FILE_RELEASE_FAILED',
      );
      expect(event.context['readFailed'], failRead.toString());
      expect(event.context['kind'], SourceAccessProblemKind.path.name);
      final report = await log.buildJsonBundle();
      expect(report, isNot(contains('fixture-read-secret')));
      expect(report, isNot(contains('fixture-release-secret')));
      await gateway.close();
      expect(calls.where((c) => c.method == 'closeRoot'), hasLength(1));
    });
  }
  test('撤销授权提供可恢复的明确提示', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'permission');
    });
    await expectLater(
      AndroidDocumentTreeGateway.open(tree, channel: channel),
      throwsA(
        isA<SourceAccessException>().having(
          (e) => e.kind,
          'kind',
          SourceAccessProblemKind.permission,
        ),
      ),
    );
  });
}
