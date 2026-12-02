import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../shell/konata_bottom_clearance_scope.dart';
import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';
import '../tokens/konata_typography.dart';

/// 一级页面空态共享图标、标题、说明与操作区；短视口可滚动。
class KonataPageEmptyState extends StatelessWidget {
  /// 创建空态。
  const KonataPageEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.description,
    this.actions = const [],
  });

  /// 空态图标。
  final IconData icon;

  /// 空态标题。
  final String title;

  /// 原因与下一步说明。
  final String description;

  /// 可选恢复或引导操作。
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final bottom = 28 + KonataBottomClearanceScope.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        // 按可见空间定位提示锚点，不让按钮数和说明行数改变标题高度。
        final top = constraints.hasBoundedHeight
            ? math.max(16.0, (constraints.maxHeight - bottom - 220) / 2)
            : 24.0;
        final content = Padding(
          padding: EdgeInsets.fromLTRB(24, top, 24, bottom),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 52, color: p.textMuted),
                  const SizedBox(height: 14),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: KonataTheme.cardTitleStyle(
                      p,
                      fontSize: KonataTypography.of(context).categoryTitle,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    description,
                    textAlign: TextAlign.center,
                    style: KonataTheme.captionStyle(
                      p,
                      fontSize: KonataTypography.of(context).bodySmall,
                    ),
                  ),
                  if (actions.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      alignment: WrapAlignment.center,
                      children: actions,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
        // 已处于外层滚动容器时不创建第二层滚动。
        return constraints.hasBoundedHeight
            ? SingleChildScrollView(child: content)
            : content;
      },
    );
  }
}
