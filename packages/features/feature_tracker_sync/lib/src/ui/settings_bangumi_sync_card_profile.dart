part of 'settings_bangumi_sync_card.dart';

class _HeaderRow extends StatelessWidget {
  const _HeaderRow({
    required this.hasToken,
    required this.oauthAvailable,
    required this.hasPendingOAuth,
    required this.authInvalid,
    required this.pendingTotal,
    required this.tokens,
  });

  final bool hasToken;
  final bool oauthAvailable;
  final bool hasPendingOAuth;
  final bool authInvalid;
  final int pendingTotal;
  final KonataPalette tokens;

  @override
  Widget build(BuildContext context) {
    final accentPink = tokens.isDark ? KonataTheme.bangumiPink : KonataTheme.bangumiPinkLightTheme;
    final String badgeText;
    final Color badgeColor;
    if (authInvalid) {
      badgeText = '鉴权失效需重绑';
      badgeColor = tokens.danger;
    } else if (hasToken) {
      badgeText = pendingTotal > 0 ? '已绑定 · 待推 $pendingTotal' : '已连接官方 API';
      badgeColor = tokens.accent;
    } else {
      badgeText = hasPendingOAuth ? '待验证' : (oauthAvailable ? '未登录' : '未绑定 PAT');
      badgeColor = tokens.textSecondary;
    }

    return Row(
      children: [
        SizedBox(
          key: const ValueKey('bangumi_sync_wordmark'),
          width: 38,
          height: 38,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: accentPink.withValues(alpha: 0.14),
              borderRadius: KonataTheme.borderRadiusControl,
              border: Border.all(color: accentPink.withValues(alpha: 0.35)),
            ),
            child: Center(
              child: Text(
                'bgm',
                style: TextStyle(
                  color: accentPink,
                  fontSize: KonataTheme.fontSizeBadge,
                  fontWeight: FontWeight.w800,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            'Bangumi 番组计划同步',
            style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: tokens.textPrimary),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: badgeColor.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            badgeText,
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: badgeColor),
          ),
        ),
      ],
    );
  }
}

class _BannerBox extends StatelessWidget {
  const _BannerBox({required this.message, required this.accentColor, required this.tokens});

  final String message;
  final Color accentColor;
  final KonataPalette tokens;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: accentColor.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accentColor.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 18, color: accentColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message, style: TextStyle(fontSize: 12.5, color: tokens.textPrimary, height: 1.4)),
          ),
        ],
      ),
    );
  }
}

class _ProfileBanner extends StatelessWidget {
  const _ProfileBanner({required this.profile, required this.lastSyncMs, required this.progress, required this.tokens});

  final BangumiUserProfile profile;
  final int? lastSyncMs;
  final BangumiSyncProgress? progress;
  final KonataPalette tokens;

  @override
  Widget build(BuildContext context) {
    final current = progress;
    final lastText = current != null
        ? (current.total == null
              ? '正在准备同步…'
              : '${current.selectedOnly ? "所选作品" : "全库"}同步中  ${current.processed} / ${current.total} 部')
        : lastSyncMs == null
        ? '尚未执行全库同步'
        : '上次全库同步：${_formatTimestamp(lastSyncMs!)}';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: tokens.softFill,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tokens.hairline),
      ),
      child: Row(
        children: [
          Icon(Icons.person_outline_rounded, size: 18, color: tokens.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${profile.nickname} (@${profile.username})',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: tokens.textPrimary),
                ),
                Text(lastText, style: TextStyle(fontSize: 11.5, color: tokens.textSecondary)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _formatTimestamp(int utcMs) {
    final local = DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal();
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '${local.year}-$m-$d $hh:$mm';
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.tokens,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final KonataPalette tokens;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: tokens.textPrimary),
              ),
              const SizedBox(height: 2),
              Text(subtitle, style: TextStyle(fontSize: 12, color: tokens.textSecondary)),
            ],
          ),
        ),
        const SizedBox(width: 12),
        KonataSwitch(value: value, onChanged: onChanged),
      ],
    );
  }
}

/// 与协调器共享进度，离开设置页再返回也能看到正在执行的任务。
class _SyncSummary extends StatefulWidget {
  const _SyncSummary({required this.progress, required this.report, required this.tokens});
  final BangumiSyncProgress? progress;
  final BangumiLibrarySyncReport? report;
  final KonataPalette tokens;
  @override
  State<_SyncSummary> createState() => _SyncSummaryState();
}

class _SyncSummaryState extends State<_SyncSummary> {
  bool expanded = false;
  @override
  Widget build(BuildContext context) {
    final progress = widget.progress;
    final report = widget.report;
    final tokens = widget.tokens;
    final total = progress?.total;
    final done = progress?.processed ?? 0;
    final synced = progress?.synced ?? report?.syncedWorks ?? 0;
    final skipped = progress?.skipped ?? report?.skippedWorks ?? 0;
    final noProgress = progress?.noProgressCount ?? report?.noProgressCount ?? 0;
    final failed = progress?.failed ?? report?.failedWorks ?? 0;
    final errors = report?.errorMessages ?? const <String>[];
    final ratio = total == null
        ? null
        : total == 0
        ? 1.0
        : done / total;
    final heading = progress != null
        ? total == null
              ? '正在准备同步…'
              : '已处理 $done / $total 部  ·  ${(ratio! * 100).floor()}%'
        : report!.authInvalid
        ? '同步已暂停'
        : errors.isNotEmpty
        ? (synced == 0 ? '同步失败' : '部分同步失败')
        : report.selectedOnly
        ? '所选作品同步完成'
        : '全库同步完成';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: tokens.softFill, borderRadius: BorderRadius.circular(12)),
      child: DefaultTextStyle(
        style: TextStyle(fontSize: 12.5, height: 1.5, color: tokens.textSecondary),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              heading,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: failed > 0 || errors.isNotEmpty ? tokens.danger : tokens.textPrimary,
              ),
            ),
            if (progress != null) ...[
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: ratio,
                  minHeight: 5,
                  color: tokens.accent,
                  backgroundColor: tokens.hairline,
                ),
              ),
              const SizedBox(height: 8),
              if (progress.active.isNotEmpty)
                Text('正在同步  ${progress.active.join("、")}', maxLines: 2, overflow: TextOverflow.ellipsis),
            ],
            if (total != null || report != null) ...[
              Text('成功 $synced 部  ·  跳过 $skipped 部  ·  失败 $failed 部'),
              if (noProgress > 0) Text('其中 $noProgress 部未收藏且无本地完播，已省去分集查询'),
              Text(
                '推送 ${progress?.pushed ?? report!.pushedEpisodes} 集  ·  回写 ${progress?.pulled ?? report!.pulledEpisodes} 集',
              ),
            ],
            if (report != null)
              Text(
                '更新收藏 ${report.updatedCollections} 部  ·  用时 ${(report.duration.inMilliseconds / 1000).toStringAsFixed(1)} 秒',
              ),
            if (report != null && report.collectionDuration != null) ...[
              Text(
                '收藏清单 ${report.collectionPages} 页  ·  用时 ${(report.collectionDuration!.inMilliseconds / 1000).toStringAsFixed(1)} 秒',
              ),
              if (report.unresolvedSubjects > 0) Text('清单未覆盖 ${report.unresolvedSubjects} 个条目，按作品核对进度。'),
            ],
            if (report != null && report.skipCounts.isNotEmpty)
              Text(report.skipCounts.entries.map((e) => '${e.key} ${e.value} 部').join('  ·  ')),
            if (errors.isNotEmpty) ...[
              const SizedBox(height: 6),
              for (final error in errors.take(expanded ? errors.length : 1))
                Text(error, style: TextStyle(color: tokens.danger)),
              if (errors.length > 1) ...[
                const SizedBox(height: 8),
                KonataPillButton.ghost(
                  label: expanded ? '收起失败明细' : '查看全部 ${errors.length} 条失败明细',
                  compact: true,
                  onPressed: () => setState(() => expanded = !expanded),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
