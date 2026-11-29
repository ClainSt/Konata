import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'legacy_backup_validation.dart';
import 'prefs_sync_slice.dart';
import 'sync_models.dart';

/// 旧版偏好协议解包与贡献调度，不解释业务模块私有字段。
abstract final class LegacyPreferencesMigration {
  static const _playbackKey = 'konata.playback.preferences.v1';

  /// 按旧协议区段核验认领并转换，未涉及的偏好交由所属模块保留。
  static List<Map<String, Object?>> convert(
    Map<String, Object?> values,
    List<PortablePrefEntry> localPrefs,
    int updatedAtMs,
    String device, {
    List<LegacyPreferenceMigrationContribution> contributions = const [],
  }) {
    final namespaces = <String>{};
    final claimed = {
      for (final section in LegacyPreferenceSection.values) section: <String>{},
    };
    for (final item in contributions) {
      if (item.schemaVersion < 1 ||
          !const PrefsSyncSlice.unbound().isNamespaceAllowed(item.namespace) ||
          !namespaces.add(item.namespace) ||
          item.keys.isEmpty ||
          item.keys.any((key) => key.trim().isEmpty) ||
          (item.section == LegacyPreferenceSection.flat &&
              item.keys.contains(_playbackKey))) {
        failLegacyBackup('旧偏好迁移声明冲突或不合法：${item.namespace}');
      }
      claimed[item.section]!.addAll(item.keys);
    }
    final sections = {
      LegacyPreferenceSection.flat: <String, Object?>{
        for (final entry in values.entries)
          if (entry.key != _playbackKey) entry.key: entry.value,
      },
      LegacyPreferenceSection.playback: values.containsKey(_playbackKey)
          ? _decodePlayback(values[_playbackKey])
          : const <String, Object?>{},
    };
    for (final entry in sections.entries) {
      for (final key in entry.value.keys) {
        if (!claimed[entry.key]!.contains(key)) {
          failLegacyBackup('旧偏好含未映射项目：$key');
        }
      }
    }

    final entries = <Map<String, Object?>>[];
    for (final item in contributions) {
      final section = sections[item.section]!;
      final owned = <String, Object?>{
        for (final key in item.keys)
          if (section.containsKey(key)) key: section[key],
      };
      if (owned.isEmpty) continue;
      final previous = localPrefs
          .where((entry) => entry.namespace == item.namespace)
          .firstOrNull;
      final Map<String, Object?>? merged;
      try {
        merged = item.migrate(
          owned,
          previous?.payload,
          previous?.schemaVersion,
        );
      } on FormatException catch (error) {
        failLegacyBackup(error.message.toString());
      }
      if (merged == null) continue;
      // 仅校验贡献可以返回空值，但不能将设备专属配置写入便携归档。
      if (item.syncPolicy != SyncPolicy.portable ||
          SyncSanitizer.canonicalJsonEncode(
                PrefsSyncSlice.sanitizePayloadMap(merged),
              ) !=
              SyncSanitizer.canonicalJsonEncode(merged)) {
        failLegacyBackup('目标偏好含不可移植字段，无法安全合并 ${item.namespace}');
      }
      entries.add({
        'namespace': item.namespace,
        'schemaVersion': item.schemaVersion,
        'payload': merged,
        'updatedAtMs': updatedAtMs,
        'sourceDeviceId': device,
      });
    }
    return entries;
  }

  static Map<String, Object?> _decodePlayback(Object? raw) {
    if (raw is! String) failLegacyBackup('旧播放偏好必须是 JSON 字符串');
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      failLegacyBackup('旧播放偏好 JSON 损坏');
    }
    return requireLegacyBackupObject(decoded, '旧播放偏好');
  }
}
