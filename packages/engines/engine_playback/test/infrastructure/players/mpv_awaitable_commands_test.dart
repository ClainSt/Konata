import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:test/test.dart';

Uint8List _silentAudio() {
  const bytes = 16000 * 2 * 5;
  final wav = Uint8List(44 + bytes);
  wav.setAll(0, 'RIFF'.codeUnits);
  wav.setAll(8, 'WAVEfmt '.codeUnits);
  wav.setAll(36, 'data'.codeUnits);
  ByteData.sublistView(wav)
    ..setUint32(4, 36 + bytes, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, 16000, Endian.little)
    ..setUint32(28, 32000, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(40, bytes, Endian.little);
  return wav;
}

void main() {
  final dll = File('../../../native/konata-native/windows/libmpv-2.dll').absolute;
  group('真实播放器异步命令', () {
    late FfiLibMpvClient client;
    late String base;
    late Completer<void> received;
    late Completer<void> respond;
    const limit = Duration(seconds: 5);

    setUp(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      base = 'http://127.0.0.1:${server.port}';
      final audio = _silentAudio();
      received = Completer<void>();
      respond = Completer<void>();
      server.listen((request) async {
        try {
          final path = request.uri.path;
          if (path == '/delayed.wav') {
            if (!received.isCompleted) received.complete();
            await respond.future;
          }
          if (path == '/missing.wav') {
            request.response.statusCode = HttpStatus.notFound;
          } else {
            request.response.contentLength = audio.length;
            request.response.add(audio);
          }
          await request.response.close();
        } on SocketException {
          // 主动关闭播放时原生端可能提前断开。
        }
      });
      client = FfiLibMpvClient.create(preferredLibraryPath: dll.path);
      addTearDown(() {
        if (!respond.isCompleted) respond.complete();
        return client.dispose();
      });
      for (final entry in const {
        'config': 'no',
        'load-scripts': 'no',
        'ytdl': 'no',
        'ao': 'null',
        'vo': 'null',
        'pause': 'yes',
        'audio-file-auto': 'no',
        'sub-auto': 'no',
        'terminal': 'no',
      }.entries) {
        client.setOptionString(entry.key, entry.value);
      }
      expect(client.initialize(), 0);
      final loaded = client.events.firstWhere((event) => event is MpvFileLoadedEvent);
      expect(await client.commandAndWait(['loadfile', '$base/main.wav', 'replace']).timeout(limit), 0);
      await loaded.timeout(limit);
    });

    test('同一事件循环能处理回环请求，等音轨真正挂载后才完成', () async {
      var done = false;
      final add = client.commandAndWait(['audio-add', '$base/delayed.wav', 'auto']).whenComplete(() => done = true);
      await received.future.timeout(limit);
      expect(done, isFalse);
      expect(await client.commandAndWait(['set', 'pause', 'yes']).timeout(limit), 0);
      expect(done, isFalse);
      respond.complete();
      expect(await add.timeout(limit), 0);
      expect(client.readTrackList().where((t) => t.type == MpvTrackType.audio), hasLength(2));
    });

    test('入队失败与执行失败都返回负值，不抢占其他命令的失败事件', () async {
      final failed = client.events.where((e) => e is MpvCommandFailedEvent).cast<MpvCommandFailedEvent>().first;
      expect(await client.commandAndWait(['invalid-command']).timeout(limit), isNegative);
      final args = ['audio-add', '$base/missing.wav', 'auto'];
      expect(await client.commandAndWait(args).timeout(limit), isNegative);
      expect(client.commandAsync(1, args), 0);
      expect((await failed.timeout(limit)).requestId, 1);
    });

    test('关闭时结束在途命令，不需要等待回环请求返回', () async {
      final add = client.commandAndWait(['audio-add', '$base/delayed.wav', 'auto']);
      await received.future.timeout(limit);
      final closing = client.dispose();
      expect(await add.timeout(limit), isNegative);
      expect(await client.commandAndWait(['stop']), isNegative);
      respond.complete();
      await closing.timeout(limit);
    });
  }, skip: !Platform.isWindows || !dll.existsSync());
}
