import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

/// 仅用于展示和本地搜索的轨道语言词表，不参与自动选轨规则。
const _languageGroups = <(String, String, String)>[
  ('zh chi zho cmn', '中文', '中文'),
  ('zh-cn zh-hans zh-sg chs sc zhs', '简体中文', '简体中文'),
  ('zh-tw zh-hant zh-hk cht tc zht', '繁体中文', '繁體中文'),
  ('yue yue-hk zh-yue cantonese', '粤语', '粵語'),
  ('ja jpn jp jap japanese', '日语', '日本語'),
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

String _normalizeLanguage(String language) =>
    language.trim().toLowerCase().replaceAll('_', '-');

(String, String, String)? _languageMapping(String code) =>
    _languageByCode[code] ?? _languageByCode[code.split('-').first];

String _languageKey(String code) => _languageMapping(code)?.$3 ?? code;

/// 保留原始候选对象，展示身份与播放身份不因语言重复或筛选而合并。
class VideoTrackRowData {
  VideoTrackRowData._({
    required this.identity,
    required this.title,
    required this.detail,
    required this.format,
    required this.languageKey,
    required this.languageLabel,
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
    final code = _normalizeLanguage(language);
    final mapping = _languageMapping(code);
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
      languageKey: _languageKey(code),
      languageLabel: mapping?.$1 ?? label,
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
  final String languageKey;
  final String languageLabel;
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
    this.preferredLanguages = const [],
    this.disableSelected = false,
    this.onDisable,
    this.onAddExternal,
  });

  final String label;
  final List<VideoTrackRowData> tracks;
  final List<Widget> settings;
  final List<String> preferredLanguages;
  final bool disableSelected;
  final VoidCallback? onDisable;
  final VoidCallback? onAddExternal;

  @override
  State<VideoTrackSelector> createState() => _VideoTrackSelectorState();
}

class _VideoTrackSelectorState extends State<VideoTrackSelector> {
  static const _trackCenter = ValueKey('video_track_center');
  final _search = TextEditingController();
  final _scroll = ScrollController();
  bool _expanded = true;
  String? _languageFilter;
  String? _anchorIdentity;

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _resetPosition() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _filter() {
    _resetPosition();
    setState(() {
      _anchorIdentity = null;
      _expanded = true;
    });
  }

  void _locate(VideoTrackRowData selected, List<VideoTrackRowData> rows) {
    _resetPosition();
    setState(() {
      if (!rows.contains(selected)) {
        _search.clear();
        _languageFilter = null;
      }
      _anchorIdentity = selected.identity;
      _expanded = true;
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _buildList);

  Widget _buildList(BuildContext context, BoxConstraints constraints) {
    final palette = context.palette;
    final many = widget.tracks.length > 6;
    final query = many ? _search.text.trim().toLowerCase() : '';
    final language = many ? _languageFilter : null;
    final tokens = query.split(RegExp(r'\s+')).where((s) => s.isNotEmpty);
    final rows = widget.tracks
        .where(
          (row) =>
              (language == null || row.languageKey == language) &&
              tokens.every(row.searchText.contains),
        )
        .toList(growable: false);
    final selected = widget.tracks.where((row) => row.selected).firstOrNull;
    final visibleRows = _expanded || !many
        ? rows
        : <VideoTrackRowData>[?selected];
    final anchorIndex = _anchorIdentity == null
        ? -1
        : visibleRows.indexWhere((row) => row.identity == _anchorIdentity);
    // 键盘挤压时把操作放到搜索同一行，结果仍有独立的可滚动触控区。
    final compactSearch =
        many &&
        _expanded &&
        constraints.maxHeight <
            150 * (MediaQuery.textScalerOf(context).scale(12) / 12);
    final filtered = query.isNotEmpty || language != null;

    Widget action({
      required String key,
      required IconData icon,
      required String label,
      required VoidCallback onTap,
      bool selected = false,
    }) => _TrackToolbarButton(
      key: ValueKey(key),
      icon: icon,
      label: label,
      selected: selected,
      onTap: onTap,
    );

    List<Widget> actions() => [
      if (many && selected != null)
        action(
          key: 'video_track_locate',
          icon: Icons.my_location_rounded,
          label: '定位当前轨道',
          onTap: () => _locate(selected, rows),
        ),
      if (widget.onDisable != null)
        action(
          key: 'video_track_disable',
          icon: Icons.subtitles_off_outlined,
          label: '关闭字幕',
          selected: widget.disableSelected,
          onTap: widget.onDisable!,
        ),
      if (widget.onAddExternal != null)
        action(
          key: 'video_track_add_external',
          icon: Icons.add_rounded,
          label: '添加外挂字幕',
          onTap: widget.onAddExternal!,
        ),
    ];

    Widget count({bool inline = false}) => Text(
      filtered
          ? '找到 ${rows.length} 条轨道'
          : '${widget.label} · ${widget.tracks.length} 条',
      maxLines: inline ? 1 : null,
      overflow: inline ? TextOverflow.ellipsis : null,
      style: TextStyle(fontSize: 12, color: palette.textSecondary),
    );

    final available = {
      for (final row in widget.tracks) row.languageKey: row.languageLabel,
    };
    final quickKeys = {
      for (final preference in widget.preferredLanguages)
        if (_languageKey(_normalizeLanguage(preference)) case final key
            when key.isNotEmpty && available.containsKey(key))
          key,
    };

    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compactSearch)
          Row(
            children: [
              Expanded(child: count(inline: true)),
              if (many)
                KonataPillButton.secondary(
                  compact: true,
                  label: _expanded ? '收起列表' : '全部轨道',
                  onPressed: () {
                    _resetPosition();
                    setState(() {
                      _anchorIdentity = null;
                      _expanded = !_expanded;
                    });
                  },
                ),
              ...actions(),
            ],
          ),
        if (many && _expanded)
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
                    onChanged: (_) => _filter(),
                    onSubmitted: (_) => FocusScope.of(context).unfocus(),
                  ),
                ),
              ),
              if (compactSearch) ...[
                if (filtered)
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: count(inline: true),
                    ),
                  ),
                ...actions(),
              ],
            ],
          ),
        if (many && _expanded && !compactSearch && quickKeys.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final key in quickKeys)
                  Padding(
                    padding: const EdgeInsets.only(right: 5),
                    child: KonataPillButton.secondary(
                      compact: true,
                      label: available[key]!,
                      borderColor: language == key ? palette.accent : null,
                      onPressed: () {
                        _languageFilter = language == key ? null : key;
                        _filter();
                      },
                    ),
                  ),
              ],
            ),
          ),
      ],
    );

    Widget trackRow(VideoTrackRowData row) => _CompactTrackRow(
      key: ValueKey('video_track_${row.identity}'),
      title: row.title,
      detail: row.detail,
      format: row.format,
      selected: row.selected,
      onTap: row.onSelect,
    );
    return Column(
      children: [
        header,
        Expanded(
          child: KonataDraggableScrollbar(
            controller: _scroll,
            builder: (_, controller) => CustomScrollView(
              key: const ValueKey('video_track_scroll'),
              controller: controller,
              center: anchorIndex < 0 ? null : _trackCenter,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                // 定位时以真实轨道为滚动原点，前方条目由近及远惰性构建。
                if (anchorIndex > 0)
                  SliverList.builder(
                    itemCount: anchorIndex,
                    itemBuilder: (_, index) =>
                        trackRow(visibleRows[anchorIndex - index - 1]),
                  ),
                SliverList.builder(
                  key: _trackCenter,
                  itemCount:
                      visibleRows.length - (anchorIndex < 0 ? 0 : anchorIndex),
                  itemBuilder: (_, index) => trackRow(
                    visibleRows[index + (anchorIndex < 0 ? 0 : anchorIndex)],
                  ),
                ),
                if (visibleRows.isEmpty && _expanded)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        filtered ? '没有匹配的轨道' : '暂无可用轨道',
                        style: TextStyle(color: palette.textMuted),
                      ),
                    ),
                  ),
                if (widget.settings.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: widget.settings,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _TrackToolbarButton extends StatefulWidget {
  const _TrackToolbarButton({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_TrackToolbarButton> createState() => _TrackToolbarButtonState();
}

class _TrackToolbarButtonState extends State<_TrackToolbarButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    onShowFocusHighlight: (focused) => setState(() => _focused = focused),
    actions: {
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          widget.onTap();
          return null;
        },
      ),
    },
    child: Semantics(
      button: true,
      label: widget.label,
      selected: widget.selected,
      excludeSemantics: true,
      onTap: widget.onTap,
      child: KonataCapsuleIconButton(
        icon: widget.icon,
        tooltip: widget.label,
        color: context.palette.textPrimary,
        fixedSize: KonataAdaptiveTokens.isAndroid ? 48 : 32,
        size: 17,
        highlighted: widget.selected || _focused,
        onTap: widget.onTap,
      ),
    ),
  );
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
