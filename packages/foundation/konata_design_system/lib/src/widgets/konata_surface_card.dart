import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_overlay_style.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import 'adaptive_responsive_row.dart';

/// 全站统一圆角 `16dp` 半透明微光卡片容器，直接透出底层系统 DWM 光影。
///
/// 静态卡片（`enableHover == false`）直接渲染轻量 `DecoratedBox` + `Padding`，
/// 避免为全站静态设置项与信息卡片分配多余的 `AnimationController` 与 Ticker。
class KonataSurfaceCard extends StatefulWidget {
  /// 创建微光描边卡片容器。
  const KonataSurfaceCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(18),
    this.radius = KonataOverlayStyle.cardRadius,
    this.enableHover = false,
    this.backgroundColor,
    this.borderColor,
  });

  /// 子组件。
  final Widget child;

  /// 内边距。
  final EdgeInsetsGeometry padding;

  /// 圆角半径（默认 16dp）。
  final double radius;

  /// 是否在鼠标悬停时平滑提亮半透明表面。
  final bool enableHover;

  /// 可选自定义表面背景色（用于选中高亮态等覆盖）。
  final Color? backgroundColor;

  /// 可选自定义 1px 边框色（用于选中高亮态等覆盖）。
  final Color? borderColor;

  @override
  State<KonataSurfaceCard> createState() => _KonataSurfaceCardState();
}

class _KonataSurfaceCardState extends State<KonataSurfaceCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final radius = widget.radius == KonataTheme.radiusCard
        ? KonataTheme.borderRadiusCard
        : BorderRadius.circular(widget.radius);

    if (!widget.enableHover) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: widget.backgroundColor,
          gradient: widget.backgroundColor == null ? KonataTheme.opticalSheenGradient(p, baseColor: p.surface) : null,
          borderRadius: radius,
          border: Border.all(color: widget.borderColor ?? p.hairline, width: 1),
        ),
        child: Padding(padding: widget.padding, child: widget.child),
      );
    }

    final box = AnimatedContainer(
      duration: KonataOverlayStyle.reduced(context) ? Duration.zero : KonataTheme.motionMicro,
      padding: widget.padding,
      decoration: BoxDecoration(
        color: widget.backgroundColor,
        gradient: widget.backgroundColor == null
            ? KonataTheme.opticalSheenGradient(p, hovered: _hovered, baseColor: _hovered ? p.surfaceHover : p.surface)
            : null,
        borderRadius: radius,
        border: Border.all(color: widget.borderColor ?? (_hovered ? p.hoverBorder : p.hairline), width: 1),
      ),
      child: widget.child,
    );

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: box,
    );
  }
}

/// 统一列表行组件，用于设置项卡片行、外部链接卡片与日志导出行。
class KonataListTile extends StatefulWidget {
  /// 创建列表行组件。
  const KonataListTile({
    super.key,
    required this.title,
    this.titleFontSize = KonataTheme.fontSizeSubtitle,
    this.subtitle,
    this.subtitleMaxLines = 4,
    this.keyboardActivation = false,
    this.leading,
    this.trailing,
    this.estimatedTrailingWidth = 68.0,
    this.expandTrailingWhenStacked = false,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    this.onTap,
  });

  /// 主标题。
  final String title;

  /// 标题绘制及换位测量共用的逻辑字号。
  final double titleFontSize;

  /// 可选副标题。
  final String? subtitle;

  /// 副标题行数限制；必要授权或风险说明可显式取消限制。
  final int? subtitleMaxLines;

  /// 分类等纯整行操作可显式开启键盘聚焦与激活。
  final bool keyboardActivation;

  /// 可选左侧图标或徽标。
  final Widget? leading;

  /// 可选右侧控件（如 Switch 或箭头图标）。
  final Widget? trailing;

  /// 预估右侧控件宽度（用于窄屏防挤字自动换位判断）。
  final double estimatedTrailingWidth;

  /// 自动换位至纵向堆叠时右侧控件是否横向撑满。
  final bool expandTrailingWhenStacked;

  /// 列表行内边距（支持在侧栏中按需收紧）。
  final EdgeInsetsGeometry padding;

  /// 点击整行回调。
  final VoidCallback? onTap;

  @override
  State<KonataListTile> createState() => _KonataListTileState();
}

class _KonataListTileState extends State<KonataListTile> {
  bool _hovered = false;
  bool _focused = false;

  void _setHovered(bool hovered) {
    if (_hovered == hovered || !mounted) return;
    setState(() => _hovered = hovered);
  }

  void _setFocusHighlight(bool focused) {
    if (_focused == focused || !mounted) return;
    setState(() => _focused = focused);
  }

  Widget _buildContent(BuildContext context, KonataPalette p) {
    final titleBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          widget.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: p.textPrimary, fontSize: widget.titleFontSize, fontWeight: FontWeight.w600),
        ),
        if (widget.subtitle != null && widget.subtitle!.isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(
            widget.subtitle!,
            maxLines: widget.subtitleMaxLines,
            overflow: widget.subtitleMaxLines == null ? TextOverflow.clip : TextOverflow.ellipsis,
            style: TextStyle(color: p.textSecondary, fontSize: KonataTheme.fontSizeBodyXs, height: 1.4),
          ),
        ],
      ],
    );

    if (widget.trailing == null) {
      return Row(
        children: [
          if (widget.leading != null) ...[widget.leading!, const SizedBox(width: 14)],
          Expanded(child: titleBlock),
        ],
      );
    }

    final leadingRow = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (widget.leading != null) ...[widget.leading!, const SizedBox(width: 14)],
        Expanded(child: titleBlock),
      ],
    );

    final scale = (MediaQuery.textScalerOf(context).scale(14.0) / 14.0).clamp(1.0, 1.45);
    final hasSubtitle = widget.subtitle != null && widget.subtitle!.isNotEmpty;
    var minLead = widget.leading != null ? 176.0 : 140.0;
    if (!hasSubtitle) {
      final titlePainter = TextPainter(
        text: TextSpan(
          text: widget.title,
          style: DefaultTextStyle.of(
            context,
          ).style.merge(TextStyle(fontSize: widget.titleFontSize, fontWeight: FontWeight.w600)),
        ),
        maxLines: 1,
        textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final iconSpace = widget.leading != null ? 40.0 : 4.0;
      final singleLineNeeded = (titlePainter.width + iconSpace) / scale;
      if (singleLineNeeded < minLead) {
        minLead = math.max(88.0, singleLineNeeded);
      }
    }

    return AdaptiveResponsiveRow(
      leading: leadingRow,
      trailing: widget.trailing!,
      estimatedTrailingWidth: widget.estimatedTrailingWidth,
      minLeadingWidth: minLead,
      expandTrailingWhenStacked: widget.expandTrailingWhenStacked,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final clickable = widget.onTap != null;
    final content = Padding(padding: widget.padding, child: _buildContent(context, p));

    // 非交互行不创建焦点或悬停目标；普通触屏列表维持轻量点击路径。
    if (!clickable) {
      return content;
    }
    final android = KonataAdaptiveTokens.isAndroid;
    final hoverFill = KonataTheme.surfaceCardSubtleBorder(p);
    if (widget.keyboardActivation) {
      return FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: _setHovered,
        onShowFocusHighlight: _setFocusHighlight,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _setFocusHighlight(true);
              widget.onTap?.call();
              return null;
            },
          ),
        },
        child: Builder(
          builder: (context) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              if (details.kind == PointerDeviceKind.mouse) {
                // 鼠标选择不接管键盘焦点，也不保留本行此前的键盘描边。
                _setFocusHighlight(false);
              } else if (!android) {
                // 桌面触控打开二级页时保留入口焦点，供路由返回后恢复。
                Focus.of(context).requestFocus();
              }
            },
            onTap: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: !android && _hovered ? hoverFill : Colors.transparent,
                border: _focused ? Border.all(color: p.accent) : null,
                borderRadius: KonataTheme.borderRadiusCard,
              ),
              child: content,
            ),
          ),
        ),
      );
    }
    if (android) {
      return GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: content);
    }

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => _setHovered(true),
      onExit: (_) => _setHovered(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _hovered ? hoverFill : Colors.transparent,
            borderRadius: KonataTheme.borderRadiusCard,
          ),
          child: content,
        ),
      ),
    );
  }
}

/// 同一设置卡片内相邻项目的分隔线，随主题调整明暗。
class KonataSettingsDivider extends StatelessWidget {
  /// 已有卡片内边距时无需再次缩进。
  const KonataSettingsDivider({super.key, this.indent = 0, this.gap = 0});

  /// 左右两端的缩进。
  final double indent;

  /// 分隔线上下各自保留的间距。
  final double gap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Divider(
      height: 1 + gap * 2,
      thickness: 1,
      indent: indent,
      endIndent: indent,
      color: p.isDark ? p.hairline : p.textPrimary.withValues(alpha: 0.10),
    );
  }
}

/// 表单/列表分组区标题。
class KonataSectionLabel extends StatelessWidget {
  /// 创建分组标题。
  const KonataSectionLabel({super.key, required this.text, this.padding = const EdgeInsets.only(bottom: 8)});

  /// 标题文本。
  final String text;

  /// 外边距。
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: padding,
      child: Text(text, style: KonataTheme.captionStyle(p, fontSize: KonataTheme.fontSizeCaption)),
    );
  }
}
