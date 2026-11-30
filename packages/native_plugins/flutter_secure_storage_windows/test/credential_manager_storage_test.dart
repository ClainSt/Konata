import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage_windows/flutter_secure_storage_windows.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late FlutterSecureStorageWindows storage;
  late List<String> legacyReads;
  const options = <String, String>{};

  setUp(() async {
    final root = Directory('.dart_tool/konata-credential-audit');
    await root.create(recursive: true);
    directory = await root.createTemp('dpapi-');
    legacyReads = [];
    storage = FlutterSecureStorageWindows(
      directory: directory,
      readLegacy: (key) async {
        legacyReads.add(key);
        return null;
      },
    );
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  File encryptedFile(String key) =>
      File('${directory.path}/${base64Url.encode(utf8.encode(key))}.bin');

  test('隔离目录内真实 DPAPI 写入、读取及删除墓碑', () async {
    const key = 'audit-credential';
    const value = 'synthetic-token-秘密';
    expect(await storage.read(key: key, options: options), isNull);
    expect(legacyReads, [key]);
    await storage.write(key: key, value: value, options: options);
    expect(await storage.containsKey(key: key, options: options), isTrue);
    expect(await storage.read(key: key, options: options), value);
    expect(await encryptedFile(key).readAsBytes(),
        isNot(containsAll(utf8.encode(value))));
    await storage.delete(key: key, options: options);
    expect(await storage.read(key: key, options: options), isNull);
    expect(legacyReads, [key]);
  }, skip: !Platform.isWindows);

  test('真实 DPAPI 损坏密文不可伪装成不存在且不得回写或重新迁移', () async {
    const key = 'audit-damaged';
    await storage.write(key: key, value: 'synthetic-value', options: options);
    final file = encryptedFile(key);
    final damaged = [1, 2, 3, 4];
    await file.writeAsBytes(damaged, flush: true);
    await expectLater(
        storage.read(key: key, options: options), throwsA(isA<StateError>()));
    expect(await file.readAsBytes(), damaged);
    expect(legacyReads, isEmpty);
    await storage.write(key: key, value: 'replacement', options: options);
    expect(await storage.read(key: key, options: options), 'replacement');
  }, skip: !Platform.isWindows);

  test('凭据路径被非普通文件占用时禁止旧凭据迁移', () async {
    const key = 'audit-occupied';
    final occupied = Directory(encryptedFile(key).path);
    await occupied.create();
    await expectLater(
        storage.read(key: key, options: options), throwsA(isA<StateError>()));
    expect(occupied.existsSync(), isTrue);
    expect(legacyReads, isEmpty);
  }, skip: !Platform.isWindows);

  test('批量枚举忽略无效文件名并保留健康凭据', () async {
    final malformed = File('${directory.path}/!.bin');
    await malformed.writeAsBytes([1, 2, 3], flush: true);
    await storage.write(key: 'healthy', value: 'ok', options: options);
    expect(await storage.readAll(options: options), {'healthy': 'ok'});
    expect(await malformed.readAsBytes(), [1, 2, 3]);
    expect(legacyReads, isEmpty);
  }, skip: !Platform.isWindows);

  test('超限密文拒绝读取，健康凭据仍可独立读取', () async {
    const key = 'audit-oversized';
    await encryptedFile(key)
        .writeAsBytes(List.filled(1024 * 1024 + 1, 0), flush: true);
    await storage.write(key: 'healthy', value: 'ok', options: options);
    await expectLater(
        storage.read(key: key, options: options), throwsA(isA<StateError>()));
    expect(await encryptedFile(key).length(), 1024 * 1024 + 1);
    expect(await storage.read(key: 'healthy', options: options), 'ok');
    expect(await storage.readAll(options: options), {'healthy': 'ok'});
    expect(await encryptedFile(key).length(), 1024 * 1024 + 1);
    expect(legacyReads, isEmpty);
  }, skip: !Platform.isWindows);
}
