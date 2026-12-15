import 'dart:convert';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  const namespace = 'feature_settings.network';
  const fixture = <String, Object?>{
    'proxyMode': 'custom',
    'proxyUrl': 'socks5://name:HIDDEN@fixture.invalid:1080',
    'tmdbBackupApiBase': 'https://host.invalid/api?access_token=HIDDEN',
    'tmdbBackupImageBase': 'https://host.invalid/img?other=HIDDEN',
    'bangumiBackupApiBase': 'https://host.invalid/api',
    'bangumiBackupImageBase': 'https://HIDDEN@host.invalid/img',
    'fanartBackupApiBase': 'https://host.invalid/api#HIDDEN',
    'fanartBackupImageBase': 'https://host.invalid/img',
  };
  final pref = TypedPrefsSlice<Map<String, Object?>>(
    namespace: namespace,
    schemaVersion: 1,
    syncPolicy: SyncPolicy.portable,
    defaultValue: const {},
    encode: (data) => data,
    decode: (data, _) => data,
  );
  late KonataDatabaseBundle db;
  late ScopedPrefsStore prefs;
  late PrefsSyncSlice slice;
  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    prefs = ScopedPrefsStore(db.userState);
    slice = PrefsSyncSlice(userStateDb: db.userState, scopedPrefs: prefs);
  });
  tearDown(() async => db.close());

  void expectSafe(String content) {
    expect(content, isNot(contains('HIDDEN')));
    expect(content, isNot(contains('custom')));
    expect(content, contains('bangumiBackupApiBase'));
    expect(content, contains('fanartBackupImageBase'));
  }

  test('旧网络偏好导出时过滤私密端点，保留合法镜像，不就地重写旧数据', () async {
    prefs.write(pref, fixture);
    final payload = await slice.exportSlice(localDeviceId: 'local');
    expectSafe(jsonEncode(payload.toJson()));
    expect(prefs.read(pref), fixture);
  });

  for (final override in [false, true]) {
    test('旧备份的私密网络参数不可进入新库，覆盖 $override', () async {
      final local = await slice.exportSlice(localDeviceId: 'local');
      final remote = SyncSlicePayload(
        sliceId: slice.sliceId,
        schemaVersion: 1,
        exportedAtMs: 200,
        sourceDeviceId: 'peer',
        data: {
          'entries': [
            const PortablePrefEntry(
              namespace: namespace,
              schemaVersion: 1,
              payload: fixture,
              updatedAtMs: 100,
              sourceDeviceId: 'peer',
            ).toJson(),
          ],
        },
      );
      final plan = override
          ? slice.planOverwrite(
              local: local,
              remote: remote,
              localDeviceId: 'local',
            )
          : slice.planMerge(local: local, remote: remote);
      db.userState.engine.runTransaction((tx) {
        slice.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'local',
            appliedAtMs: 300,
            userStateTx: tx,
          ),
          plan,
        );
      });
      expectSafe(jsonEncode(prefs.read(pref)));
    });
  }

  test('通用偏好过滤分享签名、会话和代理口令，普通可移植地址不变', () {
    const valid = 'https://host.invalid/intro?season=2';
    final sanitized = PrefsSyncSlice.sanitizePayloadMap({
      'items': [
        'https://h.invalid/?X-Amz-Signature=HIDDEN',
        'socks5://name:HIDDEN@example.invalid:1080',
        'Cookie: x=HIDDEN',
        valid,
      ],
      'label': '用户设置',
      'api-key': 'HIDDEN',
      'proxyUrl': '[::1]:7890',
      'proxyMode': 'custom',
    });
    expect(sanitized, {
      'items': [valid],
      'label': '用户设置',
      'proxyUrl': '[::1]:7890',
      'proxyMode': 'custom',
    });
  });
}
