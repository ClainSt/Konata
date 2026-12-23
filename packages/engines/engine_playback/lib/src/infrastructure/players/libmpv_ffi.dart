import 'dart:async';
import 'dart:developer' as developer;
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../../domain/playback/playback_probe_stats.dart';
import '../../domain/playback/track_preferences.dart';
import 'mpv_source_audio_precision.dart';

export 'mpv_source_audio_precision.dart' show SourceAudioReceipt;

part 'libmpv_ffi_bindings.dart';
part 'libmpv_ffi_events.dart';
part 'libmpv_ffi_nodes.dart';
part 'libmpv_ffi_renderer.dart';

/// 基于 `dart:ffi` 与 `NativeCallable.listener` 的真实 libmpv 客户端封装。
class FfiLibMpvClient
    with _MpvSoftwareRenderer
    implements
        LibMpvClient,
        LibMpvSoftwareFrameSource,
        LibMpvUnobservable,
        LibMpvAsyncProperties,
        LibMpvAwaitableCommands,
        LibMpvSourceAudioPrecision {
  FfiLibMpvClient._(this._library) {
    _terminateAddress = _library.lookup<NativeFunction<_MpvTerminateDestroyNative>>('mpv_terminate_destroy').address;
    _mpvErrorString = _library.lookupFunction<_MpvErrorStringNative, _MpvErrorStringDart>('mpv_error_string');
    _mpvInitialize = _library.lookupFunction<_MpvInitializeNative, _MpvInitializeDart>('mpv_initialize');
    _mpvFree = _library.lookupFunction<_MpvFreeNative, _MpvFreeDart>('mpv_free');
    _mpvFreeNodeContents = _library.lookupFunction<_MpvFreeNodeContentsNative, _MpvFreeNodeContentsDart>(
      'mpv_free_node_contents',
    );
    _mpvSetOptionString = _library.lookupFunction<_MpvSetOptionStringNative, _MpvSetOptionStringDart>(
      'mpv_set_option_string',
    );
    _mpvSetProperty = _library.lookupFunction<_MpvSetPropertyNative, _MpvSetPropertyDart>('mpv_set_property');
    _mpvSetPropertyString = _library.lookupFunction<_MpvSetPropertyStringNative, _MpvSetPropertyStringDart>(
      'mpv_set_property_string',
    );
    _mpvGetProperty = _library.lookupFunction<_MpvGetPropertyNative, _MpvGetPropertyDart>('mpv_get_property');
    _mpvGetPropertyString = _library.lookupFunction<_MpvGetPropertyStringNative, _MpvGetPropertyStringDart>(
      'mpv_get_property_string',
    );
    _mpvObserveProperty = _library.lookupFunction<_MpvObservePropertyNative, _MpvObservePropertyDart>(
      'mpv_observe_property',
    );
    _mpvUnobserveProperty = _library.lookupFunction<_MpvUnobservePropertyNative, _MpvUnobservePropertyDart>(
      'mpv_unobserve_property',
    );
    _mpvCommand = _library.lookupFunction<_MpvCommandNative, _MpvCommandDart>('mpv_command');
    _mpvCommandAsync = _library.lookupFunction<_MpvCommandAsyncNative, _MpvCommandAsyncDart>('mpv_command_async');
    _mpvRequestLogMessages = _library.lookupFunction<_MpvRequestLogMessagesNative, _MpvRequestLogMessagesDart>(
      'mpv_request_log_messages',
    );
    _mpvSetWakeupCallback = _library.lookupFunction<_MpvSetWakeupCallbackNative, _MpvSetWakeupCallbackDart>(
      'mpv_set_wakeup_callback',
    );
    _mpvWaitEvent = _library.lookupFunction<_MpvWaitEventNative, _MpvWaitEventDart>('mpv_wait_event');
  }

  static final bool _androidJavaVmRegisteredOnce = _registerAndroidJavaVmOnce();

  static bool _registerAndroidJavaVmOnce() {
    if (!Platform.isAndroid) return false;
    try {
      final helperLib = DynamicLibrary.open('libmediakitandroidhelper.so');
      final getJavaVm = helperLib.lookupFunction<_MediaKitGetJavaVmNative, _MediaKitGetJavaVmDart>(
        'MediaKitAndroidHelperGetJavaVM',
      );
      final jvm = getJavaVm();
      if (jvm == nullptr) return false;

      DynamicLibrary avCodecLib;
      try {
        avCodecLib = DynamicLibrary.open('libavcodec.so');
      } catch (_) {
        avCodecLib = DynamicLibrary.open('libmpv.so');
      }
      final setJavaVm = avCodecLib.lookupFunction<_AvJniSetJavaVmNative, _AvJniSetJavaVmDart>('av_jni_set_java_vm');
      return setJavaVm(jvm, nullptr) == 0;
    } catch (error) {
      developer.log('可恢复异常已记录', name: 'konata.libmpv_ffi', error: error);
      return false;
    }
  }

  /// 将 Android 宿主进程 JavaVM 句柄注册至 FFmpeg/libmpv JNI 上下文，解锁 vo=gpu 表面绑定与 MediaCodec 硬解。
  static void _ensureAndroidJavaVmRegistered(DynamicLibrary mpvLibrary) {
    if (!Platform.isAndroid || _androidJavaVmRegisteredOnce) return;
    try {
      final helperLib = DynamicLibrary.open('libmediakitandroidhelper.so');
      final getJavaVm = helperLib.lookupFunction<_MediaKitGetJavaVmNative, _MediaKitGetJavaVmDart>(
        'MediaKitAndroidHelperGetJavaVM',
      );
      final jvm = getJavaVm();
      if (jvm == nullptr) return;
      final setJavaVm = mpvLibrary.lookupFunction<_AvJniSetJavaVmNative, _AvJniSetJavaVmDart>('av_jni_set_java_vm');
      setJavaVm(jvm, nullptr);
    } catch (error) {
      developer.log('可恢复异常已记录', name: 'konata.libmpv_ffi', error: error);
    }
  }

  /// 创建尚未执行 `mpv_initialize()` 的原生 `libmpv` 客户端。
  factory FfiLibMpvClient.create({String? preferredLibraryPath}) {
    final resolved = _openLibMpv(preferredLibraryPath: preferredLibraryPath);
    _ensureAndroidJavaVmRegistered(resolved.library);
    final mpvCreate = resolved.library.lookupFunction<_MpvCreateNative, _MpvCreateDart>('mpv_create');
    // 先验证客户端必需的入口，避免创建后才发现无法绑定或销毁句柄。
    final client = FfiLibMpvClient._(resolved.library);
    client._handle = mpvCreate();
    if (client._handle == nullptr) {
      throw StateError('创建播放器失败（${resolved.path}）');
    }
    return client;
  }

  static const String konataSourceAudioSpecProperty = 'konata-source-audio-spec-v1';
  static const int _sourceAudioTrackObserveId = 0x4B534150;
  static const Set<String> _playbackLifecycleCommands = {
    'loadfile',
    'loadlist',
    'stop',
    'playlist-play-index',
    'playlist-next',
    'playlist-prev',
    'playlist-clear',
    'playlist-remove',
  };

  // 同一路径的动态库在本线程内只装载一次，覆盖后台销毁及关闭后的错误翻译。
  static final _libraries = <String, DynamicLibrary>{};
  @override
  final DynamicLibrary _library;
  late final int _terminateAddress;
  @override
  Pointer<Void> _handle = nullptr;
  @override
  bool _initialized = false;
  @override
  bool _disposed = false;
  Future<void>? _disposeFuture;
  bool _nativeShutdown = false;
  bool _hasIssuedPlaybackCommand = false;
  bool _hasSeenPlaybackLifecycleEvent = false;
  SourceAudioPrecisionOwner? _sourceAudioOwner;
  // 跳转等调用方自行分配回执编号。单独保留高位前缀，队列溢出后的迟到回执也不会误报跳转失败。
  static const _commandPrefix = 0x4B43;
  int _nextCommandId = _commandPrefix << 48;
  final _pendingCommands = <int, Completer<int>>{};
  int _nextAsyncPropertyId = 0;
  final _pendingStringWrites = <int, Completer<int>>{};
  final _pendingStringReads = <int, Completer<String?>>{};
  late final _MpvSetPropertyAsyncDart _mpvSetPropertyAsync = _library
      .lookupFunction<_MpvSetPropertyAsyncNative, _MpvSetPropertyAsyncDart>('mpv_set_property_async');
  late final _MpvGetPropertyAsyncDart _mpvGetPropertyAsync = _library
      .lookupFunction<_MpvGetPropertyAsyncNative, _MpvGetPropertyAsyncDart>('mpv_get_property_async');
  late final _MpvCommandRetDart _mpvCommandRet = _library.lookupFunction<_MpvCommandRetNative, _MpvCommandRetDart>(
    'mpv_command_ret',
  );
  late final _MpvRequestEventDart _mpvRequestEvent = _library
      .lookupFunction<_MpvRequestEventNative, _MpvRequestEventDart>('mpv_request_event');

  final StreamController<MpvClientEvent> _eventsController = StreamController<MpvClientEvent>.broadcast();
  NativeCallable<_MpvWakeupNative>? _wakeupCallable;

  late final _MpvErrorStringDart _mpvErrorString;
  late final _MpvInitializeDart _mpvInitialize;
  late final _MpvFreeDart _mpvFree;
  late final _MpvFreeNodeContentsDart _mpvFreeNodeContents;
  late final _MpvSetOptionStringDart _mpvSetOptionString;
  late final _MpvSetPropertyDart _mpvSetProperty;
  late final _MpvSetPropertyStringDart _mpvSetPropertyString;
  late final _MpvGetPropertyDart _mpvGetProperty;
  late final _MpvGetPropertyStringDart _mpvGetPropertyString;
  late final _MpvObservePropertyDart _mpvObserveProperty;
  late final _MpvUnobservePropertyDart _mpvUnobserveProperty;
  late final _MpvCommandDart _mpvCommand;
  late final _MpvCommandAsyncDart _mpvCommandAsync;
  late final _MpvRequestLogMessagesDart _mpvRequestLogMessages;
  late final _MpvSetWakeupCallbackDart _mpvSetWakeupCallback;
  late final _MpvWaitEventDart _mpvWaitEvent;

  @override
  int get handleAddress => _disposed ? 0 : _handle.address;

  @override
  bool get isInitialized => _initialized;

  @override
  bool get isDisposed => _disposed;

  @override
  Stream<MpvClientEvent> get events => _eventsController.stream;

  @override
  SourceAudioReceipt? get currentSourceAudioReceipt => _sourceAudioOwner?.current;

  @override
  bool enableSourceAudioPrecision() {
    if (_disposed || _nativeShutdown || _handle == nullptr || _sourceAudioOwner != null) {
      return false;
    }
    final fresh = !_hasIssuedPlaybackCommand && !_hasSeenPlaybackLifecycleEvent;
    if (!fresh) {
      _sourceAudioOwner = SourceAudioPrecisionOwner(freshAndObserved: false);
      return false;
    }
    final rStart = _mpvRequestEvent(_handle, MpvEventId.startFile, 1);
    final rEnd = _mpvRequestEvent(_handle, MpvEventId.endFile, 1);
    final rLoaded = _mpvRequestEvent(_handle, MpvEventId.fileLoaded, 1);
    final rOverflow = _mpvRequestEvent(_handle, MpvEventId.queueOverflow, 1);
    final rTrack = observeProperty(_sourceAudioTrackObserveId, 'current-tracks/audio/id', MpvFormat.int64);
    final observed = rStart >= 0 && rEnd >= 0 && rLoaded >= 0 && rOverflow >= 0 && rTrack >= 0;
    _sourceAudioOwner = SourceAudioPrecisionOwner(freshAndObserved: observed);
    return observed;
  }

  @override
  int loadFileReplaceTracked({required int physicalEpoch, required List<String> args}) {
    if (_disposed ||
        !_initialized ||
        _nativeShutdown ||
        args.length < 3 ||
        args[0] != 'loadfile' ||
        args[2] != 'replace') {
      return -1;
    }
    _hasIssuedPlaybackCommand = true;
    final owner = _sourceAudioOwner;
    if (owner == null) {
      return command(args);
    }
    return owner.replace(physicalEpoch, () => _executeCommandRetEntryId(args));
  }

  SourceAudioLoadReply _executeCommandRetEntryId(List<String> args) {
    return using((arena) {
      final argv = arena<Pointer<Utf8>>(args.length + 1);
      for (var i = 0; i < args.length; i++) {
        argv[i] = args[i].toNativeUtf8(allocator: arena);
      }
      argv[args.length] = nullptr;
      final nodePtr = arena<_MpvNodeNative>();
      final rc = _mpvCommandRet(_handle, argv, nodePtr);
      if (rc < 0) {
        return (status: rc, entryId: null);
      }
      try {
        final fields = _extractRawWireFields(nodePtr.ref);
        final entryId = fields == null ? null : extractPlaylistEntryIdFromWireFields(fields);
        return (status: rc, entryId: entryId);
      } finally {
        _mpvFreeNodeContents(nodePtr);
      }
    });
  }

  /// 从原始节点字段列表严格提取正整数 `playlist_entry_id`，拒绝重复键或错类型。
  static int? extractPlaylistEntryIdFromWireFields(List<SourceAudioWireField> fields) {
    int? found;
    for (final field in fields) {
      if (field.key != 'playlist_entry_id') continue;
      if (found != null) return null;
      if (field.format != MpvFormat.int64 || field.value is! int) {
        return null;
      }
      final id = field.value! as int;
      if (id <= 0) return null;
      found = id;
    }
    return found;
  }

  /// 解析当前可用 `libmpv` 动态库路径（Windows 优先可执行文件同目录，支持测试工作区回退）。
  static ({String path, DynamicLibrary library}) _openLibMpv({String? preferredLibraryPath}) {
    final candidates = <String>[];
    if (preferredLibraryPath != null && preferredLibraryPath.trim().isNotEmpty) {
      candidates.add(preferredLibraryPath.trim());
    }
    if (Platform.isWindows) {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      candidates.add(p.join(exeDir, 'libmpv-2.dll'));
      final cwd = Directory.current.path;
      candidates.add(p.join(cwd, 'native', 'konata-native', 'windows', 'libmpv-2.dll'));
      candidates.add('libmpv-2.dll');
      candidates.add('mpv-2.dll');
    } else if (Platform.isAndroid || Platform.isLinux) {
      candidates.add('libmpv.so');
      candidates.add('libmpv.so.2');
    }

    Object? lastError;
    for (final candidate in candidates) {
      try {
        final isBareName = !candidate.contains('\\') && !candidate.contains('/');
        final path = isBareName ? candidate : p.normalize(p.absolute(candidate));
        final cached = _libraries[path];
        if (cached != null) return (path: path, library: cached);
        if (!isBareName && !File(path).existsSync()) continue;
        final lib = DynamicLibrary.open(path);
        _libraries[path] = lib;
        return (path: path, library: lib);
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError('Unable to load libmpv dynamic library (candidates: $candidates): $lastError');
  }

  @override
  String errorString(int code) {
    final ptr = _mpvErrorString(code);
    if (ptr == nullptr) return 'mpv_error($code)';
    return ptr.toDartString();
  }

  @override
  int setOptionString(String name, String value) {
    if (_disposed) return -1;
    return using((arena) {
      return _mpvSetOptionString(_handle, name.toNativeUtf8(allocator: arena), value.toNativeUtf8(allocator: arena));
    });
  }

  @override
  int initialize() {
    if (_disposed) return -1;
    if (_initialized) return MpvError.success;
    final rc = _mpvInitialize(_handle);
    if (rc >= 0) {
      _initialized = true;
      _attachWakeupCallback();
    }
    return rc;
  }

  void _attachWakeupCallback() {
    _wakeupCallable?.close();
    _wakeupCallable = NativeCallable<_MpvWakeupNative>.listener(_onMpvWakeup);
    _mpvSetWakeupCallback(_handle, _wakeupCallable!.nativeFunction, nullptr);
  }

  void _onMpvWakeup(Pointer<Void> _) {
    drainEvents();
  }

  /// 非阻塞排空待处理 libmpv 事件队列。
  void drainEvents() {
    if (_disposed || _handle == nullptr) return;
    while (!_disposed && _handle != nullptr) {
      var dequeued = false;
      try {
        final evPtr = _mpvWaitEvent(_handle, 0.0);
        if (evPtr == nullptr) {
          _failPendingRequests();
          break;
        }
        final ev = evPtr.ref;
        if (ev.eventId == MpvEventId.none) {
          _sourceAudioOwner?.onQueueEmpty();
          break;
        }
        dequeued = true;
        final parsed = _parseEvent(ev);
        if (parsed != null && !_eventsController.isClosed) {
          _eventsController.add(parsed);
        }
        if (ev.eventId == MpvEventId.shutdown) break;
      } catch (error, stack) {
        _failPendingRequests();
        developer.log('读取播放器事件失败', name: 'konata.libmpv_ffi', error: error, stackTrace: stack);
        if (!dequeued) break;
      }
    }
  }

  @override
  Future<int> setPropertyStringAsync(String name, String value) async {
    if (_disposed || !_initialized || _nativeShutdown) return -1;
    if (name == 'aid') {
      _sourceAudioOwner?.invalidateTrack();
    }
    final id = ++_nextAsyncPropertyId;
    final pending = Completer<int>();
    _pendingStringWrites[id] = pending;
    try {
      final rc = using((arena) {
        final data = arena<Pointer<Utf8>>();
        data.value = value.toNativeUtf8(allocator: arena);
        return _mpvSetPropertyAsync(
          _handle,
          id,
          name.toNativeUtf8(allocator: arena),
          MpvFormat.string,
          data.cast<Void>(),
        );
      });
      if (rc < 0) {
        _pendingStringWrites.remove(id);
        return rc;
      }
      return await pending.future;
    } catch (_) {
      _pendingStringWrites.remove(id);
      rethrow;
    }
  }

  @override
  Future<String?> getPropertyStringAsync(String name) async {
    if (_disposed || !_initialized || _nativeShutdown) return null;
    final id = ++_nextAsyncPropertyId;
    final pending = Completer<String?>();
    _pendingStringReads[id] = pending;
    try {
      final rc = using(
        (arena) => _mpvGetPropertyAsync(_handle, id, name.toNativeUtf8(allocator: arena), MpvFormat.string),
      );
      if (rc < 0) {
        _pendingStringReads.remove(id);
        return null;
      }
      return await pending.future;
    } catch (_) {
      _pendingStringReads.remove(id);
      rethrow;
    }
  }

  @override
  int setPropertyString(String name, String value) {
    if (_disposed) return -1;
    if (name == 'aid') {
      _sourceAudioOwner?.invalidateTrack();
    }
    return using((arena) {
      return _mpvSetPropertyString(_handle, name.toNativeUtf8(allocator: arena), value.toNativeUtf8(allocator: arena));
    });
  }

  @override
  int setPropertyFlag(String name, bool value) {
    if (_disposed) return -1;
    if (name == 'aid') {
      _sourceAudioOwner?.invalidateTrack();
    }
    return using((arena) {
      final flagPtr = arena<Int32>();
      flagPtr.value = value ? 1 : 0;
      return _mpvSetProperty(_handle, name.toNativeUtf8(allocator: arena), MpvFormat.flag, flagPtr.cast<Void>());
    });
  }

  @override
  int setPropertyInt64(String name, int value) {
    if (_disposed) return -1;
    if (name == 'aid') {
      _sourceAudioOwner?.invalidateTrack();
    }
    return using((arena) {
      final intPtr = arena<Int64>();
      intPtr.value = value;
      return _mpvSetProperty(_handle, name.toNativeUtf8(allocator: arena), MpvFormat.int64, intPtr.cast<Void>());
    });
  }

  @override
  int setPropertyDouble(String name, double value) {
    if (_disposed) return -1;
    return using((arena) {
      final dblPtr = arena<Double>();
      dblPtr.value = value;
      return _mpvSetProperty(_handle, name.toNativeUtf8(allocator: arena), MpvFormat.double_, dblPtr.cast<Void>());
    });
  }

  @override
  String? getPropertyString(String name) {
    if (_disposed) return null;
    return using((arena) {
      final ptr = _mpvGetPropertyString(_handle, name.toNativeUtf8(allocator: arena));
      if (ptr == nullptr) return null;
      try {
        return _safeReadUtf8(ptr);
      } finally {
        _mpvFree(ptr.cast<Void>());
      }
    });
  }

  @override
  bool? getPropertyFlag(String name) {
    if (_disposed) return null;
    return using((arena) {
      final outPtr = arena<Int32>();
      final rc = _mpvGetProperty(_handle, name.toNativeUtf8(allocator: arena), MpvFormat.flag, outPtr.cast<Void>());
      if (rc < 0) return null;
      return outPtr.value != 0;
    });
  }

  @override
  int? getPropertyInt64(String name) {
    if (_disposed) return null;
    return using((arena) {
      final outPtr = arena<Int64>();
      final rc = _mpvGetProperty(_handle, name.toNativeUtf8(allocator: arena), MpvFormat.int64, outPtr.cast<Void>());
      if (rc < 0) return null;
      return outPtr.value;
    });
  }

  @override
  double? getPropertyDouble(String name) {
    if (_disposed) return null;
    return using((arena) {
      final outPtr = arena<Double>();
      final rc = _mpvGetProperty(_handle, name.toNativeUtf8(allocator: arena), MpvFormat.double_, outPtr.cast<Void>());
      if (rc < 0) return null;
      return outPtr.value;
    });
  }

  @override
  List<MpvTrackInfo> readTrackList() {
    if (_disposed) return const [];
    return _withNodeProperty('track-list', (node) {
          if (node.format != MpvFormat.nodeArray || node.u.list == nullptr) {
            return const <MpvTrackInfo>[];
          }
          final list = node.u.list.ref;
          final tracks = <MpvTrackInfo>[];
          for (var i = 0; i < list.num; i++) {
            final item = list.values[i];
            final fields = _readNodeMapFields(item);
            if (fields == null) continue;
            final typeRaw = _asString(fields['type']);
            final trackType = switch (typeRaw) {
              'video' => MpvTrackType.video,
              'audio' => MpvTrackType.audio,
              'sub' => MpvTrackType.subtitle,
              _ => null,
            };
            if (trackType == null) continue;
            final id = _asInt(fields['id']) ?? 0;
            if (id <= 0) continue;

            final extFile = _asString(fields['external-filename']);
            tracks.add(
              MpvTrackInfo(
                id: id,
                type: trackType,
                title: _asString(fields['title']),
                lang: _asString(fields['lang']),
                codec: _asString(fields['codec']),
                channelCount: _asInt(fields['demux-channel-count']),
                sampleRateHz: _asInt(fields['demux-samplerate']),
                isDefault: _asBool(fields['default']),
                isForced: _asBool(fields['forced']),
                isExternal: _asBool(fields['external']),
                externalFilename: extFile.isEmpty ? null : extFile,
                selected: _asBool(fields['selected']),
              ),
            );
          }
          return tracks;
        }) ??
        const [];
  }

  @override
  List<PlaybackChapter> readChapterList({double? totalDurationSeconds}) {
    if (_disposed) return const [];
    final rawChapters =
        _withNodeProperty('chapter-list', (node) {
          if (node.format != MpvFormat.nodeArray || node.u.list == nullptr) {
            return const <PlaybackChapter>[];
          }
          final list = node.u.list.ref;
          final chapters = <PlaybackChapter>[];
          for (var i = 0; i < list.num; i++) {
            final fields = _readNodeMapFields(list.values[i]);
            if (fields == null) continue;
            final title = _asString(fields['title']);
            final time = _asDouble(fields['time']) ?? 0.0;
            chapters.add(
              PlaybackChapter(index: i, title: title, startSeconds: PlaybackProbeStats.clampChapterZeroPts(time)),
            );
          }
          return chapters;
        }) ??
        const [];
    return PlaybackProbeStats.normalizeChapters(rawChapters, totalDurationSeconds: totalDurationSeconds);
  }

  @override
  List<MpvAudioDevice> readAudioDeviceList() {
    if (_disposed) return const [];
    return _withNodeProperty('audio-device-list', (node) {
          if (node.format != MpvFormat.nodeArray || node.u.list == nullptr) {
            return const <MpvAudioDevice>[];
          }
          final list = node.u.list.ref;
          final devices = <MpvAudioDevice>[];
          for (var i = 0; i < list.num; i++) {
            final fields = _readNodeMapFields(list.values[i]);
            if (fields == null) continue;
            final name = _asString(fields['name']);
            if (name.isEmpty) continue;
            final desc = _asString(fields['description']);
            devices.add(MpvAudioDevice(name: name, description: desc.isNotEmpty ? desc : name));
          }
          return devices;
        }) ??
        const [];
  }

  @override
  List<MpvSeekableRange> readDemuxerSeekableRanges() {
    if (_disposed) return const [];
    return _withNodeProperty('demuxer-cache-state', (node) {
          if (node.format != MpvFormat.nodeMap || node.u.list == nullptr) {
            return const <MpvSeekableRange>[];
          }
          final mapList = node.u.list.ref;
          for (var i = 0; i < mapList.num; i++) {
            final keyPtr = mapList.keys[i];
            if (keyPtr == nullptr) continue;
            final key = _safeReadUtf8(keyPtr);
            if (key != 'seekable-ranges') continue;
            final rangesNode = mapList.values[i];
            if (rangesNode.format != MpvFormat.nodeArray || rangesNode.u.list == nullptr) {
              return const <MpvSeekableRange>[];
            }
            final arr = rangesNode.u.list.ref;
            final ranges = <MpvSeekableRange>[];
            for (var j = 0; j < arr.num; j++) {
              final fields = _readNodeMapFields(arr.values[j]);
              if (fields == null) continue;
              final start = _asDouble(fields['start']);
              final end = _asDouble(fields['end']);
              if (start != null && end != null && end >= start) {
                ranges.add(MpvSeekableRange(start: start, end: end));
              }
            }
            return ranges;
          }
          return const <MpvSeekableRange>[];
        }) ??
        const [];
  }

  @override
  int observeProperty(int replyUserdata, String name, int format) {
    if (_disposed) return -1;
    return using((arena) {
      return _mpvObserveProperty(_handle, replyUserdata, name.toNativeUtf8(allocator: arena), format);
    });
  }

  @override
  int unobserveProperty(int registeredReplyUserdata) {
    if (_disposed) return -1;
    if (registeredReplyUserdata == _sourceAudioTrackObserveId) {
      _sourceAudioOwner?.invalidateCore();
    }
    return _mpvUnobserveProperty(_handle, registeredReplyUserdata);
  }

  @override
  int requestLogMessages(String minLevel) {
    if (_disposed) return -1;
    return using((arena) {
      return _mpvRequestLogMessages(_handle, minLevel.toNativeUtf8(allocator: arena));
    });
  }

  static bool _isUntrackedCurrentTrackReset(List<String> args) {
    if (args.isEmpty) return false;
    final cmd = args.first;
    if (cmd == 'loadfile' && args.length >= 3 && args[2] == 'append') {
      return false;
    }
    return _playbackLifecycleCommands.contains(cmd);
  }

  @override
  int command(List<String> args) {
    if (_disposed || args.isEmpty) return -1;
    if (_playbackLifecycleCommands.contains(args.first)) {
      _hasIssuedPlaybackCommand = true;
      if (_isUntrackedCurrentTrackReset(args)) {
        _sourceAudioOwner?.untrackedLoadOrStop();
      }
    }
    return using((arena) {
      final argv = arena<Pointer<Utf8>>(args.length + 1);
      for (var i = 0; i < args.length; i++) {
        argv[i] = args[i].toNativeUtf8(allocator: arena);
      }
      argv[args.length] = nullptr;
      return _mpvCommand(_handle, argv);
    });
  }

  @override
  int commandAsync(int replyUserdata, List<String> args) {
    if (replyUserdata >>> 48 == _commandPrefix) return -1;
    return _queueCommand(replyUserdata, args);
  }

  @override
  Future<int> commandAndWait(List<String> args) async {
    if (_disposed || !_initialized || _nativeShutdown || args.isEmpty) return -1;
    final id = _nextCommandId++;
    if (id >>> 48 != _commandPrefix) return -1;
    final pending = Completer<int>();
    _pendingCommands[id] = pending;
    try {
      final rc = _queueCommand(id, args);
      if (rc < 0) return rc;
      return await pending.future;
    } finally {
      _pendingCommands.remove(id);
    }
  }

  int _queueCommand(int replyUserdata, List<String> args) {
    if (_disposed || args.isEmpty) return -1;
    if (_playbackLifecycleCommands.contains(args.first)) {
      _hasIssuedPlaybackCommand = true;
      if (_isUntrackedCurrentTrackReset(args)) {
        _sourceAudioOwner?.untrackedLoadOrStop();
      }
    }
    return using((arena) {
      final argv = arena<Pointer<Utf8>>(args.length + 1);
      for (var i = 0; i < args.length; i++) {
        argv[i] = args[i].toNativeUtf8(allocator: arena);
      }
      argv[args.length] = nullptr;
      return _mpvCommandAsync(_handle, replyUserdata, argv);
    });
  }

  @override
  Future<void> dispose() => _disposeFuture ??= _disposeResources();

  Future<void> _disposeResources() async {
    _disposed = true;
    _sourceAudioOwner?.invalidateCore();
    _failPendingRequests();

    // 必须先释放 mpv_render_context 再销毁 mpv_handle，遵循 render.h 生命周期约束
    releaseSoftwareRenderer();
    // 暂停中的广播订阅会推迟结束通知，不能让界面监听者阻止原生线程退出。
    unawaited(_renderUpdatesController.close());

    final ptrAddress = _handle.address;
    if (_initialized && ptrAddress != 0) {
      _mpvSetWakeupCallback(_handle, nullptr, nullptr);
    }
    _wakeupCallable?.close();
    _wakeupCallable = null;
    _handle = nullptr;

    unawaited(_eventsController.close());

    if (ptrAddress == 0) return;

    // 后台使用创建时已绑定的函数，关闭期间工作目录变化也不会重新查找库。
    final address = _terminateAddress;
    await Isolate.run(() {
      final terminate = Pointer<NativeFunction<_MpvTerminateDestroyNative>>.fromAddress(
        address,
      ).asFunction<_MpvTerminateDestroyDart>();
      terminate(Pointer<Void>.fromAddress(ptrAddress));
    });
  }
}
