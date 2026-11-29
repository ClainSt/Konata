import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'audio_playback_preferences.dart';

/// 旧音频偏好按本机音频切片语义迁移，外设及权限字段仅校验。
final legacyAudioPreferenceMigration = LegacyPreferenceMigrationContribution(
  namespace: audioPlaybackPrefsSlice.namespace,
  schemaVersion: audioPlaybackPrefsSlice.schemaVersion,
  syncPolicy: audioPlaybackPrefsSlice.syncPolicy,
  section: LegacyPreferenceSection.playback,
  keys: const {
    'defaultAudioEngine',
    'defaultVolume',
    'audioFloatingMiniEnabled',
    'audioResamplerPrecision',
    'keepPitch',
    'bitstreamPassthrough',
    'androidBitPerfectUsb',
    'exclusiveAudioOutput',
    'audioDevice',
    'preferredRelayKindKey',
    'foobarBeefwebPort',
    'skipFoobarBeefwebPrompt',
  },
  migrate: _migrate,
);

Map<String, Object?>? _migrate(
  Map<String, Object?> values,
  Map<String, Object?>? previous,
  int? previousSchemaVersion,
) {
  final imported = <String, Object?>{};
  for (final entry in values.entries) {
    final key = entry.key;
    final value = entry.value;
    void require(bool valid) {
      if (!valid) {
        throw FormatException('旧音频偏好字段类型或值不合法：$key');
      }
    }

    switch (key) {
      case 'defaultAudioEngine':
        require(
          PreferredPlaybackEngine.values.any((item) => item.name == value),
        );
        imported['preferredAudioEngine'] = value;
      case 'defaultVolume':
        require(value is num && value.isFinite && value >= 0 && value <= 100);
        imported[key] = (value as num).toDouble();
      case 'audioFloatingMiniEnabled':
      case 'keepPitch':
        require(value is bool);
        imported[key] = value;
      case 'audioResamplerPrecision':
        require(value is int && value >= 16 && value <= 33);
        if ({20, 24, 28, 32}.contains(value)) {
          imported[key] = value;
        }
      case 'bitstreamPassthrough':
      case 'androidBitPerfectUsb':
      case 'exclusiveAudioOutput':
      case 'skipFoobarBeefwebPrompt':
        require(value is bool);
      case 'audioDevice':
      case 'preferredRelayKindKey':
        require(value is String);
      case 'foobarBeefwebPort':
        require(value is int && value >= 1 && value <= 65535);
      default:
        throw const FormatException('旧音频偏好含未认领字段');
    }
  }
  if (imported.isEmpty) return null;
  if (previousSchemaVersion != null &&
      (previousSchemaVersion < 1 ||
          previousSchemaVersion > audioPlaybackPrefsSlice.schemaVersion)) {
    throw const FormatException('新版音频偏好结构版本未知');
  }
  return {...?previous, ...imported};
}
