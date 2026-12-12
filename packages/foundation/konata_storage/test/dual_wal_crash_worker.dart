import 'dart:io';

import 'package:konata_storage/konata_storage.dart';

/// 真实独立子进程在协议边界退出，不在生产代码中增加测试开关。
Future<void> main(List<String> args) async {
  final bundle = await KonataDatabaseBundle.openFromStorageRoot(
    PortableStorageRootService(overrideRootPath: args[0]),
  );
  final mode = args[1];

  if (mode.startsWith('after-library') || mode == 'after-user') {
    final afterLibrary = mode.startsWith('after-library');
    final engine = afterLibrary
        ? bundle.userState.engine
        : bundle.library.engine;
    final operation = afterLibrary
        ? 'BEFORE INSERT ON main.konata_pair_applied'
        : 'BEFORE DELETE ON main.konata_pair_decision';
    engine.runTransaction((tx) {
      tx.rawDatabase.createFunction(
        functionName: 'konata_test_exit',
        function: (_) {
          stdout.writeln('到达真实提交边界：$mode');
          exit(afterLibrary ? 82 : 83);
        },
        directOnly: false,
      );
      tx.execute(
        'CREATE TEMP TRIGGER konata_test_boundary $operation '
        'BEGIN SELECT konata_test_exit(); END;',
      );
    });
  } else if (mode != 'before-decision') {
    throw ArgumentError('未知故障注入阶段');
  }

  bundle.runRecoverableWrite((library, user) {
    library.execute("UPDATE works SET title='after' WHERE id='work';");
    user.execute(
      "UPDATE sync_meta SET meta_value='after' WHERE meta_key='probe';",
    );
    if (mode == 'after-library-rich') {
      user.execute(
        "UPDATE playback_records SET canonical_key=NULL,episode_number=NULL,position_seconds=20 WHERE id='update';",
      );
      user.execute("DELETE FROM playback_records WHERE id='delete';");
      user.execute(
        "INSERT INTO playback_records(id,work_id,episode_id,variant_id,episode_number) VALUES ('insert','work','e3','v3',3);",
      );
      user.execute(
        "UPDATE sync_meta SET meta_value=X'070809' WHERE meta_key='blob';",
      );
      user.execute(
        "UPDATE sync_meta SET meta_value=X'00' WHERE meta_key='short';",
      );
      user.execute(
        "UPDATE sync_meta SET meta_value='普通文本' WHERE meta_key='text';",
      );
      user.execute(
        "UPDATE playback_records SET canonical_key='保留文字', episode_number=4, position_seconds=42 WHERE id='next';",
      );
      user.execute(
        "INSERT INTO scoped_prefs(namespace,sync_policy,payload_json) VALUES ('fixture.portable','portable','{}');",
      );
    }
    if (mode == 'before-decision') exit(81);
  });
  await bundle.close();
  throw StateError('未命中退出边界');
}
