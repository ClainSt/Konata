import 'package:material_ui/material_ui.dart';

import '../shell/konata_top_clearance_scope.dart';
import '../tokens/konata_adaptive_tokens.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import '../tokens/konata_typography.dart';

/// 四个一级页面共享标题语义、边距和最小行高，附加控件不足宽度时自然换行。
class KonataPageHeader extends StatelessWidget {
  /// 创建统一一级页头。
  const KonataPageHeader({
    super.key,
    required this.title,
    this.badge,
    this.actions = const [],
    this.searchContent,
  });

  /// 一级标题。
  final String title;

  /// 紧邻标题的统计或分类控件。
  final Widget? badge;

  /// 右侧操作区。
  final List<Widget> actions;

  /// 展开搜索时替代普通标题行的交互内容。
  final Widget? searchContent;

  /// 统一依据父级净宽切换边距。
  static const double wideBreakpoint = 620;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= wideBreakpoint;
        final horizontal = wide
            ? KonataTheme.pageHorizontalPadding
            : KonataAdaptiveTokens.horizontalInset;
        final top =
            (wide ? KonataTheme.pageHeaderTopSpacing : KonataAdaptiveTokens.safeGap) +
            KonataTopClearanceScope.of(context);
        final bottom = wide
            ? KonataTheme.pageHeaderBottomSpacing
            : KonataAdaptiveTokens.safeGap;
        final minHeight = KonataAdaptiveTokens.isAndroid
            ? KonataAdaptiveTokens.touchTarget
            : KonataTheme.pageHeaderHeight;

        Widget alignInRow(Widget child) => ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHeight),
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1,
            heightFactor: 1,
            child: child,
          ),
        );

        return Padding(
          padding: EdgeInsets.fromLTRB(horizontal, top, horizontal, bottom),
          child: searchContent != null
              ? alignInRow(searchContent!)
              : SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.start,
                    children: [
                      Wrap(
                        spacing: 12,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.start,
                        children: [
                          alignInRow(
                            Semantics(
                              header: true,
                              child: Text(
                                title,
                                style: KonataTheme.h1Style(p).copyWith(
                                  fontSize: KonataTypography.of(
                                    context,
                                    availableWidth: constraints.maxWidth,
                                  ).pageTitle,
                                ),
                              ),
                            ),
                          ),
                          if (badge != null) alignInRow(badge!),
                        ],
                      ),
                      if (actions.isNotEmpty)
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.start,
                          children: [
                            for (final action in actions) alignInRow(action),
                          ],
                        ),
                    ],
                  ),
                ),
        );
      },
    );
  }
}
