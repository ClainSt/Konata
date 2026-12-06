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
  });

  /// 高斯模糊滤镜令牌（须来自 [KonataTheme] 具名常量）。
  final ui.ImageFilter filter;

  /// 内部前景内容。
  final Widget child;

  /// 是否启用实时毛玻璃模糊。
  final bool enabled;

  /// 祖先存在 [BackdropGroup] 时是否复用同组共享背景采样。
  final bool grouped;

  /// 仅主导航的受控渲染域可申请真实背层折射。
  final bool navigationRefraction;

  /// 已经是低频背层的导航区域在光学不可用时无需额外高斯模糊。
  final bool navigationFallbackBlur;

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
      return _NavigationRefractionLens(
        enabled: active,
        fallback: active && navigationFallbackBlur ? filter : null,
        fallbackKey: grouped ? BackdropGroup.of(context)?.backdropKey : null,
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

/// 主导航实验渲染域；关闭、能力不足或辅助功能要求时保留原背景滤镜。
/// 必须同时包含真实页面背层与导航，不采集屏幕或每帧读回图像。
class KonataNavigationRefractionScope extends StatelessWidget {
  const KonataNavigationRefractionScope({
    super.key,
    required this.enabled,
    required this.child,
  });
  final bool enabled;
  final Widget child;
  static Future<ui.FragmentProgram?>? _program;
  static Future<ui.FragmentProgram?> _load() async {
    try {
      return await ui.FragmentProgram.fromAsset(
        'packages/konata_design_system/shaders/navigation_edge_refraction.frag',
      );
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
    return FutureBuilder<ui.FragmentProgram?>(
      future: allowed ? (_program ??= _load()) : null,
      builder: (context, snapshot) => _NavigationOpticsDomain(
        program: allowed && snapshot.connectionState == ConnectionState.done
            ? snapshot.data
            : null,
        pixelRatio: ratio,
        child: child,
      ),
    );
  }
}

class _NavigationOpticsDomain extends SingleChildRenderObjectWidget {
  const _NavigationOpticsDomain({
    required this.program,
    required this.pixelRatio,
    required super.child,
  });
  final ui.FragmentProgram? program;
  final double pixelRatio;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderNavigationOpticsDomain(program, pixelRatio);
  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderNavigationOpticsDomain).update(
        program,
        pixelRatio,
      );
}

bool _opticsPixelAligned(double value) =>
    value.isFinite && (value - value.roundToDouble()).abs() < .001;

class _RenderNavigationOpticsDomain extends RenderClipRect {
  _RenderNavigationOpticsDomain(this.program, this.dpr)
    : super(clipBehavior: Clip.none) {
    _sync();
  }
  ui.FragmentProgram? program;
  double dpr;
  bool get active =>
      program != null &&
      dpr.isFinite &&
      dpr > 0 &&
      ui.ImageFilter.isShaderFilterSupported;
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

  void update(ui.FragmentProgram? value, double ratio) {
    if (program == value && dpr == ratio) return;
    program = value;
    dpr = ratio;
    _sync();
    markNeedsPaint();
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
    required super.child,
  });
  final bool enabled;
  final ui.ImageFilter? fallback;
  final BackdropKey? fallbackKey;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderNavigationRefractionLens(enabled, fallback, fallbackKey);
  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderNavigationRefractionLens).update(
        enabled,
        fallback,
        fallbackKey,
      );
}

typedef _NavigationOpticsGeometry = (ui.FragmentProgram, Size, Rect, double);

class _RenderNavigationRefractionLens extends RenderProxyBox {
  _RenderNavigationRefractionLens(
    this._enabled,
    this._fallback,
    this._fallbackKey,
  );
  bool _enabled;
  ui.ImageFilter? _fallback;
  BackdropKey? _fallbackKey;
  ui.FragmentShader? _shader;
  ui.ImageFilter? _filter;
  _NavigationOpticsGeometry? _cached;

  void update(
    bool enabled,
    ui.ImageFilter? fallback,
    BackdropKey? fallbackKey,
  ) {
    if (_enabled == enabled &&
        _fallback == fallback &&
        _fallbackKey == fallbackKey) {
      return;
    }
    _enabled = enabled;
    _fallback = fallback;
    _fallbackKey = fallbackKey;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => child != null;

  _NavigationOpticsGeometry? _geometry() {
    if (!_enabled || child == null || size.isEmpty || !size.isFinite) {
      return null;
    }
    RenderObject? ancestor = parent;
    while (ancestor != null && ancestor is! _RenderNavigationOpticsDomain) {
      // 只接受不会另开采样通道的公开渲染类型；未知层和缓存边界回退。
      if (ancestor.isRepaintBoundary) return null;
      final kind = ancestor.runtimeType;
      final known =
          kind == RenderStack ||
          kind == RenderTransform ||
          kind == RenderPositionedBox ||
          kind == RenderConstrainedBox ||
          kind == RenderPadding ||
          kind == RenderIgnorePointer ||
          kind == RenderSemanticsAnnotations ||
          kind == RenderFlex ||
          kind == RenderDecoratedBox;
      final safeClip =
          (kind == RenderClipRect &&
              (ancestor as RenderClipRect).clipBehavior !=
                  Clip.antiAliasWithSaveLayer) ||
          (kind == RenderClipRRect &&
              (ancestor as RenderClipRRect).clipBehavior !=
                  Clip.antiAliasWithSaveLayer);
      if (!known && !safeClip) return null;
      ancestor = ancestor.parent;
    }
    if (ancestor is! _RenderNavigationOpticsDomain || !ancestor.aligned) {
      return null;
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
    return (ancestor.program!, ancestor.size, rect, ancestor.dpr);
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
    final (program, scopeSize, rect, dpr) = geometry;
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
    _retire();
    super.dispose();
  }
}
