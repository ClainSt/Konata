import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/library_catalog_sync_slice.dart';
import '../data/playback_history_sync_slice.dart';
import '../data/prefs_sync_slice.dart';
import '../state/sync_backup_controller.dart';

/// 未识别的扩展沿用注册名称，仍可参与选择和计数。
({IconData icon, String name, String? description}) _presentation(SyncSliceInfo item) => switch (item.sliceId) {
  PrefsSyncSlice.id => (icon: Icons.tune_rounded, name: '偏好设置', description: '外观、播放和媒体库偏好'),
  PlaybackHistorySyncSlice.id => (icon: Icons.history_rounded, name: '播放记录', description: '视频和音乐的进度与完播状态'),
  LibraryCatalogSyncSlice.id => (icon: Icons.video_library_outlined, name: '媒体库', description: '作品、分集与标签，不含媒体文件'),
  'lyric_overrides_slice' => (icon: Icons.lyrics_outlined, name: '歌词修正', description: '手选歌词及单曲、专辑的时间偏移'),
  _ => (icon: Icons.extension_outlined, name: item.displayName, description: null),
};

/// 展示表单中已选择的同步内容，确认后才把弹窗内的选择返回表单。
class WebDavSyncItems extends StatelessWidget {
  const WebDavSyncItems({super.key, required this.slices, required this.selectedIds, required this.onChanged});

  final List<SyncSliceInfo> slices;
  final Set<String>? selectedIds;
  final ValueChanged<Set<String>>? onChanged;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final selected = [
      for (final item in slices)
        if (selectedIds?.contains(item.sliceId) ?? true) item,
    ];
    final summary = selected.map((item) => _presentation(item).name).join('、');
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.softFill,
        borderRadius: KonataTheme.borderRadiusCard,
        border: Border.all(color: p.hairline),
      ),
      child: KonataListTile(
        title: '同步项目',
        subtitle: selected.isEmpty ? '未选择同步项目' : summary,
        subtitleMaxLines: null,
        keyboardActivation: true,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        leading: const _ItemIcon(Icons.layers_outlined),
        estimatedTrailingWidth: 112,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _Count(selected.length, slices.length),
            const SizedBox(width: 4),
            Icon(Icons.chevron_right_rounded, size: 20, color: p.textSecondary),
          ],
        ),
        onTap: onChanged == null || slices.isEmpty
            ? null
            : () => _choose(context, selected.map((s) => s.sliceId).toSet()),
      ),
    );
  }

  Future<void> _choose(BuildContext context, Set<String> draft) async {
    if (ModalRoute.isCurrentOf(context) == false) return;
    final confirmed = await showKonataGlassDialog<Set<String>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) {
          final p = context.palette;
          return KonataGlassDialog(
            title: '同步项目',
            width: 504,
            inlineHeaderTrailing:
                MediaQuery.sizeOf(context).width >= 360 && MediaQuery.textScalerOf(context).scale(13) <= 16,
            headerTrailing: _Count(draft.length, slices.length),
            actions: [
              KonataPillButton.ghost(
                key: const Key('webdav_items_cancel'),
                label: '取消',
                onPressed: () => completeKonataDialog(dialogContext),
              ),
              KonataPillButton.primary(
                key: const Key('webdav_items_confirm'),
                label: '确定',
                onPressed: draft.isEmpty ? null : () => completeKonataDialog(dialogContext, Set<String>.of(draft)),
              ),
            ],
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: p.surface,
                borderRadius: KonataTheme.borderRadiusCard,
                border: Border.all(color: p.hairline),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final (index, item) in slices.indexed) ...[
                    if (index > 0) const KonataSettingsDivider(indent: 14),
                    _choice(
                      item,
                      draft.contains(item.sliceId),
                      (enabled) => update(() {
                        if (enabled) {
                          draft.add(item.sliceId);
                        } else {
                          draft.remove(item.sliceId);
                        }
                      }),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
    if (context.mounted && confirmed != null) onChanged?.call(confirmed);
  }

  Widget _choice(SyncSliceInfo item, bool selected, ValueChanged<bool> change) {
    final info = _presentation(item);
    return MergeSemantics(
      child: KonataListTile(
        title: item.displayName,
        subtitle: info.description,
        subtitleMaxLines: null,
        leading: _ItemIcon(info.icon, selected: selected),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        estimatedTrailingWidth: KonataAdaptiveTokens.touchTarget,
        trailing: KonataSwitch(key: Key('webdav_slice_${item.sliceId}'), value: selected, onChanged: change),
        onTap: () => change(!selected),
      ),
    );
  }
}

class _ItemIcon extends StatelessWidget {
  const _ItemIcon(this.icon, {this.selected = true});

  final IconData icon;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final color = selected ? p.accent : p.textSecondary;
    return Container(
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        color: color.withValues(alpha: selected ? 0.13 : 0.06),
      ),
      child: Icon(icon, size: 20, color: color),
    );
  }
}

class _Count extends StatelessWidget {
  const _Count(this.selected, this.total);

  final int selected;
  final int total;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final color = selected == 0 ? p.warning : p.accent;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(KonataTheme.radiusPill),
      ),
      child: Text(
        selected == 0 ? '至少选择一项' : '已选 $selected / $total',
        style: TextStyle(color: color, fontSize: KonataTheme.fontSizeBodyXs, fontWeight: FontWeight.w600),
      ),
    );
  }
}
