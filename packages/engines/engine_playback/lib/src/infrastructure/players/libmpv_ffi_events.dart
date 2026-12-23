part of 'libmpv_ffi.dart';

extension _FfiLibMpvClientEvents on FfiLibMpvClient {
  MpvClientEvent? _parseEvent(_MpvEventNative ev) {
    switch (ev.eventId) {
      case MpvEventId.shutdown:
        _nativeShutdown = true;
        _sourceAudioOwner?.invalidateCore();
        _failPendingRequests();
        return const MpvShutdownEvent();
      case MpvEventId.queueOverflow:
        _hasSeenPlaybackLifecycleEvent = true;
        _sourceAudioOwner?.invalidateCore();
        _failPendingRequests();
        return const MpvQueueOverflowEvent();
      case MpvEventId.commandReply:
        if (ev.replyUserdata >>> 48 == FfiLibMpvClient._commandPrefix) {
          _pendingCommands.remove(ev.replyUserdata)?.complete(ev.error);
          return null;
        }
        return ev.error < 0 && ev.replyUserdata != 0 ? MpvCommandFailedEvent(ev.replyUserdata) : null;
      case MpvEventId.setPropertyReply:
        _pendingStringWrites.remove(ev.replyUserdata)?.complete(ev.error);
        return null;
      case MpvEventId.getPropertyReply:
        final pending = _pendingStringReads[ev.replyUserdata];
        if (pending == null) return null;
        String? value;
        if (ev.error >= 0 && ev.data != nullptr) {
          final prop = ev.data.cast<_MpvEventPropertyNative>().ref;
          if (prop.format == MpvFormat.string && prop.data != nullptr) {
            final ptr = prop.data.cast<Pointer<Utf8>>().value;
            if (ptr != nullptr) value = _safeReadUtf8(ptr);
          }
        }
        _pendingStringReads.remove(ev.replyUserdata);
        pending.complete(value);
        return null;
      case MpvEventId.fileLoaded:
        _hasSeenPlaybackLifecycleEvent = true;
        _sourceAudioOwner?.onLoaded(_readSourceAudioReadbackOnce);
        return const MpvFileLoadedEvent();
      case MpvEventId.videoReconfig:
        return const MpvVideoReconfigEvent();
      case MpvEventId.audioReconfig:
        return const MpvAudioReconfigEvent();
      case MpvEventId.seek:
        return const MpvSeekEvent();
      case MpvEventId.playbackRestart:
        return const MpvPlaybackRestartEvent();
      case MpvEventId.startFile:
        _hasSeenPlaybackLifecycleEvent = true;
        if (ev.data == nullptr) {
          _sourceAudioOwner?.onStart(null);
          return const MpvStartFileEvent(0);
        }
        final sf = ev.data.cast<_MpvEventStartFileNative>().ref;
        _sourceAudioOwner?.onStart(sf.playlistEntryId);
        return MpvStartFileEvent(sf.playlistEntryId);
      case MpvEventId.endFile:
        _hasSeenPlaybackLifecycleEvent = true;
        if (ev.data == nullptr) {
          _sourceAudioOwner?.onEnd(null);
          return const MpvEndFileEvent(reason: MpvEndFileReason.stop, errorCode: 0, playlistEntryId: 0);
        }
        final ef = ev.data.cast<_MpvEventEndFileNative>().ref;
        _sourceAudioOwner?.onEnd(ef.playlistEntryId);
        return MpvEndFileEvent(reason: ef.reason, errorCode: ef.error, playlistEntryId: ef.playlistEntryId);
      case MpvEventId.logMessage:
        if (ev.data == nullptr) return null;
        final msg = ev.data.cast<_MpvEventLogMessageNative>().ref;
        return MpvLogMessageEvent(
          prefix: _safeReadUtf8(msg.prefix),
          level: _safeReadUtf8(msg.level),
          text: _safeReadUtf8(msg.text).trimRight(),
        );
      case MpvEventId.propertyChange:
        if (ev.data == nullptr) return null;
        final prop = ev.data.cast<_MpvEventPropertyNative>().ref;
        if (ev.replyUserdata == FfiLibMpvClient._sourceAudioTrackObserveId) {
          final trackId = prop.format == MpvFormat.int64 && prop.data != nullptr ? prop.data.cast<Int64>().value : null;
          _sourceAudioOwner?.onSelectedTrack(trackId);
          return null;
        }
        final name = _safeReadUtf8(prop.name);
        String? strVal;
        bool? boolVal;
        int? intVal;
        double? dblVal;
        if (prop.data != nullptr) {
          switch (prop.format) {
            case MpvFormat.string:
            case MpvFormat.osdString:
              final ptr = prop.data.cast<Pointer<Utf8>>().value;
              if (ptr != nullptr) strVal = _safeReadUtf8(ptr);
            case MpvFormat.flag:
              boolVal = prop.data.cast<Int32>().value != 0;
            case MpvFormat.int64:
              intVal = prop.data.cast<Int64>().value;
            case MpvFormat.double_:
              dblVal = prop.data.cast<Double>().value;
          }
        }
        return MpvPropertyChangeEvent(
          name: name,
          replyUserdata: ev.replyUserdata,
          format: prop.format,
          stringValue: strVal,
          boolValue: boolVal,
          intValue: intVal,
          doubleValue: dblVal,
        );
      default:
        return null;
    }
  }

  SourceAudioReadback _readSourceAudioReadbackOnce() {
    if (_disposed || _handle == nullptr) {
      return (selectedTrackId: null, fields: null);
    }
    if (getPropertyFlag('current-tracks/audio/external') == true) {
      return (selectedTrackId: null, fields: null);
    }
    final selectedTrackId = getPropertyInt64('current-tracks/audio/id');
    if (selectedTrackId == null || selectedTrackId <= 0) {
      return (selectedTrackId: null, fields: null);
    }
    final fields = _withNodeProperty(FfiLibMpvClient.konataSourceAudioSpecProperty, _extractRawWireFields);
    return (selectedTrackId: selectedTrackId, fields: fields);
  }

  List<SourceAudioWireField>? _extractRawWireFields(_MpvNodeNative node) {
    if (node.format != MpvFormat.nodeMap || node.u.list == nullptr) {
      return null;
    }
    final list = node.u.list.ref;
    if (list.num < 0 || (list.num > 0 && (list.keys == nullptr || list.values == nullptr))) {
      return null;
    }
    final fields = <SourceAudioWireField>[];
    for (var i = 0; i < list.num; i++) {
      final keyPtr = list.keys[i];
      if (keyPtr == nullptr) return null;
      final key = _safeReadUtf8(keyPtr);
      final valueNode = list.values[i];
      final Object? value = switch (valueNode.format) {
        MpvFormat.string => valueNode.u.string == nullptr ? null : _safeReadUtf8(valueNode.u.string),
        MpvFormat.flag => valueNode.u.flag != 0,
        MpvFormat.int64 => valueNode.u.int64,
        MpvFormat.double_ => valueNode.u.double_,
        _ => null,
      };
      fields.add((key: key, format: valueNode.format, value: value));
    }
    return fields;
  }

  void _failPendingRequests() {
    for (final pending in _pendingCommands.values) {
      pending.complete(-1);
    }
    _pendingCommands.clear();
    for (final pending in _pendingStringWrites.values) {
      pending.complete(-1);
    }
    for (final pending in _pendingStringReads.values) {
      pending.complete(null);
    }
    _pendingStringWrites.clear();
    _pendingStringReads.clear();
  }
}
