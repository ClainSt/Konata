import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart' show DiagnosticTextSanitizer;
import 'package:konata_design_system/konata_design_system.dart';

import '../state/source_scrape_controller.dart';
import '../state/sources_controller.dart';

/// 快速抽检与用户主动发起的全量路径核对共用结果窗口。
class SourceHealthDialog extends StatefulWidget {
  const SourceHealthDialog({
    super.key,
    required this.source,
    required this.initialProbe,
    required this.probe,
    required this.controller,
  });

  final MediaSource source;
  final SourceTestResult initialProbe;
  final Future<SourceTestResult> Function() probe;
  final SourceScrapeController controller;

  @override
  State<SourceHealthDialog> createState() => _SourceHealthDialogState();
}

class _SourceHealthDialogState extends State<SourceHealthDialog> {
  Completer<void>? _stop;
  bool get _running => _stop != null;
  int _checked = 0;
  int _total = 0;
  String? _error;
  SourceVideoReport? _report;
  bool _rechecking = false;
  late SourceTestResult? _probe = widget.initialProbe;
  bool _probing = false;

  Future<void> _repeatProbe() async {
    if (_running || _probing) return;
    setState(() => _probing = true);
    try {
      _probe = await widget.probe();
    } catch (error) {
      _probe = SourceTestResult(success: false, message: _describeError(error));
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _verify({Set<String>? onlyPaths}) async {
    if (_running || _probing) return;
    final stop = Completer<void>();
    setState(() {
      _stop = stop;
      // 清单与分段读取发生在不同时间。新一轮核对不能沿用上一次读取结果。
      _probe = null;
      _rechecking = onlyPaths != null;
      _error = null;
      _report = null;
      _checked = _total = 0;
    });
    final clock = Stopwatch()..start();
    try {
      final report = await widget.controller.verifyVideos(
        widget.source,
        onlyPaths: onlyPaths,
        cancel: stop.future,
        onProgress: (checked, total) {
          if (!mounted || stop.isCompleted || (checked > 0 && checked != total && clock.elapsedMilliseconds < 160)) {
            return;
          }
          clock.reset();
          setState(() {
            _checked = checked;
            _total = total;
          });
        },
      );
      if (mounted && !stop.isCompleted) _report = report;
    } catch (error) {
      if (!mounted || stop.isCompleted) return;
      _error = _describeError(error);
    } finally {
      if (mounted && !stop.isCompleted) setState(() => _stop = null);
    }
  }

  String _describeError(Object error) => switch (error) {
    SourceListingLoss() => error.toString(),
    StateError() => DiagnosticTextSanitizer.redactSecrets(error.message),
    _ => SourceAccessErrorClassifier.toChineseMessage(error, widget.source.kind),
  };

  void _cancel() {
    final stop = _stop;
    if (stop != null && !stop.isCompleted) stop.complete();
  }

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  void _close() {
    _cancel();
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final report = _report;
    final issues = report?.issues.entries.toList(growable: false) ?? const [];
    return KonataGlassDialog(
      title: '健康检测 · ${widget.source.label}',
      width: 620,
      onClose: _close,
      actions: [
        KonataPillButton.secondary(label: _running ? '取消核对' : '关闭', compact: true, onPressed: _close),
        if (!_running)
          KonataPillButton.primary(
            label: report == null ? '核对全部视频' : '重新核对',
            compact: true,
            onPressed: _probing ? null : () => _verify(),
          ),
      ],
      child: ListView.builder(
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        itemCount: 1 + issues.length,
        itemBuilder: (context, index) {
          if (index > 0) {
            final item = issues[index - 1];
            final reason = switch (item.value) {
              SourceVideoIssue.notListed => '原路径未返回',
              SourceVideoIssue.unlistedReadable => '目录未列出，原路径仍可读取',
              SourceVideoIssue.pathUnavailable => '媒体源暂时找不到原文件，已保留记录',
              SourceVideoIssue.readUnconfirmed => '目录未列出，暂时无法确认能否读取',
              SourceVideoIssue.newFilesInFolder => '原路径未返回，同目录有新视频',
              SourceVideoIssue.sizeChanged => '文件大小变化',
              SourceVideoIssue.directoryUnavailable => '目录不可用或清单不稳定',
            };
            return Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(reason, style: TextStyle(color: p.accent)),
                  const SizedBox(height: 4),
                  Text(
                    item.key,
                    style: TextStyle(color: p.textSecondary, fontSize: KonataTheme.fontSizeBodySm),
                  ),
                ],
              ),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_probing) ...[
                const Text('正在抽检视频读取…'),
                const SizedBox(height: 8),
              ] else if (_probe case final probe?) ...[
                Text('快速抽检 · ${probe.message}', style: TextStyle(color: probe.success ? p.textPrimary : p.danger)),
                const SizedBox(height: 12),
              ],
              if (_running) ...[
                Text(_total == 0 ? '正在读取媒体库…' : '已核对 $_checked / $_total 个目录'),
                const SizedBox(height: 8),
                LinearProgressIndicator(value: _total == 0 ? null : _checked / _total),
              ] else if (_error != null)
                Text('核对未完成 · $_error', style: TextStyle(color: p.danger))
              else if (report != null) ...[
                Text(
                  _rechecking
                      ? '已复查 ${report.total} 条视频 · ${issues.isEmpty ? '未发现差异' : '仍有 ${issues.length} 条差异'}'
                      : '已核对 ${report.total} 条视频 · ${issues.length} 条差异',
                ),
                if (report.verifiedCopies > 0) Text('其中 ${report.verifiedCopies} 条原路径未返回，已核对同集副本。'),
                if (report.pathOnly > 0) Text('其中 ${report.pathOnly} 条缺少文件大小，仅核对了路径。'),
                if (_probe == null && !_probing) Text('清单核对完成，可另行抽检视频首尾读取。', style: TextStyle(color: p.textSecondary)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (issues.isNotEmpty)
                      KonataPillButton.secondary(
                        label: '仅复查 ${issues.length} 条差异',
                        compact: true,
                        onPressed: _probing ? null : () => _verify(onlyPaths: report.issues.keys.toSet()),
                      ),
                    KonataPillButton.secondary(label: '重新抽检', compact: true, onPressed: _probing ? null : _repeatProbe),
                  ],
                ),
                if (report.issues.containsValue(SourceVideoIssue.newFilesInFolder))
                  const Text('如果更换过压制组，可重新扫描对应目录，按季集核对新旧版本。'),
              ],
              if (!_running && report == null && _error == null)
                const Text('全量核对会逐目录检查已入库视频的路径和大小。远程媒体库可能需要几分钟，可随时取消。'),
              const SizedBox(height: 8),
              Text('只读检查，不修改媒体库和观看进度。', style: TextStyle(color: p.textSecondary)),
            ],
          );
        },
      ),
    );
  }
}
