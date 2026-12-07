import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// 向设计系统子树广播「Windows 实时拖拽窗口缩放态」的零 Riverpod 作用域。
///
/// 宿主壳层将原生 `WM_ENTERSIZEMOVE` / `WM_EXITSIZEMOVE` 状态写入 [resizingListenable]，
/// 使所有 [KonataAdaptiveBackdropBlur] 在缩放期间原地挂起离屏模糊、松手首帧无感恢复。
class KonataWindowResizeScope extends InheritedWidget {
  /// 创建窗口实时缩放状态作用域。
  const KonataWindowResizeScope({
    super.key,
    required this.resizingListenable,
    required super.child,
  });

  /// 当前是否正处于实时拖拽窗口边框缩放状态。
  final ValueListenable<bool> resizingListenable;

  /// 查找祖先提供的缩放态通知器（未挂载作用域时返回 `null`）。
  static ValueListenable<bool>? maybeListenableOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<KonataWindowResizeScope>()
        ?.resizingListenable;
  }

  @override
  bool updateShouldNotify(KonataWindowResizeScope oldWidget) =>
      !identical(resizingListenable, oldWidget.resizingListenable);
}

/// 跨端自适应毛玻璃滤镜容器（严格 0 Riverpod 依赖）。
///
/// 职责与优化策略：
/// - 当祖先存在 [BackdropGroup] 且 [grouped] 为 `true` 时，自动切换为 `BackdropFilter.grouped`
///   使同屏多个悬浮胶囊共享单次 GPU 背景采样；
/// - 当祖先 [KonataWindowResizeScope] 指示正在实时缩放窗口时，
///   通过 `BackdropFilter(enabled: false)` 原地挂起离屏模糊并完整保留子树状态与装饰层，
///   松手后首帧无感恢复完整毛玻璃质感。
class KonataAdaptiveBackdropBlur extends StatelessWidget {
  /// 创建自适应毛玻璃滤镜容器。
  const KonataAdaptiveBackdropBlur({
    super.key,
    required this.filter,
    required this.child,
    this.enabled = true,
    this.grouped = true,
    this.navigationRefraction = false,
    this.navigationFallbackBlur = true,
    this.cornerRadius = 0.0,
    this.highlightDir = defaultHighlightDir,
  });

  /// 默认左上方光学高光入射向量。
  static const Offset defaultHighlightDir = Offset(-0.45, -0.893);

  /// 高斯模糊滤镜令牌（须来自 [KonataTheme] 具名常量）。
  final ui.ImageFilter filter;

  /// 内部前景内容。
  final Widget child;

  /// 是否启用实时毛玻璃模糊。
  final bool enabled;

  /// 祖先存在 [BackdropGroup] 时是否复用同组共享背景采样。
  final bool grouped;

  /// 仅受控渲染域可申请真实背层折射。
  final bool navigationRefraction;

  /// 已经是低频背层的导航区域在光学不可用时无需额外高斯模糊。
  final bool navigationFallbackBlur;

  /// 光学边缘折射使用的圆角半径（逻辑像素；`<= 0` 表示完整胶囊半短边半径）。
  final double cornerRadius;

  /// 动态高光归一化方向向量。
  final Offset highlightDir;

  @override
  Widget build(BuildContext context) {
    if (!enabled) {
      return child;
    }
    final resizingListenable = KonataWindowResizeScope.maybeListenableOf(
      context,
    );
    if (resizingListenable == null) {
      return _buildFilter(context, active: true);
    }
    return ValueListenableBuilder<bool>(
      valueListenable: resizingListenable,
      child: child,
      builder: (context, resizing, stableChild) {
        return _buildFilter(
          context,
          active: !resizing,
          overrideChild: stableChild,
        );
      },
    );
  }

  Widget _buildFilter(
    BuildContext context, {
    required bool active,
    Widget? overrideChild,
  }) {
    final targetChild = overrideChild ?? child;
    if (navigationRefraction) {
      return _DynamicHighlightLens(
        enabled: active,
        fallback: active && navigationFallbackBlur ? filter : null,
        fallbackKey: grouped ? BackdropGroup.of(context)?.backdropKey : null,
        cornerRadius: cornerRadius,
        baseHighlightDir: highlightDir,
        child: targetChild,
      );
    }
    if (grouped && BackdropGroup.of(context) != null) {
      return BackdropFilter.grouped(
        filter: filter,
        enabled: active,
        child: targetChild,
      );
    }
    return BackdropFilter(filter: filter, enabled: active, child: targetChild);
  }
}

/// 受控液态玻璃折射渲染域；关闭、能力不足或辅助功能要求时保留原背景滤镜。
/// 必须同时包含真实页面背层与玻璃表面，不采集屏幕或每帧读回图像。
class KonataNavigationRefractionScope extends StatelessWidget {
  const KonataNavigationRefractionScope({
    super.key,
    required this.enabled,
    this.demandActivated = false,
    required this.child,
  });

  /// 编译期折射全局开关，已完成多端验收并默认启用（仍保留 `--dart-define=KONATA_NAV_REFRACTION_PROTOTYPE=false` 回退）。
  static const bool prototypeEnabled = bool.fromEnvironment(
    'KONATA_NAV_REFRACTION_PROTOTYPE',
    defaultValue: true,
  );

  final bool enabled;

  /// 是否仅在子树实际挂载折射镜面时按需开启隔离绘制（根浮层域避免空窗期全屏离屏拷贝）。
  final bool demandActivated;
  final Widget child;
  static Future<ui.FragmentProgram?>? _program;
  static ui.FragmentProgram? _resolvedProgram;

  /// 查询祖先渲染域是否允许当前子树启用实时背层折射（无障碍/高对比/降动画/着色器不可用时返回 `false`）。
  static bool isOptedIn(BuildContext context) {
    return context
            .dependOnInheritedWidgetOfExactType<
              _NavigationRefractionPolicyScope
            >()
            ?.allowed ??
        false;
  }

  static Future<ui.FragmentProgram?> _load() async {
    try {
      final loaded = await ui.FragmentProgram.fromAsset(
        'packages/konata_design_system/shaders/navigation_edge_refraction.frag',
      );
      _resolvedProgram = loaded;
      return loaded;
    } on Object {
      // 加载失败时本会话稳定回退，不在滚动中重复编译。
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final allowed =
        enabled &&
        ui.ImageFilter.isShaderFilterSupported &&
        !(MediaQuery.maybeHighContrastOf(context) ?? false) &&
        !(MediaQuery.maybeAccessibleNavigationOf(context) ?? false) &&
        !(MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    final ratio = MediaQuery.devicePixelRatioOf(context);
    return _NavigationRefractionPolicyScope(
      allowed: allowed,
      child: FutureBuilder<ui.FragmentProgram?>(
        initialData: allowed ? _resolvedProgram : null,
        future: allowed ? (_program ??= _load()) : null,
        builder: (context, snapshot) => _NavigationOpticsDomain(
          program: allowed
              ? (snapshot.data ?? _resolvedProgram)
              : null,
          pixelRatio: ratio,
          demandActivated: demandActivated,
          child: child,
        ),
      ),
    );
  }
}

class _NavigationRefractionPolicyScope extends InheritedWidget {
  const _NavigationRefractionPolicyScope({
    required this.allowed,
    required super.child,
  });

  final bool allowed;

  @override
  bool updateShouldNotify(_NavigationRefractionPolicyScope oldWidget) =>
      allowed != oldWidget.allowed;
}

class _NavigationOpticsDomain extends SingleChildRenderObjectWidget {
  const _NavigationOpticsDomain({
    required this.program,
    required this.pixelRatio,
    required this.demandActivated,
    required super.child,
  });
  final ui.FragmentProgram? program;
  final double pixelRatio;
  final bool demandActivated;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderNavigationOpticsDomain(program, pixelRatio, demandActivated);
  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderNavigationOpticsDomain).update(
        program,
        pixelRatio,
        demandActivated,
      );
}

bool _opticsPixelAligned(double value) =>
    value.isFinite && (value - value.roundToDouble()).abs() < .001;

class _RenderNavigationOpticsDomain extends RenderClipRect {
  _RenderNavigationOpticsDomain(
    this.program,
    this.dpr,
    this.demandActivated,
  ) : super(clipBehavior: Clip.none) {
    _sync();
  }
  ui.FragmentProgram? program;
  double dpr;
  bool demandActivated;
  final Set<_RenderNavigationRefractionLens> _lenses =
      <_RenderNavigationRefractionLens>{};

  bool get active =>
      program != null &&
      dpr.isFinite &&
      dpr > 0 &&
      ui.ImageFilter.isShaderFilterSupported &&
      (!demandActivated || _lenses.isNotEmpty);

  void _notifyLenses() {
    for (final lens in _lenses) {
      lens.markNeedsPaint();
    }
  }

  void _registerLens(_RenderNavigationRefractionLens lens) {
    if (_lenses.add(lens) && demandActivated) {
      _sync();
      markNeedsPaint();
      lens.markNeedsPaint();
    }
  }

  void _unregisterLens(_RenderNavigationRefractionLens lens) {
    if (_lenses.remove(lens) && demandActivated) {
      _sync();
      markNeedsPaint();
    }
  }

  bool get aligned {
    if (!active || !hasSize) return false;
    final translation = MatrixUtils.getAsTranslation(getTransformTo(null));
    return translation != null &&
        _opticsPixelAligned(translation.dx * dpr) &&
        _opticsPixelAligned(translation.dy * dpr) &&
        _opticsPixelAligned(size.width * dpr) &&
        _opticsPixelAligned(size.height * dpr);
  }

  void _sync() {
    clipBehavior = active ? Clip.antiAliasWithSaveLayer : Clip.none;
  }

  void update(ui.FragmentProgram? value, double ratio, bool demand) {
    if (program == value && dpr == ratio && demandActivated == demand) return;
    program = value;
    dpr = ratio;
    demandActivated = demand;
    _sync();
    markNeedsPaint();
    // 跨越整屏 RepaintBoundary 时，同步唤醒内部镜面重绘以切换实时着色器。
    _notifyLenses();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    // 非对齐时连隔离通道一起绕过，保持底层原有像素。
    if (!aligned) {
      layer = null;
      if (child != null) context.paintChild(child!, offset);
      return;
    }
    super.paint(context, offset);
  }
}

class _NavigationRefractionLens extends SingleChildRenderObjectWidget {
  const _NavigationRefractionLens({
    required this.enabled,
    required this.fallback,
    required this.fallbackKey,
    required this.cornerRadius,
    required this.highlightDir,
    required super.child,
  });
  final bool enabled;
  final ui.ImageFilter? fallback;
  final BackdropKey? fallbackKey;
  final double cornerRadius;
  final Offset highlightDir;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderNavigationRefractionLens(
        enabled,
        fallback,
        fallbackKey,
        cornerRadius,
        highlightDir,
      );
  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderNavigationRefractionLens).update(
        enabled,
        fallback,
        fallbackKey,
        cornerRadius,
        highlightDir,
      );
}

typedef _NavigationOpticsGeometry = (
  ui.FragmentProgram,
  Size,
  Rect,
  double,
  double,
  Offset,
);

class _RenderNavigationRefractionLens extends RenderProxyBox {
  _RenderNavigationRefractionLens(
    this._enabled,
    this._fallback,
    this._fallbackKey,
    this._cornerRadius,
    this._highlightDir,
  );
  bool _enabled;
  ui.ImageFilter? _fallback;
  BackdropKey? _fallbackKey;
  double _cornerRadius;
  Offset _highlightDir;
  ui.FragmentShader? _shader;
  ui.ImageFilter? _filter;
  _NavigationOpticsGeometry? _cached;
  _RenderNavigationOpticsDomain? _boundDomain;

  _RenderNavigationOpticsDomain? _findOpticsDomain() {
    RenderObject? ancestor = parent;
    while (ancestor != null) {
      if (ancestor is _RenderNavigationOpticsDomain) return ancestor;
      ancestor = ancestor.parent;
    }
    return null;
  }

  void _syncBoundDomain() {
    final next = attached ? _findOpticsDomain() : null;
    if (identical(next, _boundDomain)) return;
    _boundDomain?._unregisterLens(this);
    _boundDomain = next;
    _boundDomain?._registerLens(this);
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _syncBoundDomain();
  }

  @override
  void detach() {
    _boundDomain?._unregisterLens(this);
    _boundDomain = null;
    super.detach();
  }

  void update(
    bool enabled,
    ui.ImageFilter? fallback,
    BackdropKey? fallbackKey,
    double cornerRadius,
    Offset highlightDir,
  ) {
    if (_enabled == enabled &&
        _fallback == fallback &&
        _fallbackKey == fallbackKey &&
        _cornerRadius == cornerRadius &&
        _highlightDir == highlightDir) {
      return;
    }
    _enabled = enabled;
    _fallback = fallback;
    _fallbackKey = fallbackKey;
    _cornerRadius = cornerRadius;
    _highlightDir = highlightDir;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => child != null;

  _NavigationOpticsGeometry? _geometry() {
    if (!_enabled || child == null || size.isEmpty || !size.isFinite) {
      return null;
    }
    _syncBoundDomain();
    RenderObject? ancestor = parent;
    while (ancestor != null && ancestor is! _RenderNavigationOpticsDomain) {
      // 剔除会独立开设离屏层或局部裁剪纹理坐标的祖先，保障采自同一渲染域的像素严格对齐。
      if (ancestor is RenderBackdropFilter ||
          ancestor is RenderShaderMask ||
          ancestor is RenderAbstractViewport) {
        return null;
      }
      if ((ancestor is RenderClipRect &&
              ancestor.clipBehavior == Clip.antiAliasWithSaveLayer) ||
          (ancestor is RenderClipRRect &&
              ancestor.clipBehavior == Clip.antiAliasWithSaveLayer) ||
          (ancestor is RenderClipOval &&
              ancestor.clipBehavior == Clip.antiAliasWithSaveLayer) ||
          (ancestor is RenderClipPath &&
              ancestor.clipBehavior == Clip.antiAliasWithSaveLayer)) {
        return null;
      }
      if ((ancestor is RenderPhysicalModel &&
              ancestor.clipBehavior != Clip.none) ||
          (ancestor is RenderPhysicalShape &&
              ancestor.clipBehavior != Clip.none)) {
        return null;
      }
      if ((ancestor is RenderOpacity && ancestor.opacity < 0.999) ||
          (ancestor is RenderAnimatedOpacity &&
              ancestor.opacity.value < 0.999)) {
        return null;
      }
      ancestor = ancestor.parent;
    }
    if (ancestor is! _RenderNavigationOpticsDomain || !ancestor.aligned) {
      return null;
    }
    // 仅允许与渲染域保持等幅零偏移的整屏重绘边界（如流光画布或路由层），防止独立局部缓存保留旧坐标。
    RenderObject? boundaryCheck = parent;
    while (boundaryCheck != null && !identical(boundaryCheck, ancestor)) {
      if (boundaryCheck.isRepaintBoundary) {
        if (boundaryCheck is! RenderBox || !boundaryCheck.hasSize) return null;
        final offsetToDomain = MatrixUtils.getAsTranslation(
          boundaryCheck.getTransformTo(ancestor),
        );
        if (offsetToDomain == null ||
            offsetToDomain.dx.abs() > 0.01 ||
            offsetToDomain.dy.abs() > 0.01 ||
            (boundaryCheck.size.width - ancestor.size.width).abs() > 0.01 ||
            (boundaryCheck.size.height - ancestor.size.height).abs() > 0.01) {
          return null;
        }
      }
      boundaryCheck = boundaryCheck.parent;
    }
    final relative = MatrixUtils.getAsTranslation(getTransformTo(ancestor));
    if (relative == null) return null;
    final rect = relative & size;
    if (!rect.isFinite ||
        rect.left < 0 ||
        rect.top < 0 ||
        rect.right > ancestor.size.width ||
        rect.bottom > ancestor.size.height) {
      return null;
    }
    return (
      ancestor.program!,
      ancestor.size,
      rect,
      ancestor.dpr,
      _cornerRadius,
      _highlightDir,
    );
  }

  void _retire() {
    final old = _shader;
    _shader = null;
    _filter = null;
    _cached = null;
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  ui.ImageFilter? _sync(_NavigationOpticsGeometry? geometry) {
    if (geometry == null) {
      _retire();
      return null;
    }
    if (_cached == geometry) return _filter;
    _retire();
    final (program, scopeSize, rect, dpr, cornerRadius, highlightDir) =
        geometry;
    ui.FragmentShader? shader;
    try {
      shader = program.fragmentShader();
      final values = [
        scopeSize.width * dpr,
        scopeSize.height * dpr,
        rect.left * dpr,
        rect.top * dpr,
        rect.width * dpr,
        rect.height * dpr,
        dpr,
        1.0,
        cornerRadius > 0 ? cornerRadius * dpr : 0.0,
        highlightDir.dx,
        highlightDir.dy,
      ];
      for (var i = 0; i < values.length; i++) {
        shader.setFloat(i + 2, values[i]);
      }
      _filter = ui.ImageFilter.shader(shader);
      _shader = shader;
      _cached = geometry;
      return _filter;
    } on Object {
      shader?.dispose();
      return null;
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final optical = _sync(_geometry());
    final filter = optical ?? _fallback;
    if (filter == null || child == null) {
      layer = null;
      super.paint(context, offset);
      return;
    }
    // 外层公共胶囊负责圆角裁剪，前景文字和交互不参与折射。
    final target = layer as BackdropFilterLayer? ?? BackdropFilterLayer();
    target.filter = filter;
    target.backdropKey = optical == null ? _fallbackKey : null;
    layer = target;
    context.pushLayer(target, super.paint, offset);
  }

  @override
  void dispose() {
    _boundDomain?._unregisterLens(this);
    _boundDomain = null;
    _retire();
    super.dispose();
  }
}

/// 在不破坏折射渲染域祖先白名单的前提下，根据指针悬停微调边缘高光入射角。
class _DynamicHighlightLens extends StatefulWidget {
  const _DynamicHighlightLens({
    required this.enabled,
    required this.fallback,
    required this.fallbackKey,
    required this.cornerRadius,
    required this.baseHighlightDir,
    required this.child,
  });

  final bool enabled;
  final ui.ImageFilter? fallback;
  final BackdropKey? fallbackKey;
  final double cornerRadius;
  final Offset baseHighlightDir;
  final Widget child;

  @override
  State<_DynamicHighlightLens> createState() => _DynamicHighlightLensState();
}

class _DynamicHighlightLensState extends State<_DynamicHighlightLens> {
  Offset? _hoverHighlightDir;

  Offset _computeHighlightDir(Offset localPosition, Size size) {
    if (size.width <= 0 || size.height <= 0) {
      return widget.baseHighlightDir;
    }
    final nx = ((localPosition.dx / size.width) - 0.5) * 1.4;
    final ny = ((localPosition.dy / size.height) - 0.5) * 1.4;
    final blended = Offset(
      widget.baseHighlightDir.dx * 0.65 + nx * 0.35,
      widget.baseHighlightDir.dy * 0.65 + ny * 0.35,
    );
    final len = blended.distance;
    if (len < 0.001) return widget.baseHighlightDir;
    return Offset(blended.dx / len, blended.dy / len);
  }

  @override
  Widget build(BuildContext context) {
    final disableMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final activeTracking = widget.enabled && !disableMotion;
    final effectiveDir = activeTracking
        ? (_hoverHighlightDir ?? widget.baseHighlightDir)
        : widget.baseHighlightDir;

    return _NavigationRefractionLens(
      enabled: widget.enabled,
      fallback: widget.fallback,
      fallbackKey: widget.fallbackKey,
      cornerRadius: widget.cornerRadius,
      highlightDir: effectiveDir,
      child: activeTracking
          ? MouseRegion(
              opaque: false,
              onHover: (event) {
                final box = context.findRenderObject() as RenderBox?;
                if (box == null || !box.hasSize) return;
                final nextDir = _computeHighlightDir(
                  event.localPosition,
                  box.size,
                );
                final prev = _hoverHighlightDir;
                if (prev == null || (nextDir - prev).distanceSquared >= 0.002) {
                  setState(() => _hoverHighlightDir = nextDir);
                }
              },
              onExit: (_) {
                if (_hoverHighlightDir != null) {
                  setState(() => _hoverHighlightDir = null);
                }
              },
              child: widget.child,
            )
          : widget.child,
    );
  }
}
