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
  late Directory suite;
  late String worker;

  setUpAll(() async {
    final parent = Directory('.dart_tool/konata-webdav-process-proof').absolute;
    await parent.create(recursive: true);
    suite = await parent.createTemp('suite-');
    // 只编译一次并带上 SQLite 原生库。每次握手仍启动独立进程，避免冷启动编译占用锁竞争的时限。
    final build = await Process.run(_dartExecutable(), [
      'build',
      'cli',
      '--target=test/webdav_config_process_worker.dart',
      '--output=${suite.path}',
    ]);
    expect(build.exitCode, 0, reason: '${build.stdout}\n${build.stderr}');
    final suffix = Platform.isWindows ? '.exe' : '';
    worker = '${suite.path}/bundle/bin/webdav_config_process_worker$suffix';
    expect(File(worker).existsSync(), isTrue);
  });

  tearDownAll(() => suite.delete(recursive: true));

  setUp(() async {
    root = await suite.createTemp('case-');
    addTearDown(() => root.delete(recursive: true));
  });

  Future<Process> start(String mode) => Process.start(worker, [root.path, mode]);

  Future<({int code, String output, String errors})> run(String mode) async {
    final child = await start(mode);
    final stdout = child.stdout.transform(utf8.decoder).join();
    final stderr = child.stderr.transform(utf8.decoder).join();
    try {
      final code = await child.exitCode.timeout(limit);
      return (code: code, output: await stdout.timeout(limit), errors: await stderr.timeout(limit));
    } finally {
      child.kill();
    }
  }

  Future<Map<String, dynamic>> inspect() async {
    final result = await run('inspect');
    expect(result.code, 0, reason: result.errors);
    return jsonDecode(result.output.trim().split('\n').last) as Map<String, dynamic>;
  }

  test('真实独立进程竞争发布：旧进程恢复执行后拒绝覆盖胜出版本', () async {
    final seed = await run('seed');
    expect(seed.code, 0, reason: seed.errors);
    final child = await start('pause');
    final ready = Completer<void>();
    final lines = <String>[];
    final sub = child.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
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
      expect(await inspect(), {'address': 'https://fixture.invalid/winner', 'matches': true, 'slots': 1});
    } finally {
      child.kill();
      await sub.cancel();
      await child.stdin.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('登记暂存槽后异常退出，仅回收有归属的槽', () async {
    final seed = await run('journal-seed');
    expect(seed.code, 0, reason: seed.errors);
    const unknown = 'konata_sync_webdav_password_secret_v2_ffffffffffffffffffffffffffffffff';
    final untracked = File('${root.path}/fixture-vault/$unknown');
    await untracked.writeAsString('fixture-untracked', flush: true);
    final crash = await run('journal-before-publish');
    expect(crash.code, 81, reason: crash.errors);
    final result = await run('journal-inspect');
    expect(result.code, 0, reason: result.errors);
    expect(jsonDecode(result.output.trim().split('\n').last), {
      'address': 'https://fixture.invalid/old',
      'matches': true,
      'slots': 2,
    });
    expect(await untracked.readAsString(), 'fixture-untracked');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('暂存所有者存活时禁止并发回收，退出后可继续读取', () async {
    final seed = await run('journal-seed');
    expect(seed.code, 0, reason: seed.errors);
    final child = await start('journal-pause');
    final ready = Completer<void>();
    final sub = child.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      if (line == 'STAGED' && !ready.isCompleted) ready.complete();
    });
    final stderr = child.stderr.transform(utf8.decoder).join();
    try {
      await ready.future.timeout(limit);
      final competing = await run('journal-winner');
      expect(competing.code, 74, reason: competing.errors);
      expect(competing.output, contains('BUSY'));
      final inspecting = await run('journal-inspect');
      expect(inspecting.code, 74, reason: inspecting.errors);
      child.stdin.writeln('resume');
      await child.stdin.flush();
      expect(await child.exitCode.timeout(limit), 0, reason: await stderr.timeout(limit));
      final result = await run('journal-inspect');
      expect(result.code, 0, reason: result.errors);
      expect(jsonDecode(result.output.trim().split('\n').last), {
        'address': 'https://fixture.invalid/candidate',
        'matches': true,
        'slots': 1,
      });
    } finally {
      child.kill();
      await child.exitCode.timeout(limit);
      await sub.cancel();
      await child.stdin.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('已发布的暂存槽异常退出后仍作为生效密码保留', () async {
    expect((await run('journal-seed')).code, 0);
    expect((await run('journal-after-publish')).code, 82);
    final result = await run('journal-inspect');
    expect(result.code, 0, reason: result.errors);
    expect(jsonDecode(result.output.trim().split('\n').last), {
      'address': 'https://fixture.invalid/candidate',
      'matches': true,
      'slots': 1,
    });
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('回收失败后保留登记和原生效密码，下次读取完成回收', () async {
    expect((await run('journal-seed')).code, 0);
    expect((await run('journal-before-publish')).code, 81);
    final failure = await run('journal-inspect-fail-delete');
    expect(failure.code, 74, reason: failure.errors);
    final unchanged = await inspect();
    expect(unchanged, {'address': 'https://fixture.invalid/old', 'matches': true, 'slots': 2});
    final retry = await run('journal-inspect');
    expect(retry.code, 0, reason: retry.errors);
    expect(jsonDecode(retry.output.trim().split('\n').last), {
      'address': 'https://fixture.invalid/old',
      'matches': true,
      'slots': 1,
    });
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('无效登记拒绝读写，不触碰健康凭据或无关槽', () async {
    expect((await run('journal-seed')).code, 0);
    final unrelated = File('${root.path}/fixture-vault/fixture_unrelated_credential');
    await unrelated.writeAsString('fixture-unrelated', flush: true);
    expect((await run('journal-corrupt')).code, 0);
    for (final mode in ['journal-inspect', 'journal-winner']) {
      final blocked = await run(mode);
      expect(blocked.code, 74, reason: blocked.errors);
      expect(await unrelated.readAsString(), 'fixture-unrelated');
      expect(await inspect(), {'address': 'https://fixture.invalid/old', 'matches': true, 'slots': 1});
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final mode in ['before-publish', 'after-publish']) {
    test('真实进程异常退出后配置引用与密码仍一致：$mode', () async {
      final seed = await run('seed');
      expect(seed.code, 0, reason: seed.errors);
      final crash = await run(mode);
      expect(crash.code, mode == 'before-publish' ? 81 : 82, reason: crash.errors);
      final loaded = await inspect();
      expect(
        loaded['address'],
        mode == 'before-publish' ? 'https://fixture.invalid/old' : 'https://fixture.invalid/candidate',
      );
      expect(loaded['matches'], isTrue);
      // 发布前被杀死的未引用槽暂时保留，不允许无归属证据的全局扫除；
      // 发布后有明确退役引用，重新读取必须完成清理。
      expect(loaded['slots'], mode == 'before-publish' ? 2 : 1);
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
