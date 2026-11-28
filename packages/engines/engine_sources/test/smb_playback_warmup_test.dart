import 'dart:async';

import 'package:engine_sources/engine_sources.dart';
import 'package:smb_connect/smb_connect.dart';
import 'package:test/test.dart';

class _Connection implements SmbConnect {
  int closes = 0;

  @override
  Future<void> close() async => closes++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('播放准备共享一次 SMB 握手，不访问目录或文件', () async {
    final connection = _Connection();
    var connects = 0;
    final gateway = SmbSourceGateway(
      rootUri: Uri.parse('smb://fixture/Anime'),
      connector: () async {
        connects++;
        return connection;
      },
    );
    addTearDown(gateway.close);
    await Future.wait([
      gateway.warmupPlayback('01.mkv'),
      gateway.warmupPlayback('02.mkv'),
    ]);
    await gateway.warmupPlayback('03.mkv');
    expect(connects, 1);
    expect(connection.closes, 0);
    await gateway.close();
    expect(connection.closes, 1);
  });

  test('播放准备先校验路径，拒绝越界且不连接', () async {
    var connects = 0;
    final gateway = SmbSourceGateway(
      rootUri: Uri.parse('smb://fixture/Anime'),
      connector: () async {
        connects++;
        return _Connection();
      },
    );
    addTearDown(gateway.close);
    await expectLater(
      gateway.warmupPlayback('../outside.mkv'),
      throwsArgumentError,
    );
    expect(connects, 0);
  });

  test('取消握手时关闭延迟返回的连接，禁止重新发布', () async {
    final entered = Completer<void>();
    final release = Completer<SmbConnect>();
    final connection = _Connection();
    final gateway = SmbSourceGateway(
      rootUri: Uri.parse('smb://fixture/Anime'),
      connector: () {
        entered.complete();
        return release.future;
      },
    );
    final result = expectLater(
      gateway.warmupPlayback('01.mkv'),
      throwsStateError,
    );
    await entered.future;
    await gateway.close();
    release.complete(connection);
    await result;
    expect(connection.closes, 1);
    await gateway.close();
    expect(connection.closes, 1);
  });
}
