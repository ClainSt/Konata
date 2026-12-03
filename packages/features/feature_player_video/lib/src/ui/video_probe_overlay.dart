import 'dart:async';
import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

/// 同一可见统计实例向顶栏报告无法容纳48dp触控入口的状态。
typedef VideoProbeTopActionChanged =
    void Function(Object owner, Future<void> Function(FocusNode)? openAll);

/// 直接叠于视频画面的透明详细信息浮层，全部指标来自播放器遥测。
class VideoProbeOverlay extends StatelessWidget {
  const VideoProbeOverlay({
    super.key,
    required this.stats,
    required this.detailsFocusNode,
    required this.onDetailsFocusUnavailable,
    required this.onTopActionChanged,
    this.renderBackend = '',
    this.adapterName = '',
    this.positionSeconds = 0,
    this.durationSeconds = 0,
    this.hwdecForcedReason,
  });

  final PlaybackProbeStats stats;
  final FocusNode detailsFocusNode;
  final VoidCallback onDetailsFocusUnavailable;
  final VideoProbeTopActionChanged onTopActionChanged;
  final String renderBackend;
  final String adapterName;
  final double positionSeconds;
  final double durationSeconds;
  final String? hwdecForcedReason;

  static String _fields(Iterable<String> fields) {
    final values = fields.where((value) => value.trim().isNotEmpty).toList();
    return values.isEmpty ? '—' : values.join(' · ');
  }

  static String _number(num? value, {int precision = 1, String unit = ''}) =>
      value == null ? '—' : '${value.toStringAsFixed(precision)}$unit';

  static String _resolution(int? width, int? height) =>
      width == null || height == null ? '—' : '$width×$height';

  @override
  Widget build(BuildContext context) {
    final s = stats;
    final backend = renderBackend.trim().isNotEmpty ? renderBackend : s.gpuApi;
    final sections = <({String title, List<(String, String)> rows})>[
      (
        title: 'File / System',
        rows: [
          ('引擎', _fields([s.mpvVersion, s.ffmpegVersion])),
          (
            '硬解与输出',
            _fields([s.voBackend, s.hwdecCurrent, s.hwdecInterop, s.gpuApi]),
          ),
          if (hwdecForcedReason?.trim().isNotEmpty == true)
            ('解码策略', hwdecForcedReason!),
          (
            '封装与编码',
            _fields([
              s.containerFormat,
              s.videoCodec.toUpperCase(),
              s.videoProfile,
              PlaybackFormatters.formatVideoBitDepthLabel(
                s.videoHwPixelFormat.isNotEmpty
                    ? s.videoHwPixelFormat
                    : s.videoPixelFormat,
              ),
            ]),
          ),
        ],
      ),
      (
        title: 'Video',
        rows: [
          (
            '分辨率',
            '${_resolution(s.videoWidth, s.videoHeight)} → ${_resolution(s.targetWidth ?? s.displayWidth, s.targetHeight ?? s.displayHeight)} · ${PlaybackFormatters.formatBitrate(s.videoBitrateBps)}',
          ),
          (
            '像素格式',
            _fields([
              s.videoPixelFormat,
              if (s.videoHwPixelFormat.isNotEmpty) 'HW ${s.videoHwPixelFormat}',
            ]),
          ),
          (
            '帧率',
            '源 ${_number(s.containerFps, precision: 3)} · 滤镜 ${_number(s.estimatedVfFps, precision: 2)} · 屏 ${_number(s.displayFps, precision: 2)}',
          ),
          (
            '同步与丢帧',
            '${_number(s.avSyncMs, precision: 2, unit: " ms")} · 解码 ${s.droppedFramesDecoder ?? "—"} / VO ${s.droppedFramesVo ?? "—"} / 延迟 ${s.delayedFrames ?? "—"} / 错拍 ${s.mistimedFrames ?? "—"}',
          ),
          (
            '色彩管线',
            _fields([
              s.colorPrimaries,
              s.colorGamma,
              s.colorMatrix,
              s.colorRange,
              s.colorLevels,
            ]),
          ),
          (
            '动态范围',
            _fields([
              if (s.hdrPeakNits != null)
                _number(s.hdrPeakNits, precision: 0, unit: ' nits'),
              if (s.sigPeak != null) 'sig ${_number(s.sigPeak, precision: 2)}',
              s.toneMapping,
            ]),
          ),
          (
            '缩放与抖动',
            _fields([
              s.scaleFilter,
              s.cscaleFilter,
              s.dscaleFilter,
              if (s.debandEnabled) '去色带',
              if (s.ditherDepth.isNotEmpty) 'Dither ${s.ditherDepth}',
            ]),
          ),
          (
            '着色器链',
            s.activeShaderNames.isEmpty ? '无' : s.activeShaderNames.join(', '),
          ),
        ],
      ),
      (
        title: 'Audio',
        rows: [
          (
            '音频规格',
            _fields([
              PlaybackFormatters.formatAudioSpecSummary(
                codec: s.audioCodec,
                sampleRateHz: s.audioSampleRateHz,
                channelCount: s.audioChannelCount,
                channelLayout: s.audioChannelLayout,
                audioFormat: s.audioFormat,
              ),
              PlaybackFormatters.formatBitrate(s.audioBitrateBps),
            ]),
          ),
          (
            '音频输出',
            _fields([
              s.audioOutBackend,
              if (s.audioOutBackend.isNotEmpty) s.audioExclusive ? '独占' : '共享',
            ]),
          ),
        ],
      ),
      (
        title: 'Cache / Sync',
        rows: [
          (
            '缓存',
            _fields([
              _number(s.demuxerCacheSeconds, unit: 's'),
              PlaybackFormatters.formatCacheBytes(s.demuxerCacheBytes),
              PlaybackFormatters.formatByteSpeed(s.cacheSpeedBps),
              if (s.cachePercent != null) '${s.cachePercent}%',
            ]),
          ),
          (
            '延迟',
            '字幕 ${s.subtitleDelaySeconds.toStringAsFixed(2)}s / 音频 ${s.audioDelaySeconds.toStringAsFixed(2)}s',
          ),
          (
            '进度',
            '${PlaybackFormatters.formatMediaDuration(positionSeconds)} / ${PlaybackFormatters.formatMediaDuration(durationSeconds)} · ${s.speed.toStringAsFixed(2)}x',
          ),
        ],
      ),
    ];

    return _ProbeFlow(
      detailsFocusNode: detailsFocusNode,
      onDetailsFocusUnavailable: onDetailsFocusUnavailable,
      onTopActionChanged: onTopActionChanged,
      lines: [
        _ProbeLine.title(
          'Player · ${_fields([backend.toUpperCase(), adapterName])}',
        ),
        for (final section in sections) ...[
          _ProbeLine.heading('${section.title}:'),
          for (final (label, value) in section.rows) _ProbeLine.metric(label, value),
        ],
      ],
    );
  }
}

enum _ProbeLineKind { title, heading, metric }

class _ProbeLine {
  const _ProbeLine.title(this.label)
    : kind = _ProbeLineKind.title, value = '';
  const _ProbeLine.heading(this.label)
    : kind = _ProbeLineKind.heading, value = '';
  const _ProbeLine.metric(this.label, this.value)
    : kind = _ProbeLineKind.metric;

  final _ProbeLineKind kind;
  final String label;
  final String value;

  double get fontSize => switch (kind) {
    _ProbeLineKind.title => KonataTheme.fontSizeBodyXs,
    _ProbeLineKind.heading => KonataTheme.fontSizeCaptionSm,
    _ProbeLineKind.metric => KonataTheme.fontSizeCaptionXs,
  };
  FontWeight get weight => kind == _ProbeLineKind.metric
      ? FontWeight.w500
      : FontWeight.w600;
  double lineHeight(bool compact) => switch (kind) {
    _ProbeLineKind.title => 1.32,
    _ => compact ? 1.2 : 1.28,
  };
  String get inline => kind == _ProbeLineKind.metric ? '$label · $value' : label;
}

typedef _ProbeColumn = ({int start, int end, double width});

/// 按实际段落高度分配相邻行；窄视口不为换列而缩放字号。
class _ProbeFlow extends StatefulWidget {
  const _ProbeFlow({
    required this.lines,
    required this.detailsFocusNode,
    required this.onDetailsFocusUnavailable,
    required this.onTopActionChanged,
  });

  final List<_ProbeLine> lines;
  final FocusNode detailsFocusNode;
  final VoidCallback onDetailsFocusUnavailable;
  final VideoProbeTopActionChanged onTopActionChanged;

  @override
  State<_ProbeFlow> createState() => _ProbeFlowState();
}

class _ProbeFlowState extends State<_ProbeFlow> {
  static const _spacing = 12.0;
  static const _labelWidth = 72.0;
  static const _labelInset = 12.0;
  static const _headingGap = 3.0;
  final _heights = <(String, double, _ProbeLineKind, bool), double>{};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _heights.clear();
  }

  static const _touchHeight = 48.0;
  final Object _topOwner = Object();
  bool _useTopAction = false;
  bool _topNoticeQueued = false;
  Object? _routeOwner;
  ModalRoute<void>? _detailsRoute;

  void _publishTopAction(bool useTop) {
    if (_useTopAction == useTop) return;
    _useTopAction = useTop;
    if (_topNoticeQueued) return;
    _topNoticeQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _topNoticeQueued = false;
      if (mounted) {
        widget.onTopActionChanged(_topOwner, _useTopAction ? _openAll : null);
      }
    });
  }

  void _removeOwnedRoute(ModalRoute<void>? route) {
    if (route == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = route.navigator;
      if (navigator != null && navigator.mounted && route.isActive) {
        navigator.removeRoute(route);
      }
    });
  }

  @override
  void dispose() {
    final notifyTop = widget.onTopActionChanged;
    final owner = _topOwner;
    if (_useTopAction || _topNoticeQueued) {
      WidgetsBinding.instance.addPostFrameCallback((_) => notifyTop(owner, null));
    }
    // 路由构建可能晚于画中画切换；只撤掉本次拥有的统计路由。
    _routeOwner = null;
    _removeOwnedRoute(_detailsRoute);
    super.dispose();
  }

  Future<void> _openAll(FocusNode launchNode) async {
    if (!mounted || _routeOwner != null) return;
    final owner = Object();
    _routeOwner = owner;
    final restoreKeyboard = launchNode.hasPrimaryFocus;
    final snapshot = widget.lines;
    try {
      await showKonataGlassDialog<void>(
        context: context,
        builder: (dialogContext) {
          final route = ModalRoute.of<void>(dialogContext);
          if (!mounted || !identical(_routeOwner, owner)) {
            _removeOwnedRoute(route);
            return const SizedBox.shrink();
          }
          _detailsRoute = route;
          return _ProbeStatisticsDialog(lines: snapshot);
        },
      );
    } finally {
      if (identical(_routeOwner, owner)) {
        _detailsRoute = null;
        _routeOwner = null;
        if (mounted && restoreKeyboard) {
          if (launchNode.context != null && launchNode.canRequestFocus) {
            launchNode.requestFocus();
          } else {
            widget.onDetailsFocusUnavailable();
          }
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final inherited = DefaultTextStyle.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);
    return RepaintBoundary(
      child: LayoutBuilder(
        builder: (context, limits) {
            const key = ValueKey('video_probe_overlay');
            if (limits.maxWidth <= 0 || limits.maxHeight <= 0) {
              _publishTopAction(true);
              return const SizedBox.shrink(key: key);
            }
            if (_heights.length > 768) _heights.clear();

            double measure(
              _ProbeLine line,
              String text,
              double width,
              bool compact,
            ) => _heights.putIfAbsent(
              (text, width, line.kind, compact),
              () {
                final title = line.kind == _ProbeLineKind.title;
                final painter = TextPainter(
                  text: TextSpan(
                    text: text,
                    style: inherited.style.copyWith(
                      fontSize: line.fontSize,
                      fontWeight: line.weight,
                      height: line.lineHeight(compact),
                      fontFeatures: KonataPlaybackTokens.tabularNumbers,
                    ),
                  ),
                  textDirection: direction,
                  textScaler: scaler,
                  locale: locale,
                  textHeightBehavior: inherited.textHeightBehavior,
                  maxLines: title ? 1 : null,
                  ellipsis: title ? '…' : null,
                )..layout(maxWidth: width);
                final height = painter.height;
                painter.dispose();
                return height;
              },
            );

            double height(_ProbeLine line, double width, bool compact) {
              if (compact || line.kind != _ProbeLineKind.metric) {
                return measure(line, line.inline, width, compact) +
                    (line.kind == _ProbeLineKind.heading ? _headingGap : 0);
              }
              return math.max(
                measure(line, line.label, _labelWidth, false),
                measure(line, line.value, width - _labelInset - _labelWidth, false),
              );
            }

            final width = limits.maxWidth.floorToDouble();
            if (width < 1) {
              _publishTopAction(true);
              return const SizedBox.shrink(key: key);
            }
            final available = limits.maxHeight;
            final lines = widget.lines;
            var compact = true;
            var columns = <_ProbeColumn>[
              (start: 0, end: lines.length, width: width),
            ];
            var best = double.infinity;
            bool tryColumns(List<double> widths, {required bool inline}) {
              final prefixes = [
                for (final columnWidth in widths)
                  [0.0, for (final line in lines) height(line, columnWidth, inline)],
              ];
              for (final prefix in prefixes) {
                for (var index = 1; index < prefix.length; index++) {
                  prefix[index] += prefix[index - 1];
                }
              }
              final trial = <_ProbeColumn>[];
              var localBest = double.infinity;
              List<_ProbeColumn>? localColumns;

              void visit(int col, int start, double tallest) {
                final last = col == widths.length - 1;
                final prefix = prefixes[col];
                final endLimit = lines.length - (widths.length - col - 1);
                for (var end = last ? lines.length : start + 1;
                    end <= endLimit;
                    end++) {
                  if (!last && (end == 1 ||
                      lines[end - 1].kind == _ProbeLineKind.heading)) {
                    continue;
                  }
                  final score = math.max(tallest, prefix[end] - prefix[start]);
                  if (score >= localBest) continue;
                  trial.add((start: start, end: end, width: widths[col]));
                  if (last) {
                    localBest = score;
                    localColumns = List.of(trial);
                  } else {
                    visit(col + 1, end, score);
                  }
                  trial.removeLast();
                }
              }

              visit(0, 0, 0);
              if (localColumns != null && localBest < best) {
                best = localBest;
                columns = localColumns!;
                compact = inline;
              }
              return localBest <= available - 1;
            }

            final densityWidth = math.min(520.0, width);
            var fits = densityWidth >= 240 &&
                tryColumns([densityWidth], inline: false);
            if (!fits) fits = tryColumns([width], inline: true);
            // 等宽优先；该视口放不下时再为连续的长字段段落增加少量列宽，不改变读取顺序。
            const profiles = [
              [1.0, 1.0],
              [1.18, .82],
              [.82, 1.18],
              [1.0, 1.0, 1.0],
              [1.16, .92, .92],
              [.92, 1.16, .92],
              [.92, .92, 1.16],
              [1.14, 1.14, .72],
              [.72, 1.14, 1.14],
              [1.14, .72, 1.14],
            ];
            for (final profile in profiles) {
              if (fits) break;
              final net = width - (profile.length - 1) * _spacing;
              final widths = [
                for (final fraction in profile)
                  (net * fraction / profile.length).floorToDouble(),
              ];
              if (widths.any((w) => w < 136.0)) continue;
              fits = tryColumns(widths, inline: true);
            }

            final usesTopAction = !fits && available < _touchHeight;
            _publishTopAction(usesTopAction);
            if (!fits) {
              // 夹层容不下完整触控目标时，改用原顶栏的操作位，不缩小按钮或侵占播控。
              final maxPreview = usesTopAction
                  ? available
                  : math.max(0.0, available - _touchHeight - 7);
              final previewWidth = math.min(520.0, width);
              var used = 0.0;
              var shown = 0;
              while (shown < lines.length) {
                final groupEnd = lines[shown].kind == _ProbeLineKind.heading
                    ? shown + 2
                    : shown + 1;
                final groupHeight = lines
                    .sublist(shown, groupEnd)
                    .fold(0.0, (sum, line) =>
                        sum + height(line, previewWidth, true));
                if (used + groupHeight > maxPreview) break;
                used += groupHeight;
                shown = groupEnd;
              }
              return SizedBox(
                key: key,
                width: limits.maxWidth,
                height: available,
                child: Stack(
                  children: [
                    if (shown > 0)
                      Positioned(
                        top: 0,
                        left: 0,
                        width: previewWidth,
                        child: IgnorePointer(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (final line in lines.take(shown))
                                _ProbeLineView(line: line, compact: true),
                            ],
                          ),
                        ),
                      ),
                    if (!usesTopAction)
                      Positioned(
                        bottom: 0,
                        left: 0,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: limits.maxWidth),
                          child: _ProbeAction(
                            key: const ValueKey('video_probe_show_all_button'),
                            label: '查看全部统计',
                            focusNode: widget.detailsFocusNode,
                            height: _touchHeight,
                            onPressed: () =>
                                unawaited(_openAll(widget.detailsFocusNode)),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            }

            return IgnorePointer(
              child: SizedBox(
                key: key,
                width: limits.maxWidth,
                height: available,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var col = 0; col < columns.length; col++) ...[
                      if (col > 0) const SizedBox(width: _spacing),
                      Semantics(
                        container: true,
                        explicitChildNodes: true,
                        textDirection: direction,
                        child: SizedBox(
                          width: columns[col].width,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (var index = columns[col].start;
                                  index < columns[col].end;
                                  index++)
                                _ProbeLineView(line: lines[index], compact: compact),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
      ),
    );
  }
}

class _ProbeLineView extends StatelessWidget {
  const _ProbeLineView({required this.line, required this.compact});

  final _ProbeLine line;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    Widget text(String value, {
      Color color = KonataPlaybackTokens.osdProbeValueColor,
    }) {
      final isTitle = line.kind == _ProbeLineKind.title;
      return KonataOsdStrokedText(
        value,
        fontSize: line.fontSize,
        fontWeight: line.weight,
        height: line.lineHeight(compact),
        color: color,
        maxLines: isTitle ? 1 : null,
        overflow: isTitle ? TextOverflow.ellipsis : TextOverflow.clip,
      );
    }

    return Semantics(
      excludeSemantics: true,
      label: line.inline,
      child: switch (line.kind) {
        _ProbeLineKind.title => text(line.label),
        _ProbeLineKind.heading => Padding(
          padding: const EdgeInsets.only(top: _ProbeFlowState._headingGap),
          child: text(line.label, color: KonataPlaybackTokens.osdProbeLabelColor),
        ),
        _ProbeLineKind.metric when compact => text(line.inline),
        _ProbeLineKind.metric => Padding(
          padding: const EdgeInsets.only(left: _ProbeFlowState._labelInset),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: _ProbeFlowState._labelWidth,
                child: text(line.label, color: KonataPlaybackTokens.osdProbeLabelColor),
              ),
              Expanded(child: text(line.value)),
            ],
          ),
        ),
      },
    );
  }
}

class _ProbeStatisticsDialog extends StatefulWidget {
  const _ProbeStatisticsDialog({required this.lines});
  final List<_ProbeLine> lines;

  @override
  State<_ProbeStatisticsDialog> createState() => _ProbeStatisticsDialogState();
}

class _ProbeStatisticsDialogState extends State<_ProbeStatisticsDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    void close() => Navigator.of(context).maybePop();
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
      child: KonataGlassDialog(
        key: const ValueKey('video_probe_all_dialog'),
        title: '全部播放统计（打开时）',
        width: 580,
        maxHeight: 640,
        onClose: close,
        actions: [
          _ProbeAction(
            key: const ValueKey('video_probe_all_close'),
            label: '关闭统计',
            height: 40,
            onPressed: close,
          ),
        ],
        child: Scrollbar(
          controller: _scroll,
          child: SingleChildScrollView(
            key: const ValueKey('video_probe_all_scroll'),
            controller: _scroll,
            primary: false,
            padding: const EdgeInsets.only(right: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final line in widget.lines)
                  _ProbeLineView(line: line, compact: true),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 让已有胶囊外观的单一操作点同时支持触屏、语音辅助及明确的键盘激活。
class _ProbeAction extends StatefulWidget {
  const _ProbeAction({
    super.key,
    required this.label,
    required this.height,
    required this.onPressed,
    this.focusNode,
  });

  final String label;
  final double height;
  final VoidCallback onPressed;
  final FocusNode? focusNode;

  @override
  State<_ProbeAction> createState() => _ProbeActionState();
}

class _ProbeActionState extends State<_ProbeAction> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: widget.focusNode,
    onFocusChange: (value) {
      if (mounted && value != _focused) setState(() => _focused = value);
    },
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          (event.logicalKey == LogicalKeyboardKey.enter ||
              event.logicalKey == LogicalKeyboardKey.space)) {
        widget.onPressed();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: Semantics(
      label: widget.label,
      button: true,
      excludeSemantics: true,
      onTap: widget.onPressed,
      child: SizedBox(
        height: widget.height,
        child: KonataPillButton.secondary(
          label: widget.label,
          height: widget.height,
          compact: true,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          borderColor: _focused ? context.palette.accent : null,
          onPressed: widget.onPressed,
        ),
      ),
    ),
  );
}
