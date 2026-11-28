import 'sync_models.dart';

Map<String, Object?> requireLegacyBackupObject(Object? value, String name) {
  if (value is! Map) failLegacyBackup('$name 结构无效');
  return SyncSanitizer.coerceStringKeyMap(value);
}

Never failLegacyBackup(String message) =>
    throw FormatException('旧版 Konata v1/v2 备份：$message；未导入任何数据');
