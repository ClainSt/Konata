part of 'settings_backup_sync_panel.dart';

class _RestorePreviewDialog extends StatefulWidget {
  const _RestorePreviewDialog({required this.controller, required this.initialData});

  final SyncBackupController controller;
  final PickedBackupArchiveData initialData;

  @override
  State<_RestorePreviewDialog> createState() => _RestorePreviewDialogState();
}

class _RestorePreviewDialogState extends State<_RestorePreviewDialog> {
  late PickedBackupArchiveData _data = widget.initialData;
  late final Set<String> _selectedIds = <String>{
    for (final item in widget.initialData.report.slicePreviews)
      if (item.remoteAvailable) item.sliceId,
  };
  bool _recalculating = false;
  bool _applying = false;

  Future<void> _switchMode(KonataRestoreMode nextMode) async {
    if (_data.mode == nextMode || _recalculating || _applying) return;
    if (widget.controller.state.isBusy) {
      showKonataToast(context, '正在同步，请稍后再切换恢复模式', isError: true);
      return;
    }
    setState(() => _recalculating = true);
    try {
      final updated = await widget.controller.previewBackupBytes(_data.bytes, fileName: _data.fileName, mode: nextMode);
      if (!mounted) return;
      setState(() => _data = updated);
    } catch (_) {
      if (mounted) showKonataToast(context, '备份预览计算失败，请重试', isError: true);
    } finally {
      if (mounted) {
        setState(() => _recalculating = false);
      }
    }
  }

  Future<void> _applyRestore() async {
    if (_selectedIds.isEmpty || _applying || _recalculating) return;
    if (widget.controller.state.isBusy) {
      showKonataToast(context, '正在同步，请稍后再恢复', isError: true);
      return;
    }
    setState(() => _applying = true);
    try {
      final outcome = await widget.controller.restoreBackupBytes(
        _data.bytes,
        selectedSliceIds: _selectedIds,
        mode: _data.mode,
      );
      if (!mounted) return;
      showKonataToast(context, '备份恢复完成，${outcome.toSummaryMessage()}');
      completeKonataDialog(context);
    } catch (_) {
      if (!mounted) return;
      setState(() => _applying = false);
      showKonataToast(context, widget.controller.state.lastErrorMessage ?? '恢复失败', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final report = _data.report;
    final chosen = report.slicePreviews.where((p) => p.remoteAvailable && _selectedIds.contains(p.sliceId));
    final inserts = chosen.fold<int>(0, (n, p) => n + p.insertCount);
    final updates = chosen.fold<int>(0, (n, p) => n + p.updateCount);
    final deletes = chosen.fold<int>(0, (n, p) => n + p.deleteCount);
    final maxDialogHeight = math.min(560.0, math.max(260.0, MediaQuery.sizeOf(context).height - 40));

    return KonataGlassDialog(
      title: '恢复备份',
      width: 560,
      maxHeight: maxDialogHeight,
      actions: <Widget>[
        KonataPillButton.ghost(
          key: const Key('restore_preview_cancel_button'),
          label: '取消',
          onPressed: _applying ? null : () => Navigator.of(context).pop(),
        ),
        KonataPillButton.primary(
          key: const Key('restore_preview_confirm_button'),
          label: _applying ? '正在应用...' : '确认恢复',
          onPressed: (_selectedIds.isEmpty || _applying || _recalculating) ? null : _applyRestore,
        ),
      ],
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              '文件：${_data.fileName}\n'
              '来源设备：${report.deviceName}（${report.platform} · 应用 ${report.appVersion}）',
              style: TextStyle(fontSize: 12.5, height: 1.45, color: palette.textSecondary),
            ),
            const SizedBox(height: 12),
            if (_data.mode == KonataRestoreMode.overwrite)
              Text(
                '覆盖还原会移除所选目录、观看进度和可同步偏好中备份未包含的记录。媒体文件保留，扩展项目按各自规则恢复。',
                style: TextStyle(color: palette.textPrimary, fontWeight: FontWeight.w600),
              ),
            if (report.legacyFormatVersion != null)
              Text(
                report.legacyFormatVersion == 2
                    ? '旧版 v2 备份已通过迁移预检，须一次性智能合并全部项目。原备份文件不变。旧播放偏好仅恢复可对应的设置；本机设备、外部接力端口、着色器路径、授权和已无对应项的设置不导入。'
                    : '旧版 v1 备份已通过迁移预检，仅支持智能合并。原备份文件不变。旧播放偏好仅恢复可对应的设置；本机设备、外部接力端口、着色器路径、授权和已无对应项的设置不导入。',
                style: TextStyle(fontSize: 12.5, color: palette.textSecondary),
              )
            else
              IgnorePointer(
                ignoring: _applying || _recalculating,
                child: Opacity(
                  opacity: _applying || _recalculating ? 0.5 : 1,
                  child: KonataSegmentedCapsule<KonataRestoreMode>(
                    key: const Key('restore_mode_segmented'),
                    expand: true,
                    compact: true,
                    selected: _data.mode,
                    options: const <KonataSegmentOption<KonataRestoreMode>>[
                      KonataSegmentOption<KonataRestoreMode>(value: KonataRestoreMode.smartMerge, label: '智能合并'),
                      KonataSegmentOption<KonataRestoreMode>(value: KonataRestoreMode.overwrite, label: '覆盖还原'),
                    ],
                    onChanged: _switchMode,
                  ),
                ),
              ),
            const SizedBox(height: 12),
            Text(
              _recalculating ? '正在计算预计变更…' : '预计累计变更：新增 $inserts 项 · 更新 $updates 项 · 删除 $deletes 项',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: palette.textPrimary),
            ),
            const SizedBox(height: 10),
            for (final preview in report.slicePreviews) ...<Widget>[
              _PreviewSliceRow(
                preview: preview,
                selected: _selectedIds.contains(preview.sliceId),
                onChanged: (!preview.remoteAvailable || _applying || report.legacyFormatVersion == 2)
                    ? null
                    : (checked) {
                        setState(() {
                          if (checked) {
                            _selectedIds.add(preview.sliceId);
                          } else {
                            _selectedIds.remove(preview.sliceId);
                          }
                        });
                      },
                palette: palette,
              ),
              const SizedBox(height: 8),
            ],
            if (report.unrecognizedSliceIds.isNotEmpty) ...<Widget>[
              Text(
                '注：以下外部切片未在当前模块中注册，将自动跳过：${report.unrecognizedSliceIds.join('、')}',
                style: TextStyle(fontSize: 11.5, color: palette.textMuted),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PreviewSliceRow extends StatelessWidget {
  const _PreviewSliceRow({
    required this.preview,
    required this.selected,
    required this.onChanged,
    required this.palette,
  });

  final KonataSlicePreview preview;
  final bool selected;
  final ValueChanged<bool>? onChanged;
  final KonataPalette palette;

  @override
  Widget build(BuildContext context) {
    final summary = preview.remoteAvailable
        ? '新增 ${preview.insertCount} · 更新 ${preview.updateCount} · 删除 ${preview.deleteCount} · 跳过 ${preview.skippedCount}'
        : '备份中未包含此项';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: palette.softFill,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.hairline),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  preview.displayName,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: preview.remoteAvailable ? palette.textPrimary : palette.textMuted,
                  ),
                ),
                const SizedBox(height: 2),
                Text(summary, style: TextStyle(fontSize: 12, color: palette.textSecondary)),
              ],
            ),
          ),
          const SizedBox(width: 12),
          KonataSwitch(
            key: Key('preview_slice_${preview.sliceId}'),
            value: preview.remoteAvailable && selected,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class _SectionTitleRow extends StatelessWidget {
  const _SectionTitleRow({required this.icon, required this.title, this.subtitle = '', required this.palette});

  final IconData icon;
  final String title;
  final String subtitle;
  final KonataPalette palette;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: palette.accent.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(10),
          ),
          alignment: Alignment.center,
          child: Icon(icon, size: 20, color: palette.accent),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                title,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: palette.textPrimary),
              ),
              if (subtitle.isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(subtitle, style: TextStyle(fontSize: 12.5, color: palette.textSecondary)),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingsSwitchRow extends StatelessWidget {
  const _SettingsSwitchRow({
    required this.switchKey,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    required this.palette,
  });

  final Key switchKey;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final KonataPalette palette;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                title,
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: palette.textPrimary),
              ),
              if (subtitle.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(subtitle, style: TextStyle(fontSize: 12, color: palette.textSecondary)),
              ],
            ],
          ),
        ),
        const SizedBox(width: 12),
        KonataSwitch(key: switchKey, value: value, onChanged: onChanged),
      ],
    );
  }
}

class _StatusInfoPill extends StatelessWidget {
  const _StatusInfoPill({required this.icon, required this.label, required this.palette, this.accentColor});

  final IconData icon;
  final String label;
  final KonataPalette palette;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final tint = accentColor ?? palette.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: (accentColor ?? palette.hairline).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: (accentColor ?? palette.hairline).withValues(alpha: 0.42)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: 16, color: tint),
          const SizedBox(width: 8),
          Expanded(
            child: Text(label, style: TextStyle(fontSize: 12.5, color: palette.textPrimary)),
          ),
        ],
      ),
    );
  }
}
