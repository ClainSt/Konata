part of 'android_platform_bridges.dart';

/// Android 原生音频路由监听与外接 USB DAC 逐位直通协商适配器。
final class AndroidAudioRouteAdapter implements AndroidAudioRoutePort {
  /// 创建 Android 音频路由通道适配器。
  AndroidAudioRouteAdapter({MethodChannel? channel, bool Function()? isSupported})
    : _channel = channel ?? const MethodChannel(_channelName),
      _isSupported = isSupported ?? (() => Platform.isAndroid);

  static const String _channelName = 'konata/audio_route';

  final MethodChannel _channel;
  final bool Function() _isSupported;

  bool _handlerRegistered = false;
  final Map<Object, void Function(String reason)> _removedListeners = <Object, void Function(String reason)>{};
  final Map<Object, void Function(String deviceFingerprint)> _addedListeners =
      <Object, void Function(String deviceFingerprint)>{};

  @override
  void bindRouteListeners({
    required Object owner,
    void Function(String reason)? onOutputDeviceRemoved,
    void Function(String deviceFingerprint)? onOutputDeviceAdded,
  }) {
    if (onOutputDeviceRemoved != null) {
      _removedListeners[owner] = onOutputDeviceRemoved;
    } else {
      _removedListeners.remove(owner);
    }
    if (onOutputDeviceAdded != null) {
      _addedListeners[owner] = onOutputDeviceAdded;
    } else {
      _addedListeners.remove(owner);
    }
    if (!_isSupported() || _handlerRegistered) return;
    _handlerRegistered = true;
    _channel.setMethodCallHandler(_handlePlatformCall);
    unawaited(_channel.invokeMethod<Object?>('startMonitoring').catchError((Object _) => null));
  }

  @override
  void unbindRouteListeners({required Object owner}) {
    _removedListeners.remove(owner);
    _addedListeners.remove(owner);
  }

  Future<Object?> _handlePlatformCall(MethodCall call) async {
    switch (call.method) {
      case 'outputDeviceRemoved':
        final reason = (call.arguments as String?) ?? 'device_removed';
        for (final cb in List<void Function(String)>.of(_removedListeners.values)) {
          cb(reason);
        }
      case 'outputDeviceAdded':
        final fingerprint = (call.arguments as String?) ?? 'external_audio';
        for (final cb in List<void Function(String)>.of(_addedListeners.values)) {
          cb(fingerprint);
        }
    }
    return null;
  }

  @override
  Future<AndroidBitPerfectNegotiationResult> negotiateBitPerfectUsb({
    required bool enable,
    int? preferredSampleRateHz,
  }) async {
    if (!_isSupported()) {
      return const AndroidBitPerfectNegotiationResult(
        supported: false,
        engaged: false,
        detail: '当前平台无需 Android 混音器逐位协商',
      );
    }
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('negotiateBitPerfectUsb', <String, Object>{
        'sampleRateHz': preferredSampleRateHz ?? 48000,
        'enable': enable,
      });
      if (raw == null) {
        return const AndroidBitPerfectNegotiationResult(supported: false, engaged: false);
      }
      return AndroidBitPerfectNegotiationResult(
        supported: raw['supported'] == true,
        engaged: raw['engaged'] == true,
        operationSucceeded: raw['operationSucceeded'] == true,
        deviceName: (raw['deviceName'] as String?) ?? '',
        sampleRateHz: (raw['sampleRateHz'] as num?)?.toInt() ?? 0,
        detail: (raw['detail'] as String?) ?? '',
      );
    } catch (error) {
      return AndroidBitPerfectNegotiationResult(supported: false, engaged: false, detail: error.toString());
    }
  }

  @override
  void dispose() {
    _removedListeners.clear();
    _addedListeners.clear();
    if (_handlerRegistered) {
      _handlerRegistered = false;
      _channel.setMethodCallHandler(null);
    }
  }
}
