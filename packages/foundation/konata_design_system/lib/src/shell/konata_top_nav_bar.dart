import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import '../widgets/konata_adaptive_blur.dart';
import '../widgets/konata_glass_capsule.dart';
import '../widgets/konata_tooltip.dart';
import 'capsule_navigation.dart';
import 'konata_desktop_navigation.dart';

/// 透明桌面顶栏（高 52px，零桌面原生插件依赖），导航项融入原生顶栏。
///
/// 左侧语义图形与文字横向排布并带连续滑动高亮胶囊；右侧保留展开式搜索框、亮/暗主题切换与可选窗口控制槽位；
/// 窗口拖拽区与原生三键由桌面宿主壳通过 [windowDragBackground] 与 [trailingWindowControls] 注入，
/// 彻底避免向 Android 产物引入桌面插件。
class KonataTopNavBar extends StatefulWidget {
  /// 创建极简无框桌面顶栏。
  const KonataTopNavBar({
    super.key,
    required this.selectedIndex,
    required this.onSelectedIndexChanged,
    required this.searchQuery,
    required this.onSearchChanged,
    required this.searchFocusNode,
    required this.searchExpanded,
    required this.onSearchExpandedChanged,
    required this.onToggleTheme,
    this.items = KonataNavItem.defaults,
    this.showSearch = true,
    this.windowDragBackground,
    this.trailingWindowControls,
    this.navigationRefraction = false,
  });

  /// 顶栏导航条目集合（默认四主页）。
  final List<KonataNavItem> items;

  /// 当前激活页签下标。
  final int selectedIndex;

  /// 切换页签回调。
  final ValueChanged<int> onSelectedIndexChanged;

  /// 是否在当前页显示展开式搜索框（通常仅在媒体库页开启）。
  final bool showSearch;

  /// 当前搜索关键词。
  final String searchQuery;

  /// 搜索词变更回调（带防抖与输入法组合态保护）。
  final ValueChanged<String> onSearchChanged;

  /// 外部可触发聚焦的搜索焦点节点（供 `Ctrl + K` 快捷键使用）。
  final FocusNode searchFocusNode;

  /// 搜索框是否处于展开态。
  final bool searchExpanded;

  /// 搜索框展开态切换回调。
  final ValueChanged<bool> onSearchExpandedChanged;

  /// 一键切换亮/暗主题回调。
  final VoidCallback onToggleTheme;

  /// 可选底层空白区拖拽宿主（Windows 桌面宿主传入 `DragToMoveArea`）。
  final Widget? windowDragBackground;

  /// 可选最右侧窗口控制三键（Windows 桌面宿主传入 `WindowControls`）。
  final Widget? trailingWindowControls;

  /// 是否在受控折射域中将顶栏升级为真实背层折射液态玻璃胶囊。
  final bool navigationRefraction;

  @override
  State<KonataTopNavBar> createState() => _KonataTopNavBarState();
}

class _KonataTopNavBarState extends State<KonataTopNavBar> {
  late final TextEditingController _controller;
  late final FocusNode _searchEscapeFocusNode;
  Timer? _searchDebounce;
  late String _lastDispatchedQuery;

  @override
  void initState() {
    super.initState();
    _lastDispatchedQuery = widget.searchQuery;
    _controller = TextEditingController(text: widget.searchQuery);
    _controller.addListener(_handleControllerValueChanged);
    _searchEscapeFocusNode = FocusNode(skipTraversal: true);
    widget.searchFocusNode.addListener(_handleFocusChange);
  }

  @override
  void didUpdateWidget(covariant KonataTopNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.searchQuery != widget.searchQuery &&
        widget.searchQuery != _lastDispatchedQuery) {
      _searchDebounce?.cancel();
      _searchDebounce = null;
      _lastDispatchedQuery = widget.searchQuery;
      if (_controller.text != widget.searchQuery) {
        _controller.value = TextEditingValue(
          text: widget.searchQuery,
          selection: TextSelection.collapsed(offset: widget.searchQuery.length),
        );
      }
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _controller.removeListener(_handleControllerValueChanged);
    widget.searchFocusNode.removeListener(_handleFocusChange);
    _searchEscapeFocusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _handleControllerValueChanged() {
    final value = _controller.value;
    if (value.text == _lastDispatchedQuery) return;
    // 输入法拼音组合尚未上屏前跳过过滤，避免未定稿字符频繁重绘海报墙。
    if (value.composing.isValid &&
        !value.composing.isCollapsed &&
        value.text.isNotEmpty) {
      return;
    }
    _searchDebounce?.cancel();
    if (value.text.isEmpty) {
      _searchDebounce = null;
      _dispatchSearchQuery('');
      return;
    }
    _searchDebounce = Timer(KonataTheme.searchInputDebounce, () {
      _searchDebounce = null;
      if (!mounted) return;
      _dispatchSearchQuery(_controller.text);
    });
  }

  void _dispatchSearchQuery(String query) {
    if (_lastDispatchedQuery == query) return;
    _lastDispatchedQuery = query;
    widget.onSearchChanged(query);
  }

  void _flushSearchImmediately() {
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _dispatchSearchQuery(_controller.text);
  }

  void _handleFocusChange() {
    if (!widget.searchFocusNode.hasFocus &&
        _controller.text.trim().isEmpty &&
        widget.searchExpanded) {
      widget.onSearchExpandedChanged(false);
    }
  }

  void _collapseSearch() {
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _controller.clear();
    _dispatchSearchQuery('');
    widget.searchFocusNode.unfocus();
    widget.onSearchExpandedChanged(false);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final useOpticsBar =
        widget.navigationRefraction ||
        KonataNavigationRefractionScope.isOptedIn(context);

    Widget buildSearchBox(double searchExpandedWidth) => _ExpandableSearchBox(
      expanded: widget.searchExpanded,
      expandedWidth: searchExpandedWidth,
      controller: _controller,
      focusNode: widget.searchFocusNode,
      escapeFocusNode: _searchEscapeFocusNode,
      onExpand: () {
        widget.onSearchExpandedChanged(true);
        widget.searchFocusNode.requestFocus();
      },
      onSubmitted: _flushSearchImmediately,
      onCollapse: _collapseSearch,
    );

    Widget buildThemeButton() => _TopNavIconButton(
      tooltip: p.isDark ? '浅色模式' : '深色模式',
      icon: p.isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
      color: p.textSecondary,
      hoverBg: p.secondaryButtonBg,
      hoverColor: p.textPrimary,
      onPressed: widget.onToggleTheme,
    );

    if (useOpticsBar) {
      final viewportWidth = MediaQuery.sizeOf(context).width;
      final compactOuter = viewportWidth < 360;
      final outerPad = compactOuter
          ? 8.0
          : KonataTheme.topNavOuterHorizontalPadding;
      final innerWidth = (viewportWidth - outerPad * 2).clamp(
        0.0,
        double.infinity,
      );
      final controlsReserve = widget.trailingWindowControls != null
          ? 124.0
          : 0.0;
      final rightFixedWidth =
          48.0 + controlsReserve + (innerWidth >= 240 ? 8.0 : 0.0);
      final searchExpandedWidth = (innerWidth - rightFixedWidth).clamp(
        32.0,
        236.0,
      );
      final navMaxWidth = (innerWidth -
              (widget.showSearch && widget.searchExpanded
                  ? searchExpandedWidth + 68.0
                  : 88.0) -
              controlsReserve)
          .clamp(120.0, double.infinity);

      final desktopNav = KonataDesktopNavigation(
        items: widget.items,
        selectedIndex: widget.selectedIndex,
        onSelectedIndexChanged: widget.onSelectedIndexChanged,
      );

      final utilityRow = Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (widget.showSearch) ...[
            buildSearchBox(searchExpandedWidth),
            const SizedBox(width: 4),
          ],
          buildThemeButton(),
        ],
      );

      return SizedBox(
        height: KonataTheme.topNavHeight,
        child: Stack(
          children: <Widget>[
            if (widget.windowDragBackground != null)
              Positioned.fill(child: widget.windowDragBackground!),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: outerPad),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: KonataGlassCapsule(
                        key: const ValueKey('top_nav_glass_capsule'),
                        navigationRefraction: true,
                        radius: KonataTheme.radiusPill,
                        showShadow: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: navMaxWidth),
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            physics: const ClampingScrollPhysics(),
                            child: desktopNav,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (innerWidth >= 240) const SizedBox(width: 8),
                  KonataGlassCapsule(
                    key: const ValueKey('top_nav_utility_glass_capsule'),
                    navigationRefraction: true,
                    radius: KonataTheme.radiusPill,
                    showShadow: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 3,
                    ),
                    child: utilityRow,
                  ),
                  if (widget.trailingWindowControls != null) ...[
                    const SizedBox(width: 8),
                    widget.trailingWindowControls!,
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    }

    return ClipRect(
      child: SizedBox(
        height: KonataTheme.topNavHeight,
        child: Stack(
          children: <Widget>[
            if (widget.windowDragBackground != null)
              Positioned.fill(child: widget.windowDragBackground!),
            LayoutBuilder(
              builder: (context, constraints) {
                final compactOuter = constraints.maxWidth < 360;
                final outerPad = compactOuter
                    ? 8.0
                    : KonataTheme.topNavOuterHorizontalPadding;
                final innerWidth = (constraints.maxWidth - outerPad * 2).clamp(
                  0.0,
                  double.infinity,
                );
                final controlsReserve = widget.trailingWindowControls != null
                    ? 116.0
                    : 0.0;
                final rightFixedWidth =
                    36.0 + controlsReserve + (innerWidth >= 240 ? 8.0 : 0.0);
                final searchExpandedWidth = (innerWidth - rightFixedWidth)
                    .clamp(32.0, 236.0);
                return Padding(
                  padding: EdgeInsets.symmetric(horizontal: outerPad),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            physics: const ClampingScrollPhysics(),
                            child: KonataDesktopNavigation(
                              items: widget.items,
                              selectedIndex: widget.selectedIndex,
                              onSelectedIndexChanged:
                                  widget.onSelectedIndexChanged,
                            ),
                          ),
                        ),
                      ),
                      if (innerWidth >= 240) const SizedBox(width: 8),
                      if (widget.showSearch) ...[
                        buildSearchBox(searchExpandedWidth),
                        const SizedBox(width: 4),
                      ],
                      buildThemeButton(),
                      if (widget.trailingWindowControls != null) ...[
                        const SizedBox(width: 8),
                        widget.trailingWindowControls!,
                      ],
                    ],
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _ExpandableSearchBox extends StatelessWidget {
  const _ExpandableSearchBox({
    required this.expanded,
    required this.expandedWidth,
    required this.controller,
    required this.focusNode,
    required this.escapeFocusNode,
    required this.onExpand,
    required this.onSubmitted,
    required this.onCollapse,
  });

  final bool expanded;
  final double expandedWidth;
  final TextEditingController controller;
  final FocusNode focusNode;
  final FocusNode escapeFocusNode;
  final VoidCallback onExpand;
  final VoidCallback onSubmitted;
  final VoidCallback onCollapse;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final showExpanded = expanded && expandedWidth >= 96.0;
    final targetWidth = showExpanded ? expandedWidth : 32.0;

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: expandedWidth),
      child: AnimatedContainer(
        duration: KonataTheme.navSliderDuration,
        curve: KonataTheme.interactionCurve,
        width: targetWidth,
        height: 32,
        decoration: BoxDecoration(
          color: showExpanded ? p.softFill : p.softFill.withValues(alpha: 0),
          borderRadius: KonataTheme.borderRadiusSheet,
        ),
        child: showExpanded
            ? Listener(
                behavior: HitTestBehavior.opaque,
                child: ClipRect(
                  child: OverflowBox(
                    minWidth: expandedWidth,
                    maxWidth: expandedWidth,
                    minHeight: 32,
                    maxHeight: 32,
                    alignment: Alignment.centerLeft,
                    child: KeyboardListener(
                      focusNode: escapeFocusNode,
                      onKeyEvent: (event) {
                        if (event is KeyDownEvent &&
                            event.logicalKey == LogicalKeyboardKey.escape) {
                          onCollapse();
                        }
                      },
                      child: Row(
                        children: <Widget>[
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: focusNode.requestFocus,
                            child: Padding(
                              padding: const EdgeInsets.only(
                                left: 10,
                                right: 6,
                              ),
                              child: Icon(
                                Icons.search_rounded,
                                size: 15,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                          Expanded(
                            child: TextField(
                              key: const ValueKey('top_nav_search_text_field'),
                              controller: controller,
                              focusNode: focusNode,
                              onSubmitted: (_) => onSubmitted(),
                              style: TextStyle(
                                color: p.textPrimary,
                                fontSize: KonataTheme.fontSizeBodyXs,
                              ),
                              decoration: const InputDecoration(
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                isDense: true,
                                contentPadding: EdgeInsets.zero,
                              ),
                            ),
                          ),
                          _TopNavIconButton(
                            tooltip: '清空并收起',
                            icon: Icons.close_rounded,
                            iconSize: 14,
                            size: 28,
                            color: p.textSecondary,
                            hoverBg: Colors.transparent,
                            hoverColor: p.textPrimary,
                            onPressed: onCollapse,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              )
            : _TopNavIconButton(
                tooltip: '搜索媒体库',
                icon: Icons.search_rounded,
                color: p.textSecondary,
                hoverBg: p.secondaryButtonBg,
                hoverColor: p.textPrimary,
                onPressed: onExpand,
              ),
      ),
    );
  }
}

class _TopNavIconButton extends StatefulWidget {
  const _TopNavIconButton({
    required this.tooltip,
    required this.icon,
    required this.color,
    required this.hoverBg,
    required this.hoverColor,
    required this.onPressed,
    this.iconSize = 17,
    this.size = 32,
  });

  final String tooltip;
  final IconData icon;
  final Color color;
  final Color hoverBg;
  final Color hoverColor;
  final VoidCallback onPressed;
  final double iconSize;
  final double size;

  @override
  State<_TopNavIconButton> createState() => _TopNavIconButtonState();
}

class _TopNavIconButtonState extends State<_TopNavIconButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return KonataTooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          child: SizedBox(
            width: widget.size,
            height: widget.size,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: _hovered ? widget.hoverBg : Colors.transparent,
                borderRadius: KonataTheme.borderRadiusControl,
              ),
              child: Center(
                child: Icon(
                  widget.icon,
                  size: widget.iconSize,
                  color: _hovered ? widget.hoverColor : widget.color,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
