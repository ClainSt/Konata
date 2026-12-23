import 'package:material_ui/material_ui.dart';

import '../tokens/konata_palette.dart';
import '../tokens/konata_theme.dart';

/// 设置行和带图标列表行共享文本布局，授权和风险说明应随字号完整换行。
class SettingLabel extends StatelessWidget {
  const SettingLabel({super.key, required this.title, required this.subtitle, required this.titleStyle});

  final String title;
  final String? subtitle;
  final TextStyle titleStyle;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(title, style: titleStyle),
        if (subtitle case final text? when text.isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(
            text,
            style: TextStyle(color: context.palette.textSecondary, fontSize: KonataTheme.fontSizeBodyXs, height: 1.4),
          ),
        ],
      ],
    );
  }
}
