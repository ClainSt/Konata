import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../state/scrape_task_phase.dart';
import 'scan_progress_tabs.dart';

/// 媒体源页面顶部的后台扫描与刮削实时进度条横幅。
class ScrapeProgressBanner extends StatelessWidget {
  /// 创建扫描进度横幅。
  const ScrapeProgressBanner({
    super.key,
    required this.phase,
    required this.onInspectDetail,
    required this.onCancelScan,
    required this.onDismissTerminal,
  });

  /// 当前扫库状态机阶段快照。
  final ScrapeTaskPhase phase;

  /// 点击「查看详情」打开实时进度弹窗的回调。
  final VoidCallback onInspectDetail;

  /// 点击「取消」触发安全中断的回调。
  final VoidCallback onCancelScan;

  /// 终态下点击关闭横幅的回调。
  final VoidCallback onDismissTerminal;

  @override
  Widget build(BuildContext context) {
    if (phase is ScrapeIdlePhase) {
      return const SizedBox.shrink();
    }

    final p = context.palette;
    final isFailed = phase is ScrapeFailedPhase;
    final actions = <Widget>[
      if (phase.isActive)
        KonataPillButton.ghost(
          label: phase.cancelRequested ? '正在取消' : '取消',
          compact: true,
          onPressed: phase.cancelRequested ? null : onCancelScan,
        ),
      KonataPillButton.secondary(
        label: '查看详情',
        icon: Icons.open_in_new_rounded,
        compact: true,
        onPressed: onInspectDetail,
      ),
      if (!phase.isActive) _BannerDismissButton(onPressed: onDismissTerminal),
    ];
    final stats = <Widget>[
      if (phase is ScrapeScanningPhase) ...[
        ScanProgressStatChip(label: '目录 ${phase.scannedDirectories}'),
        ScanProgressStatChip(label: '视频 ${phase.totalVideos}'),
      ],
      if (phase.totalWorks > 0 || !phase.isActive)
        ScanProgressStatChip(
          label: '作品 ${phase.processedWorks}/${phase.totalWorks}',
        ),
      if (phase is ScrapeRunningPhase || !phase.isActive) ...[
        if (phase.performance != null && phase.processedWorks > 0)
          ScanProgressStatChip(
            label: phase.performance!.speedLabel(
              phase.processedWorks,
              phase.isActive ? phase.totalWorks : phase.processedWorks,
            ),
          ),
        ScanProgressStatChip(label: '已匹配 ${phase.matchedWorks}'),
        ScanProgressStatChip(
          label: '待复核 ${phase.reviewWorks}',
          badge: phase.reviewWorks > 0 ? p.warningBadge : null,
        ),
        ScanProgressStatChip(label: '未识别 ${phase.unmatchedWorks}'),
      ],
    ];

    return KonataSurfaceCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!phase.isActive)
            _buildTerminalHeader(context, p, actions, isFailed: isFailed)
          else
            AdaptiveResponsiveRow(
              minLeadingWidth: 200,
              estimatedTrailingWidth: 250,
              leading: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildLeadingIndicator(p, isFailed: isFailed),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (phase.sourceLabel.isNotEmpty)
                          Text(
                            phase.sourceLabel,
                            key: const ValueKey('scan_result_source'),
                            style: TextStyle(
                              color: p.textSecondary,
                              fontSize: KonataTypography.of(context).caption,
                            ),
                          ),
                        Text(
                          phase.statusLabel,
                          key: const ValueKey('scan_result_status'),
                          style: TextStyle(
                            color: isFailed ? p.danger : p.textPrimary,
                            fontSize: KonataTypography.of(context).body,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (phase.isActive && phase.currentItemName.isNotEmpty)
                          Text(
                            phase.currentItemName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: p.textSecondary,
                              fontSize: KonataTypography.of(context).caption,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              trailing: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: actions,
              ),
            ),
          if (phase.isActive) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: KonataTheme.borderRadiusPill,
              child: LinearProgressIndicator(
                value:
                    phase.stage == ScrapeTaskStage.running &&
                        phase.totalWorks > 0
                    ? phase.progressRatio
                    : null,
                minHeight: 3,
                backgroundColor: p.progressTrack,
                valueColor: AlwaysStoppedAnimation<Color>(p.progressFill),
              ),
            ),
          ],
          if (stats.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              key: const ValueKey('scan_result_counts'),
              spacing: 6,
              runSpacing: 4,
              children: stats,
            ),
          ],
          if (phase.errorMessage?.trim().isNotEmpty == true) ...[
            const SizedBox(height: 6),
            Text(
              NetworkErrorSanitizer.toUserMessage(phase.errorMessage!),
              style: TextStyle(
                color: isFailed ? p.danger : p.textSecondary,
                fontSize: KonataTypography.of(context).caption,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTerminalHeader(
    BuildContext context,
    KonataPalette p,
    List<Widget> actions, {
    required bool isFailed,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (phase.sourceLabel.isNotEmpty) ...[
          Text(
            phase.sourceLabel,
            key: const ValueKey('scan_result_source'),
            style: TextStyle(
              color: p.textSecondary,
              fontSize: KonataTypography.of(context).caption,
            ),
          ),
          const SizedBox(height: 6),
        ],
        SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 6,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _buildLeadingIndicator(p, isFailed: isFailed),
                  Text(
                    phase.statusLabel,
                    key: const ValueKey('scan_result_status'),
                    style: TextStyle(
                      color: isFailed ? p.danger : p.textPrimary,
                      fontSize: KonataTypography.of(context).body,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: actions,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLeadingIndicator(KonataPalette p, {required bool isFailed}) {
    if (phase.isActive) {
      return SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          valueColor: AlwaysStoppedAnimation<Color>(p.progressFill),
        ),
      );
    }
    return Icon(
      switch (phase.stage) {
        ScrapeTaskStage.completed => Icons.check_circle_outline_rounded,
        ScrapeTaskStage.cancelled => Icons.pause_circle_outline_rounded,
        ScrapeTaskStage.failed => Icons.error_outline_rounded,
        _ => Icons.radar_rounded,
      },
      size: 18,
      color: switch (phase.stage) {
        ScrapeTaskStage.completed => p.success,
        ScrapeTaskStage.cancelled => p.warning,
        ScrapeTaskStage.failed => p.danger,
        _ => isFailed ? p.danger : p.accent,
      },
    );
  }
}

class _BannerDismissButton extends StatefulWidget {
  const _BannerDismissButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  State<_BannerDismissButton> createState() => _BannerDismissButtonState();
}

class _BannerDismissButtonState extends State<_BannerDismissButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final visual = AnimatedContainer(
      duration: KonataTheme.motionFast,
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: _hovered ? p.surfaceHover : p.softFill,
        shape: BoxShape.circle,
        border: Border.all(
          color: _hovered ? p.hoverBorder : p.hairline,
          width: 1,
        ),
      ),
      child: Icon(
        Icons.close_rounded,
        size: 16,
        color: _hovered ? p.textPrimary : p.textSecondary,
      ),
    );

    final button = KonataAdaptiveTokens.isAndroid
        ? ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: KonataAdaptiveTokens.touchTarget,
              minHeight: KonataAdaptiveTokens.touchTarget,
            ),
            child: Center(widthFactor: 1, heightFactor: 1, child: visual),
          )
        : visual;

    return KonataTooltip(
      message: '关闭提示',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          child: button,
        ),
      ),
    );
  }
}
