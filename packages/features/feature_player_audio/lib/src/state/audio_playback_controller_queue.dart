part of 'audio_playback_controller.dart';

// 只接管建队和分轨操作新建的列表，旧快照与新快照共用未修改的曲目。
final class _PublishedAudioQueue extends UnmodifiableListView<AudioQueueItem> {
  _PublishedAudioQueue(this._items, {Object? layout})
    : layout = layout ?? Object(),
      super(_items);

  final Iterable<AudioQueueItem> _items;
  final Object layout;

  _PublishedAudioQueue withMetadata(int index, AudioQueueItem item) {
    final items = _items;
    if (items.length <= _QueuePages.pageSize) {
      final next = List<AudioQueueItem>.of(items, growable: false);
      next[index] = item;
      return _PublishedAudioQueue(next, layout: layout);
    }
    final pages = items is _QueuePages
        ? items
        : _QueuePages(items as List<AudioQueueItem>);
    return _PublishedAudioQueue(pages.replace(index, item), layout: layout);
  }
}

// 长列表按需复制标签所在的分段。每次从原始队列和最新分段表读取，不串联旧快照。
final class _QueuePages extends Iterable<AudioQueueItem> {
  static const pageSize = 128;

  _QueuePages(this._base)
    : _pages = List.filled((_base.length + pageSize - 1) ~/ pageSize, null);
  _QueuePages._(this._base, this._pages);

  final List<AudioQueueItem> _base;
  final List<List<AudioQueueItem>?> _pages;

  @override
  int get length => _base.length;

  @override
  AudioQueueItem elementAt(int index) {
    RangeError.checkValidIndex(index, this, 'index', length);
    final page = _pages[index ~/ pageSize];
    return page == null ? _base[index] : page[index % pageSize];
  }

  @override
  Iterator<AudioQueueItem> get iterator => _tracks().iterator;

  Iterable<AudioQueueItem> _tracks() sync* {
    for (var i = 0; i < length; i++) {
      yield elementAt(i);
    }
  }

  _QueuePages replace(int index, AudioQueueItem item) {
    final slot = index ~/ pageSize;
    final start = slot * pageSize;
    final pages = List<List<AudioQueueItem>?>.of(_pages, growable: false);
    final page =
        pages[slot]?.toList(growable: false) ??
        _base.sublist(start, math.min(length, start + pageSize));
    page[index - start] = item;
    pages[slot] = page;
    return _QueuePages._(_base, pages);
  }
}
