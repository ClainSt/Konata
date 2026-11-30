import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 从 Flutter 测试宿主路径解析同一 SDK 的真实 Dart 虚拟机，不依赖外部命令包装器。
String _dartExecutable() {
  final binary = Platform.isWindows ? 'dart.exe' : 'dart';
  var dir = File(Platform.resolvedExecutable).parent;
  while (true) {
    final candidate = File('${dir.path}/dart-sdk/bin/$binary');
    if (candidate.existsSync()) return candidate.path;
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null) {
    final candidate = File('$flutterRoot/bin/cache/dart-sdk/bin/$binary');
    if (candidate.existsSync()) return candidate.path;
  }
  throw StateError('无法定位当前 Flutter SDK 的 Dart 虚拟机');
}

void main() {
  const limit = Duration(seconds: 60);
  late Directory root;
  late String dart;

  setUp(() async {
    dart = _dartExecutable();
    final parent = Directory('.dart_tool/konata-webdav-process-proof').absolute;
    await parent.create(recursive: true);
    root = await parent.createTemp('case-');
    addTearDown(() => root.delete(recursive: true));
  });

  Future<Process> start(String mode) => Process.start(dart, [
    'run',
    'test/webdav_config_process_worker.dart',
    root.path,
    mode,
  ], workingDirectory: Directory.current.path);

  Future<({int code, String output, String errors})> run(String mode) async {
    final child = await start(mode);
    final stdout = child.stdout.transform(utf8.decoder).join();
    final stderr = child.stderr.transform(utf8.decoder).join();
    try {
      final code = await child.exitCode.timeout(limit);
      return (
        code: code,
        output: await stdout.timeout(limit),
        errors: await stderr.timeout(limit),
      );
    } finally {
      child.kill();
    }
  }

  Future<Map<String, dynamic>> inspect() async {
    final result = await run('inspect');
    expect(result.code, 0, reason: result.errors);
    return jsonDecode(result.output.trim().split('\n').last)
        as Map<String, dynamic>;
  }

  test('真实独立进程竞争发布：旧进程恢复执行后拒绝覆盖胜出版本', () async {
    final seed = await run('seed');
    expect(seed.code, 0, reason: seed.errors);
    final child = await start('pause');
    final ready = Completer<void>();
    final lines = <String>[];
    final sub = child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          lines.add(line);
          if (line == 'STAGED' && !ready.isCompleted) ready.complete();
        });
    final stderr = child.stderr.transform(utf8.decoder).join();
    try {
      await ready.future.timeout(limit);
      final winner = await run('winner');
      expect(winner.code, 0, reason: winner.errors);
      child.stdin.writeln('resume');
      await child.stdin.flush();
      final result = await child.exitCode.timeout(limit);
      expect(result, 73, reason: await stderr.timeout(limit));
      expect(lines, contains('CONFLICT'));
      expect(await inspect(), {
        'address': 'https://fixture.invalid/winner',
        'matches': true,
        'slots': 1,
      });
    } finally {
      child.kill();
      await sub.cancel();
      await child.stdin.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final mode in ['before-publish', 'after-publish']) {
    test('真实进程异常退出后配置引用与密码仍一致：$mode', () async {
      final seed = await run('seed');
      expect(seed.code, 0, reason: seed.errors);
      final crash = await run(mode);
      expect(
        crash.code,
        mode == 'before-publish' ? 81 : 82,
        reason: crash.errors,
      );
      final loaded = await inspect();
      expect(
        loaded['address'],
        mode == 'before-publish'
            ? 'https://fixture.invalid/old'
            : 'https://fixture.invalid/candidate',
      );
      expect(loaded['matches'], isTrue);
      // 发布前被杀死的未引用槽暂时保留，不允许无归属证据的全局扫除；
      // 发布后有明确退役引用，重新读取必须完成清理。
      expect(loaded['slots'], mode == 'before-publish' ? 2 : 1);
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
