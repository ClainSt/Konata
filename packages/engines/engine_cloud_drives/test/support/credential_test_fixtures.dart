import 'package:engine_cloud_drives/engine_cloud_drives.dart';
import 'package:konata_contracts/konata_contracts.dart';

/// 每个用例独立持有的内存安全存储，可显式注入不可读键。
final class CredentialTestStorage implements SecureStoragePort {
  final values = <String, String>{};
  final unreadable = <String>{};
  @override
  Future<String?> read(String key) async {
    if (unreadable.contains(key)) {
      throw StateError('synthetic-secret-in-storage-error');
    }
    return values[key];
  }

  @override
  Future<void> write(String key, String? value) async {
    unreadable.remove(key);
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async =>
      Map.fromEntries(values.entries.where((e) => e.key.startsWith(prefix)));
}

/// 创建仅供测试使用的云盘凭据。
GuangYaCredentials fixture(
  String subject,
  String token, {
  String client = 'fixture-app',
}) => GuangYaCredentials(
  clientId: client,
  deviceId: '0123456789abcdef0123456789abcdef',
  refreshToken: token,
  subject: subject,
);
