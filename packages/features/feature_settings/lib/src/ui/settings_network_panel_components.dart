part of 'settings_network_panel.dart';

/// 依据卡片净宽安排标题及帮助、恢复按钮，空间不足时自然换行。
class _NetworkCardHeader extends StatelessWidget {
  const _NetworkCardHeader({required this.title, required this.action});

  final String title;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final type = KonataTypography.of(context, availableWidth: constraints.maxWidth);
        return SizedBox(
          width: constraints.maxWidth,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              Text(
                title,
                style: KonataTheme.textStyle(
                  color: context.palette.textPrimary,
                  fontSize: type.dialogTitle,
                  weight: 700,
                ),
              ),
              action,
            ],
          ),
        );
      },
    );
  }
}

class _EndpointBackupField extends StatelessWidget {
  const _EndpointBackupField({
    required this.title,
    required this.officialSubtitle,
    required this.controller,
    required this.hintText,
    required this.buttonKey,
    required this.testButtonLabel,
    required this.testing,
    required this.report,
    required this.onChanged,
    required this.onSubmitted,
    required this.onTest,
  });

  final String title;
  final String officialSubtitle;
  final TextEditingController controller;
  final String hintText;
  final Key buttonKey;
  final String testButtonLabel;
  final bool testing;
  final ConnectivityReport? report;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmitted;
  final VoidCallback onTest;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            color: p.textPrimary,
            fontSize: KonataTypography.of(context).body,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          officialSubtitle,
          style: TextStyle(color: p.textMuted, fontSize: KonataTypography.of(context).caption),
        ),
        const SizedBox(height: 8),
        KonataSoftTextField(
          controller: controller,
          dense: true,
          hintText: hintText,
          onChanged: onChanged,
          onSubmitted: onSubmitted,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 12,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            KonataPillButton.secondary(
              key: buttonKey,
              label: testButtonLabel,
              icon: Icons.network_check_rounded,
              compact: true,
              onPressed: testing ? null : onTest,
            ),
            if (report != null)
              Text(
                report!.displayText,
                style: TextStyle(
                  color: report!.reachable ? (report!.usedBackup ? p.warning : p.success) : p.danger,
                  fontSize: KonataTypography.of(context).caption,
                ),
              ),
          ],
        ),
      ],
    );
  }
}
