import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 将已验证的自定义代理绑定到独立连接池，供元数据和云盘共同使用。
/// 代理不可达或协议协商失败时将错误交给上层，禁止改成直接连接。
void configureCustomProxy(HttpClient client, Uri proxy, Duration timeout) {
  final host = proxy.host.contains(':') ? '[${proxy.host}]' : proxy.host;
  if (proxy.scheme == 'socks' || proxy.scheme == 'socks5') {
    // 系统客户端不识别 SOCKS 指令，由同一连接工厂全程接管套接字。
    client.findProxy = (_) => 'DIRECT';
    client.connectionFactory = (target, _, _) =>
        _startSocksConnection(target, proxy, timeout);
    return;
  }
  if (proxy.scheme != 'http' && proxy.scheme != 'https') {
    throw const HttpException('不支持的代理协议');
  }
  client.findProxy = (_) => 'PROXY $host:${proxy.port}';
  if (proxy.scheme == 'https') {
    client.connectionFactory = (_, _, _) =>
        SecureSocket.startConnect(proxy.host, proxy.port);
  }
}

Future<ConnectionTask<Socket>> _startSocksConnection(
  Uri target,
  Uri proxy,
  Duration timeout,
) async {
  final task = await Socket.startConnect(proxy.host, proxy.port);
  Socket? active;
  var cancelled = false;
  void cancel() {
    if (cancelled) return;
    cancelled = true;
    task.cancel();
    active?.destroy();
  }

  Future<Socket> connect() async {
    final socket = await task.socket;
    active = socket;
    try {
      if (cancelled) throw const SocketException('代理连接已取消');
      final input = await _negotiate(socket, target);
      if (cancelled) {
        await input.cancel();
        throw const SocketException('代理连接已取消');
      }
      if (target.scheme == 'http') return _NegotiatedSocket(socket, input);
      final secure = await SecureSocket.secure(socket, host: target.host);
      active = secure;
      if (cancelled) {
        secure.destroy();
        throw const SocketException('代理连接已取消');
      }
      return secure;
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  return ConnectionTask.fromSocket(
    connect().timeout(
      timeout,
      onTimeout: () {
        cancel();
        throw TimeoutException('代理连接超时', timeout);
      },
    ),
    cancel,
  );
}

// 请求目标由调用方的 URI 指定。域名由代理处理，不进行额外的本机解析。
List<int> _destination(Uri target) {
  final ip = InternetAddress.tryParse(target.host);
  final domain = ip == null ? ascii.encode(target.host) : null;
  if (domain != null && (domain.isEmpty || domain.length > 255)) {
    throw const HttpException('代理目标名称无效');
  }
  return [
    5,
    1,
    0,
    if (ip != null) ...[
      ip.type == InternetAddressType.IPv4 ? 1 : 4,
      ...ip.rawAddress,
    ] else ...[
      3,
      domain!.length,
      ...domain,
    ],
    target.port >> 8,
    target.port & 255,
  ];
}

// 代理可能把响应拆成多个片段。只消费方法选择和地址答复，移交时保持暂停。
Future<StreamSubscription<Uint8List>> _negotiate(Socket socket, Uri target) {
  final request = _destination(target);
  final ready = Completer<StreamSubscription<Uint8List>>();
  final pending = <int>[];
  late final StreamSubscription<Uint8List> input;
  var selected = false;
  void fail() {
    if (ready.isCompleted) return;
    ready.completeError(const HttpException('SOCKS5 代理连接失败，请检查地址和认证方式'));
  }

  input = socket.listen(
    (data) {
      if (ready.isCompleted) return;
      if (pending.length + data.length > 262) return fail();
      pending.addAll(data);
      if (pending.length < 2) return;
      if (pending[0] != 5 || pending[1] != 0) return fail();
      if (!selected) {
        if (pending.length != 2) return fail();
        selected = true;
        pending.clear();
        socket.add(request);
        return;
      }
      if (pending.length < 5) return;
      final expected = switch (pending[3]) {
        1 => 10,
        3 => 7 + pending[4],
        4 => 22,
        _ => 0,
      };
      if (pending[2] != 0 || pending.length > expected) return fail();
      if (pending.length < expected) return;
      input.pause();
      ready.complete(input);
    },
    onError: (Object _) => fail(),
    onDone: fail,
  );
  socket.add(const [5, 1, 0]);
  return ready.future;
}

// 普通 HTTP 沿用协商阶段的单订阅流，避免再次监听或转发整份媒体数据。
final class _NegotiatedSocket extends Stream<Uint8List> implements Socket {
  _NegotiatedSocket(this._socket, this._input);
  final Socket _socket;
  StreamSubscription<Uint8List>? _input;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final input = _input;
    if (input == null) throw StateError('代理连接已经被监听');
    _input = null;
    input
      ..onData(onData)
      ..onError(onError)
      ..onDone(onDone)
      ..resume();
    return input;
  }

  @override
  InternetAddress get address => _socket.address;
  @override
  InternetAddress get remoteAddress => _socket.remoteAddress;
  @override
  int get port => _socket.port;
  @override
  int get remotePort => _socket.remotePort;
  @override
  Encoding get encoding => _socket.encoding;
  @override
  set encoding(Encoding value) => _socket.encoding = value;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _socket.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _socket.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _socket.setRawOption(option);
  @override
  void add(List<int> data) => _socket.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _socket.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _socket.addStream(stream);
  @override
  void write(Object? object) => _socket.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _socket.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _socket.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _socket.writeln(object);
  @override
  Future<void> flush() => _socket.flush();
  @override
  Future<void> close() => _socket.close();
  @override
  Future<void> get done => _socket.done;
  @override
  void destroy() => _socket.destroy();
}
