import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

/// 仅用于展示和本地搜索的轨道语言词表，不参与自动选轨规则。
const _languageGroups = <(String, String, String)>[
  ('zh chi zho cmn', '中文', '中文'),
  ('zh-cn zh-hans zh-sg chs sc zhs', '简体中文', '简体中文'),
  ('zh-tw zh-hant zh-hk cht tc zht', '繁体中文', '繁體中文'),
  ('ja jpn jp jap', '日语', '日本語'),
  ('en eng', '英语', 'English'),
  ('ko kor', '韩语', '한국어'),
  ('fr fra fre', '法语', 'Français'),
  ('de deu ger', '德语', 'Deutsch'),
  ('es spa', '西班牙语', 'Español'),
  ('es-419 es-mx', '拉美西班牙语', 'Español latinoamericano'),
  ('pt por', '葡萄牙语', 'Português'),
  ('pt-br', '巴西葡萄牙语', 'Português brasileiro'),
  ('it ita', '意大利语', 'Italiano'),
  ('ru rus', '俄语', 'Русский'),
  ('uk ukr', '乌克兰语', 'Українська'),
  ('pl pol', '波兰语', 'Polski'),
  ('nl nld dut', '荷兰语', 'Nederlands'),
  ('sv swe', '瑞典语', 'Svenska'),
  ('da dan', '丹麦语', 'Dansk'),
  ('no nor nb nob nn nno', '挪威语', 'Norsk'),
  ('fi fin', '芬兰语', 'Suomi'),
  ('is isl ice', '冰岛语', 'Íslenska'),
  ('cs ces cze', '捷克语', 'Čeština'),
  ('sk slk slo', '斯洛伐克语', 'Slovenčina'),
  ('hu hun', '匈牙利语', 'Magyar'),
  ('ro ron rum', '罗马尼亚语', 'Română'),
  ('bg bul', '保加利亚语', 'Български'),
  ('el ell gre', '希腊语', 'Ελληνικά'),
  ('tr tur', '土耳其语', 'Türkçe'),
  ('ar ara', '阿拉伯语', 'العربية'),
  ('he heb iw', '希伯来语', 'עברית'),
  ('fa fas per', '波斯语', 'فارسی'),
  ('hi hin', '印地语', 'हिन्दी'),
  ('bn ben', '孟加拉语', 'বাংলা'),
  ('ta tam', '泰米尔语', 'தமிழ்'),
  ('te tel', '泰卢固语', 'తెలుగు'),
  ('ur urd', '乌尔都语', 'اردو'),
  ('th tha', '泰语', 'ไทย'),
  ('vi vie', '越南语', 'Tiếng Việt'),
  ('id ind in', '印度尼西亚语', 'Bahasa Indonesia'),
  ('ms msa may', '马来语', 'Bahasa Melayu'),
  ('fil tl tgl', '菲律宾语', 'Filipino'),
  ('hr hrv', '克罗地亚语', 'Hrvatski'),
  ('sr srp', '塞尔维亚语', 'Српски'),
  ('sl slv', '斯洛文尼亚语', 'Slovenščina'),
  ('et est', '爱沙尼亚语', 'Eesti'),
  ('lv lav', '拉脱维亚语', 'Latviešu'),
  ('lt lit', '立陶宛语', 'Lietuvių'),
  ('ca cat', '加泰罗尼亚语', 'Català'),
];

final _languageByCode = {
  for (final (codes, label, native) in _languageGroups)
    for (final code in codes.split(' ')) code: (label, native, codes),
};

/// 保留原始候选对象，展示身份与播放身份不因语言重复或筛选而合并。
class VideoTrackRowData {
  VideoTrackRowData._({
    required this.identity,
    required this.title,
    required this.detail,
    required this.format,
    required this.searchText,
    required this.selected,
    required this.onSelect,
  });

  factory VideoTrackRowData.subtitle(
    SubtitleChoice choice,
    int index,
    VoidCallback onSelect,
  ) => VideoTrackRowData._from(
    identity: _identity(choice.mpvTrackId, choice.externalPath, index),
    rawTitle: choice.title,
    language: choice.language,
    semantic: choice.semanticInfo,
    format: choice.sourceFormatBadge,
    codec: choice.codec,
    defaultTrack: choice.isDefault,
    forced: choice.isForced,
    selected: choice.selected,
    onSelect: onSelect,
  );

  factory VideoTrackRowData.audio(
    AudioTrackChoice choice,
    int index,
    VoidCallback onSelect,
  ) => VideoTrackRowData._from(
    identity: _identity(choice.mpvTrackId, choice.externalPath, index),
    rawTitle: choice.title,
    language: choice.language,
    semantic: choice.semanticInfo,
    format: choice.sourceFormatBadge,
    codec: choice.codec,
    defaultTrack: choice.isDefault,
    channels: choice.channelCount,
    sampleRate: choice.sampleRateHz,
    selected: choice.selected,
    onSelect: onSelect,
  );

  factory VideoTrackRowData._from({
    required String identity,
    required String rawTitle,
    required String language,
    required TrackSemanticInfo semantic,
    required String format,
    required String codec,
    required bool defaultTrack,
    bool forced = false,
    int? channels,
    int? sampleRate,
    required bool selected,
    required VoidCallback onSelect,
  }) {
    final code = language.trim().toLowerCase().replaceAll('_', '-');
    final mapping =
        _languageByCode[code] ?? _languageByCode[code.split('-').first];
    final inferred = semantic.languageLabel;
    final label = inferred.endsWith('双语')
        ? inferred
        : mapping?.$1 ??
              (code.isNotEmpty && code != 'und'
                  ? '语言 $code'
                  : inferred.isNotEmpty
                  ? inferred
                  : '未知语言');
    final native = mapping?.$2 ?? '';
    final title = [
      label,
      if (native.isNotEmpty && native != label) native,
      if (code.isNotEmpty && code != 'und') code,
    ].join(' · ');
    final detail = [
      if (rawTitle.trim().isNotEmpty) rawTitle.trim(),
      if (semantic.rawTooltip.isNotEmpty &&
          semantic.rawTooltip != rawTitle.trim() &&
          semantic.rawTooltip != semantic.primaryTitle)
        semantic.rawTooltip,
      if (defaultTrack) '默认',
      if (forced) '强制',
      if (channels != null && channels > 0) '${channels}ch',
      if (sampleRate != null && sampleRate > 0) '${sampleRate / 1000} kHz',
      identity.startsWith('id:') ? '#${identity.substring(3)}' : '外挂候选',
    ].join(' · ');
    return VideoTrackRowData._(
      identity: identity,
      title: title,
      detail: detail,
      format: format,
      searchText: [
        title,
        detail,
        format,
        codec,
        semantic.primaryTitle,
        if (mapping != null) mapping.$3,
      ].join(' ').toLowerCase(),
      selected: selected,
      onSelect: onSelect,
    );
  }

  static String _identity(int? id, String? external, int index) => id != null
      ? 'id:$id'
      : external != null && external.isNotEmpty
      ? 'external:$external'
      : 'candidate:$index';

  final String identity;
  final String title;
  final String detail;
  final String format;
  final String searchText;
  final bool selected;
  final VoidCallback onSelect;
}

/// 字幕与音轨共用一条虚拟化滚动清单；筛选只作用于当前界面。
class VideoTrackSelector extends StatefulWidget {
  const VideoTrackSelector({
    super.key,
    required this.label,
    required this.tracks,
    required this.settings,
    this.disableSelected = false,
    this.onDisable,
  });

  final String label;
  final List<VideoTrackRowData> tracks;
  final List<Widget> settings;
  final bool disableSelected;
  final VoidCallback? onDisable;

  @override
  State<VideoTrackSelector> createState() => _VideoTrackSelectorState();
}

class _VideoTrackSelectorState extends State<VideoTrackSelector> {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  bool _expanded = true;

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _filter(String query) {
    if (_search.text != query) _search.text = query;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _expanded = true);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _buildList);

  Widget _buildList(BuildContext context, BoxConstraints constraints) {
    final palette = context.palette;
    final many = widget.tracks.length > 6;
    final query = many ? _search.text.trim().toLowerCase() : '';
    final tokens = query.split(RegExp(r'\s+')).where((s) => s.isNotEmpty);
    final rows = widget.tracks
        .where((row) => tokens.every(row.searchText.contains))
        .toList(growable: false);
    final selected = widget.tracks.where((row) => row.selected).firstOrNull;
    final visibleRows = _expanded || !many
        ? rows
        : <VideoTrackRowData>[?selected];
    // 键盘挤压列表时，优先保留输入与结果；辅助操作仍可滚动访问。
    final compactSearch =
        many &&
        _expanded &&
        constraints.maxHeight <
            150 * (MediaQuery.textScalerOf(context).scale(12) / 12);
    final countText = query.isNotEmpty
        ? '找到 ${rows.length} 条轨道'
        : '${widget.label} · ${widget.tracks.length} 条';

    Widget summary() => Row(
      children: [
        Expanded(
          child: Text(
            '${widget.label} · ${widget.tracks.length} 条',
            style: KonataTheme.bodyLabelStyle(palette),
          ),
        ),
        if (many)
          KonataPillButton.secondary(
            compact: true,
            label: _expanded ? '收起列表' : '全部轨道',
            borderColor: _expanded ? null : palette.accent,
            onPressed: () {
              if (_scroll.hasClients) _scroll.jumpTo(0);
              setState(() => _expanded = !_expanded);
            },
          ),
      ],
    );

    List<Widget> auxiliary() => [
      const SizedBox(height: 6),
      Wrap(
        spacing: 5,
        runSpacing: 4,
        children: [
          for (final language in ['中文', '日语', '英语'])
            if (widget.tracks.any((row) => row.searchText.contains(language)))
              KonataPillButton.secondary(
                compact: true,
                label: language,
                borderColor: query == language ? palette.accent : null,
                onPressed: () => _filter(query == language ? '' : language),
              ),
        ],
      ),
      if (selected != null)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            '当前：${selected.title} · ${selected.format}',
            key: const ValueKey('video_track_current'),
            style: TextStyle(fontSize: 12, color: palette.textSecondary),
          ),
        ),
    ];

    Widget disable() => _CompactTrackRow(
      key: const ValueKey('video_track_disable'),
      title: '关闭字幕',
      selected: widget.disableSelected,
      onTap: widget.onDisable!,
    );

    Widget count({bool inline = false}) => Text(
      countText,
      maxLines: inline ? 1 : null,
      overflow: inline ? TextOverflow.ellipsis : null,
      style: TextStyle(fontSize: 12, color: palette.textSecondary),
    );

    return KonataDraggableScrollbar(
      controller: _scroll,
      builder: (_, controller) => CustomScrollView(
        key: const ValueKey('video_track_scroll'),
        controller: controller,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!compactSearch) summary(),
                if (many && _expanded) ...[
                  if (!compactSearch) const SizedBox(height: 6),
                  // 保持输入组件的身份，键盘显隐不丢失焦点与输入内容。
                  Row(
                    key: const ValueKey('video_track_search_header'),
                    children: [
                      Expanded(
                        flex: 2,
                        child: Semantics(
                          label: '搜索${widget.label}语言、轨道名称或格式',
                          child: KonataSearchField(
                            key: const ValueKey('video_track_search'),
                            controller: _search,
                            onChanged: _filter,
                            onSubmitted: (_) =>
                                FocusScope.of(context).unfocus(),
                          ),
                        ),
                      ),
                      if (compactSearch) ...[
                        const SizedBox(width: 6),
                        Flexible(child: count(inline: true)),
                      ],
                    ],
                  ),
                  if (compactSearch)
                    const SizedBox(height: 4)
                  else ...[
                    ...auxiliary(),
                    if (query.isNotEmpty) count(),
                  ],
                ],
                if (!compactSearch && widget.onDisable != null) disable(),
              ],
            ),
          ),
          SliverList.builder(
            itemCount: visibleRows.length,
            itemBuilder: (_, index) {
              final row = visibleRows[index];
              return _CompactTrackRow(
                key: ValueKey('video_track_${row.identity}'),
                title: row.title,
                detail: row.detail,
                format: row.format,
                selected: row.selected,
                onTap: row.onSelect,
              );
            },
          ),
          if (visibleRows.isEmpty && _expanded)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  query.isEmpty ? '暂无可用轨道' : '没有匹配的轨道',
                  style: TextStyle(color: palette.textMuted),
                ),
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (compactSearch) ...[
                    summary(),
                    ...auxiliary(),
                    if (widget.onDisable != null) disable(),
                  ],
                  ...widget.settings,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 仅选中及键盘聚焦的条目有底色，避免大量独立卡片产生视觉噪声。
class _CompactTrackRow extends StatefulWidget {
  const _CompactTrackRow({
    super.key,
    required this.title,
    required this.selected,
    required this.onTap,
    this.detail = '',
    this.format = '',
  });

  final String title;
  final String detail;
  final String format;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_CompactTrackRow> createState() => _CompactTrackRowState();
}

class _CompactTrackRowState extends State<_CompactTrackRow> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final titleStyle = TextStyle(
      color: p.textPrimary,
      fontSize: 13,
      fontWeight: widget.selected ? FontWeight.w600 : FontWeight.w400,
    );
    return Semantics(
      button: true,
      selected: widget.selected,
      label: [
        widget.title,
        widget.detail,
        widget.format,
      ].where((s) => s.isNotEmpty).join(' · '),
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowFocusHighlight: (value) => setState(() => _focused = value),
        onShowHoverHighlight: (value) => setState(() => _hovered = value),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: KonataTooltip(
          message: [
            widget.title,
            widget.detail,
            widget.format,
          ].where((s) => s.isNotEmpty).join(' · '),
          excludeFromSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.selected
                    ? KonataPlaybackTokens.activePillBg(p)
                    : _hovered || _focused
                    ? KonataPlaybackTokens.hoverFill(p)
                    : null,
                border: _focused ? Border.all(color: p.accent) : null,
                borderRadius: BorderRadius.circular(8),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Icon(
                        widget.selected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_unchecked_rounded,
                        size: 16,
                        color: widget.selected ? p.textPrimary : p.textMuted,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(widget.title, style: titleStyle),
                            if (widget.detail.isNotEmpty ||
                                widget.format.isNotEmpty)
                              Text(
                                [
                                  widget.format,
                                  widget.detail,
                                ].where((s) => s.isNotEmpty).join(' · '),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: p.textSecondary,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
