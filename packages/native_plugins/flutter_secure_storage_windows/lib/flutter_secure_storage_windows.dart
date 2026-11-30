import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:path_provider/path_provider.dart';
import 'package:win32/win32.dart';

/// 已存在的便携凭据无法安全读取，不等同于凭据不存在或删除墓碑。
final class PortableCredentialReadException extends StateError {
  PortableCredentialReadException() : super('Windows credential is unreadable');
}

/// 凭据密文就近保存在 Konata 同级目录，由当前 Windows 账户的 DPAPI 加密保护。
/// 历史凭据管理器仅用于只读迁移读取，绝不反向改写原有存储。
class FlutterSecureStorageWindows extends FlutterSecureStoragePlatform {
  FlutterSecureStorageWindows({this.directory, this.readLegacy});
  final Directory? directory;
  final Future<String?> Function(String)? readLegacy;
  static const _targetPrefix = 'Konata.SecureStorage.';

  static void registerWith() {
    FlutterSecureStoragePlatform.instance = FlutterSecureStorageWindows();
  }

  Future<Directory> get _root async {
    final root = directory ??
        Directory('${(await getApplicationSupportDirectory()).path}/secrets');
    await root.create(recursive: true);
    return root;
  }

  String _name(String key) {
    final encoded = base64Url.encode(utf8.encode(key));
    if (encoded.length > 200) throw ArgumentError('Credential key is too long');
    return '$encoded.bin';
  }

  Uint8List _crypt(Uint8List bytes, {required bool protect}) {
    final input = calloc<CRYPT_INTEGER_BLOB>();
    final output = calloc<CRYPT_INTEGER_BLOB>();
    final buffer = calloc<Uint8>(bytes.length);
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      input.ref
        ..cbData = bytes.length
        ..pbData = buffer;
      // 禁用交互式提示标志 CRYPTPROTECT_UI_FORBIDDEN，绝不弹窗或降级为明文保存。
      final result = protect
          ? CryptProtectData(input, null, null, null, 1, output)
          : CryptUnprotectData(input, null, null, null, 1, output);
      if (!result.value) {
        throw StateError('Windows could not protect or unlock this credential');
      }
      return Uint8List.fromList(
          output.ref.pbData.asTypedList(output.ref.cbData));
    } finally {
      buffer.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      if (output.ref.pbData != nullptr) {
        output.ref.pbData
            .asTypedList(output.ref.cbData)
            .fillRange(0, output.ref.cbData, 0);
        LocalFree(HLOCAL(output.ref.pbData.cast()));
      }
      calloc.free(buffer);
      calloc.free(input);
      calloc.free(output);
    }
  }

  Future<void> _save(String key, String? value) async {
    final root = await _root;
    final file = File('${root.path}/${_name(key)}');
    final encoded = _crypt(Uint8List.fromList(utf8.encode(jsonEncode(value))),
        protect: true);
    final staging = await root.createTemp('.write-');
    try {
      final pending = await File('${staging.path}/value')
          .writeAsBytes(encoded, flush: true);
      await pending.rename(file.path);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  @override
  Future<void> write(
          {required String key,
          required String value,
          required Map<String, String> options}) =>
      _save(key, value);

  // 只有系统明确报告路径不存在才允许迁移；权限错误和目录占位必须安全失败。
  Future<RandomAccessFile?> _openExisting(File file) async {
    try {
      return await file.open();
    } on PathNotFoundException {
      return null;
    } on FileSystemException catch (_, stack) {
      Error.throwWithStackTrace(PortableCredentialReadException(), stack);
    }
  }

  Future<({bool exists, String? value})> _readPortable(File file) async {
    final handle = await _openExisting(file);
    if (handle == null) return (exists: false, value: null);
    final Uint8List ciphertext;
    try {
      try {
        final length = await handle.length();
        if (length <= 0 || length > 1024 * 1024) {
          throw PortableCredentialReadException();
        }
        // 对同一打开的文件句柄执行有界读取，拒绝读取期间发生的长度变化。
        ciphertext = await handle.read(length + 1);
        if (ciphertext.length != length) {
          throw PortableCredentialReadException();
        }
      } finally {
        await handle.close();
      }
    } on FileSystemException catch (_, stack) {
      Error.throwWithStackTrace(PortableCredentialReadException(), stack);
    }

    Uint8List? plaintext;
    try {
      plaintext = _crypt(ciphertext, protect: false);
      final value = jsonDecode(utf8.decode(plaintext));
      if (value == null || value is String) {
        return (exists: true, value: value as String?);
      }
      throw const FormatException('Invalid credential value');
    } on StateError catch (_, stack) {
      // 损坏或跨账户密文不可当作空密码；保留原文件，不回退历史凭据。
      Error.throwWithStackTrace(PortableCredentialReadException(), stack);
    } on FormatException catch (_, stack) {
      Error.throwWithStackTrace(PortableCredentialReadException(), stack);
    } finally {
      plaintext?.fillRange(0, plaintext.length, 0);
    }
  }

  @override
  Future<String?> read(
      {required String key, required Map<String, String> options}) async {
    final root = await _root;
    final stored = await _readPortable(File('${root.path}/${_name(key)}'));
    if (stored.exists) return stored.value;
    final marker = await _openExisting(File('${root.path}/legacy-disabled'));
    if (marker != null) {
      await marker.close();
      return null;
    }
    final value = await (readLegacy ?? _readLegacy)(key);
    // 墓碑标记同时用于防止重复导入已删除或原本不存在的历史凭据。
    await _save(key, value);
    return value;
  }

  Future<String?> _readLegacy(String key) async {
    final target = '$_targetPrefix$key'.toNativeUtf16();
    final credential = calloc<Pointer<CREDENTIAL>>();
    try {
      final result =
          CredRead(PCWSTR(target.cast()), CRED_TYPE_GENERIC, credential);
      if (!result.value) {
        if (result.error == ERROR_NOT_FOUND) return null;
        throw StateError('Could not read legacy Windows credential');
      }
      final entry = credential.value.ref;
      return utf8
          .decode(entry.CredentialBlob.asTypedList(entry.CredentialBlobSize));
    } finally {
      if (credential.value != nullptr) CredFree(credential.value.cast());
      calloc.free(credential);
      calloc.free(target);
    }
  }

  @override
  Future<bool> containsKey(
          {required String key, required Map<String, String> options}) async =>
      await read(key: key, options: options) != null;

  @override
  Future<void> delete(
          {required String key, required Map<String, String> options}) =>
      _save(key, null);

  @override
  Future<Map<String, String>> readAll(
      {required Map<String, String> options}) async {
    final result = <String, String>{};
    await for (final file in (await _root).list(followLinks: false)) {
      if (file is! File || !file.path.endsWith('.bin')) continue;
      final name = file.uri.pathSegments.last;
      // 忽略非本插件生成的文件名，不修改文件，也不尝试历史凭据迁移。
      if (name.length > 204) continue;
      final String key;
      try {
        key = utf8.decode(base64Url.decode(name.substring(0, name.length - 4)));
        if (_name(key) != name) continue;
      } on FormatException {
        continue;
      }
      // 批量枚举只读取已存在的密文；单个损坏文件不得隐藏其他健康账号。
      try {
        final stored = await _readPortable(file);
        final value = stored.value;
        if (value != null) result[key] = value;
      } on PortableCredentialReadException {
        // 仅跳过明确不可读的记录，单键读取仍会报告故障。
      }
    }
    return result;
  }

  @override
  Future<void> deleteAll({required Map<String, String> options}) async {
    final root = await _root;
    await File('${root.path}/legacy-disabled').writeAsString('1', flush: true);
    await for (final file in root.list(followLinks: false)) {
      if (file is File && file.path.endsWith('.bin')) await file.delete();
    }
  }
}
