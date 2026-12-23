part of 'konata_managed_image.dart';

/// 正在绘制的受管图像帧。图像句柄只借用；异步持有时须自行克隆并释放。
typedef KonataManagedImagePaintedFrame = ({
  ui.Image image,
  double scale,
  Object sourceGeneration,
  int frameIndex,
  Duration paintFrame,
});

/// 单个受管图像的可选画帧出口，不监听、获取或拥有第二张图。
final class KonataManagedImageFrameFeed {
  final _attachedOwners = HashSet<RenderObject>.identity();
  final _attachedPasses = HashSet<RenderObject>.identity();
  KonataManagedImagePaintedFrame? _current;
  _KonataManagedImagePaintTransaction? _active;

  /// 最近实际绘制且尚未失效的帧；需要同帧的消费者必须核对时戳。
  KonataManagedImagePaintedFrame? get current => _current;

  /// 只在消费者自己的同步绘制中读取同一祖先本次实际绘制的帧。
  /// 参数必须是正在绘制的消费者自身；不应跨绘制调用持有借用帧。
  KonataManagedImagePaintedFrame? frameForActivePaint(RenderObject consumer) {
    final pass = _active;
    if (pass == null || !_inside(consumer, pass.wrapper)) return null;
    return pass.frame;
  }

  bool _inside(RenderObject node, RenderObject wrapper) {
    if (!node.attached || !wrapper.attached || node.owner != wrapper.owner) {
      return false;
    }
    // 只沿直接祖先路径核对，不搜索整个渲染树。
    for (var ancestor = node.parent; ancestor != null && ancestor.depth >= wrapper.depth; ancestor = ancestor.parent) {
      if (identical(ancestor, wrapper)) return true;
    }
    return false;
  }

  void _registerPass(RenderObject wrapper) {
    if (_attachedPasses.add(wrapper)) _active = null;
  }

  void _unregisterPass(RenderObject wrapper) {
    if (_attachedPasses.remove(wrapper)) _active = null;
  }

  _KonataManagedImagePaintTransaction? _beginPass(RenderObject wrapper) {
    if (_active != null || _attachedPasses.length != 1 || !_attachedPasses.contains(wrapper)) {
      return null;
    }
    final pass = _KonataManagedImagePaintTransaction(wrapper);
    _active = pass;
    return pass;
  }

  void _endPass(_KonataManagedImagePaintTransaction? pass) {
    if (identical(_active, pass)) _active = null;
  }

  void _clearFrames() {
    _current = null;
    _active?.frame = null;
  }

  // 任何挂载关系变化都使已发布帧失效，包括退回一个拥有者。
  void _register(RenderObject owner) {
    if (_attachedOwners.add(owner)) _clearFrames();
  }

  void _unregister(RenderObject owner) {
    if (_attachedOwners.remove(owner)) _clearFrames();
  }

  bool _isOnlyOwner(RenderObject owner) => _attachedOwners.length == 1 && _attachedOwners.contains(owner);

  void _publish(RenderObject owner, KonataManagedImagePaintedFrame frame) {
    if (!_isOnlyOwner(owner)) return;
    _current = frame;
    final pass = _active;
    if (pass != null && _inside(owner, pass.wrapper)) pass.frame = frame;
  }

  void _clear(RenderObject owner) {
    if (_isOnlyOwner(owner)) _clearFrames();
  }
}

/// 可选的同祖先绘制作用域，不改变布局、命中或重绘边界。
final class KonataManagedImagePaintPass extends SingleChildRenderObjectWidget {
  /// 同一个帧出口只可挂载一个作用域；误挂多个时均拒绝借用。
  const KonataManagedImagePaintPass({super.key, required this.feed, required super.child});

  /// 此局部作用域与图像使用的同一帧出口。
  final KonataManagedImageFrameFeed feed;

  @override
  RenderObject createRenderObject(BuildContext context) => _KonataManagedImagePaintPassBox(feed);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _KonataManagedImagePaintPassBox).updateFeed(feed);
}

/// 每次真绘制均用新的事务标识，旧画面和别处绘制不能填充本事务。
final class _KonataManagedImagePaintTransaction {
  _KonataManagedImagePaintTransaction(this.wrapper);

  final RenderObject wrapper;
  KonataManagedImagePaintedFrame? frame;
}

final class _KonataManagedImagePaintPassBox extends RenderProxyBox {
  _KonataManagedImagePaintPassBox(this._feed);

  KonataManagedImageFrameFeed _feed;

  void updateFeed(KonataManagedImageFrameFeed value) {
    if (identical(_feed, value)) return;
    if (attached) _feed._unregisterPass(this);
    _feed = value;
    if (attached) _feed._registerPass(this);
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _feed._registerPass(this);
  }

  @override
  void detach() {
    _feed._unregisterPass(this);
    super.detach();
  }

  @override
  void dispose() {
    _feed._unregisterPass(this);
    super.dispose();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final pass = _feed._beginPass(this);
    try {
      super.paint(context, offset);
    } finally {
      _feed._endPass(pass);
    }
  }
}
