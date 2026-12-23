import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/shader_discovery_service.dart';
import '../data/video_playback_preferences.dart';
import '../providers.dart';
import 'video_audio_route_controls.dart';

/// 设置页「播放与解码」跨平台统一设置面板（全端共用，支持着色器与发烧音频安全策略）。
class SettingsPlayersPanel extends ConsumerStatefulWidget {
  /// 创建播放器与画质偏好设置面板。
  const SettingsPlayersPanel({
    super.key,
    this.preferencesStore,
    this.shaderDiscoveryService,
    this.audiophileCoordinator,
    this.cloudSubsetCoordinator,
    this.platform,
    this.pickShaderFiles,
  });

  /// 可选显式注入的视频偏好存储仓储。
  final VideoPlaybackPreferencesStore? preferencesStore;

  /// 可选显式注入的着色器目录发现服务。
  final ShaderDiscoveryService? shaderDiscoveryService;

  /// 可选显式注入的发烧音频路由协调器。
  final AudiophileSafetyCoordinator? audiophileCoordinator;

  /// 本机云字体授权与取消协调器。
  final CloudSubsetCoordinator? cloudSubsetCoordinator;

  /// 可选显式注入当前宿主平台。
  final KonataPlatform? platform;

  /// 可选宿主注入的着色器脚本多选回调。
  final Future<List<ShaderImportSource>> Function()? pickShaderFiles;

  @override
  ConsumerState<SettingsPlayersPanel> createState() => _SettingsPlayersPanelState();
}

class _SettingsPlayersPanelState extends ConsumerState<SettingsPlayersPanel> {
  final TextEditingController _endpointController = TextEditingController();
  bool _endpointSynced = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_resolveShaderService().refresh());
      }
    });
  }

  @override
  void dispose() {
    _endpointController.dispose();
    super.dispose();
  }

  VideoPlaybackPreferencesStore _resolvePrefsStore() =>
      widget.preferencesStore ?? ref.watch(videoPlaybackPreferencesStoreProvider);

  ShaderDiscoveryService _resolveShaderService() =>
      widget.shaderDiscoveryService ?? ref.watch(videoShaderDiscoveryServiceProvider);

  KonataPlatform _resolvePlatform() => widget.platform ?? ref.watch(featurePlayerVideoDependenciesProvider).platform;

  Future<List<ShaderImportSource>> Function()? _resolveShaderPicker() =>
      widget.pickShaderFiles ??
      (widget.preferencesStore == null ? ref.read(featurePlayerVideoDependenciesProvider).pickShaderFiles : null);

  Future<void> _handleImportShaders(BuildContext context) async {
    final picker = _resolveShaderPicker();
    if (picker == null) {
      showKonataToast(context, '请将自定义着色器脚本放入用户着色器目录后刷新');
      await _resolveShaderService().refresh();
      return;
    }
    final files = await picker();
    if (!context.mounted || files.isEmpty) return;
    final result = await _resolveShaderService().importShaderFiles(files);
    if (!context.mounted) return;
    showKonataToast(context, '已导入 ${result.imported.length} 个着色器（跳过 ${result.skippedUnsupported} 个）');
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final textScale = MediaQuery.textScalerOf(context).scale(13) / 13;
    // 按各组选项的长标签预留文字宽度，并保留菜单留白和勾选位。
    final presetWidth = 63 + 151 * textScale;
    final pipelineWidth = 63 + 257 * textScale;
    final store = _resolvePrefsStore();
    final shaderService = _resolveShaderService();
    final platform = _resolvePlatform();
    final cloud =
        widget.cloudSubsetCoordinator ??
        (widget.preferencesStore == null
            ? ref.watch(featurePlayerVideoDependenciesProvider).cloudSubsetCoordinator
            : null);

    return StreamBuilder<VideoPlaybackPreferences>(
      initialData: store.read(),
      stream: store.watch(),
      builder: (context, snapshot) {
        final prefs = snapshot.data ?? store.read();
        final quality = prefs.qualityConfig;
        if (!_endpointSynced) {
          _endpointSynced = true;
          _endpointController.text = prefs.fontInAssEndpoint;
        }

        return Column(
          key: const ValueKey('settings_players_panel'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KonataSurfaceCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('播放设置', style: KonataTheme.cardTitleStyle(p)),
                  const SizedBox(height: 12),
                  if (platform == KonataPlatform.windows) ...[
                    AdaptiveSettingTile(
                      title: '默认视频播放引擎',
                      estimatedTrailingWidth: 260,
                      trailing: KonataSegmentedCapsule<PreferredPlaybackEngine>(
                        compact: true,
                        selected: prefs.preferredEngine,
                        options: const [
                          KonataSegmentOption(value: PreferredPlaybackEngine.builtinLibmpv, label: '内置播放器'),
                          KonataSegmentOption(value: PreferredPlaybackEngine.desktopRelay, label: '外部播放器'),
                        ],
                        onChanged: store.setPreferredEngine,
                      ),
                    ),
                    const KonataSettingsDivider(),
                  ],
                  AdaptiveSettingTile(
                    title: '正片完播自动连播下一集',
                    trailing: KonataSwitch(
                      key: const ValueKey('settings_auto_next_switch'),
                      value: prefs.autoPlayNextEpisode,
                      onChanged: store.setAutoPlayNextEpisode,
                    ),
                  ),
                  const KonataSettingsDivider(),
                  AdaptiveSettingTile(
                    title: '自动跳过显式命名片头与片尾',
                    trailing: KonataSwitch(
                      key: const ValueKey('settings_auto_skip_switch'),
                      value: prefs.autoSkipChapters,
                      onChanged: store.setAutoSkipChapters,
                    ),
                  ),
                  const KonataSettingsDivider(),
                  AdaptiveSettingTile(
                    title: '显示“跳过 OP”按钮',
                    trailing: KonataSwitch(
                      key: const ValueKey('settings_showOpeningSkip'),
                      value: prefs.showOpeningSkip,
                      onChanged: (enabled) => store.update((current) => current.copyWith(showOpeningSkip: enabled)),
                    ),
                  ),
                  const KonataSettingsDivider(),
                  AdaptiveSettingTile(
                    title: '显示“跳过 ED”按钮',
                    trailing: KonataSwitch(
                      key: const ValueKey('settings_showEndingSkip'),
                      value: prefs.showEndingSkip,
                      onChanged: (enabled) => store.update((current) => current.copyWith(showEndingSkip: enabled)),
                    ),
                  ),
                  if (platform == KonataPlatform.androidPhone || platform == KonataPlatform.androidTablet) ...[
                    const KonataSettingsDivider(),
                    AdaptiveSettingTile(
                      title: '自动进入画中画',
                      trailing: KonataSwitch(
                        key: const ValueKey('settings_auto_pip_switch'),
                        value: prefs.autoEnterPip,
                        onChanged: store.setAutoEnterPip,
                      ),
                    ),
                  ],
                  const KonataSettingsDivider(),
                  SingleLineVideoSetting(
                    title: '画质档位',
                    controlWidth: presetWidth,
                    control: KonataDropdown<VideoQualityPreset>(
                      value: quality.preset,
                      menuWidth: presetWidth,
                      options: [
                        for (final preset in VideoQualityPreset.values)
                          KonataDropdownOption(value: preset, label: preset.label),
                      ],
                      onChanged: (next) => store.updateQualityConfig((q) => q.copyWith(preset: next)),
                    ),
                  ),
                  if (platform == KonataPlatform.windows) ...[
                    const KonataSettingsDivider(),
                    AdaptiveSettingTile(
                      title: '桌面端视频渲染管线',
                      subtitle: '支持高色深及 HDR 输出。',
                      estimatedTrailingWidth: pipelineWidth,
                      trailing: SizedBox(
                        width: pipelineWidth,
                        child: KonataDropdown<VideoOutputPipelineMode>(
                          value: quality.outputPipelineMode,
                          menuWidth: pipelineWidth,
                          options: [
                            for (final mode in VideoOutputPipelineMode.values)
                              KonataDropdownOption(value: mode, label: mode.label),
                          ],
                          onChanged: (next) => store.updateQualityConfig((q) => q.copyWith(outputPipelineMode: next)),
                        ),
                      ),
                    ),
                  ],
                  const KonataSettingsDivider(),
                  AdaptiveSettingTile(
                    title: '硬件加速解码',
                    subtitle: '不兼容时自动回退软解。',
                    trailing: KonataSwitch(
                      key: const ValueKey('settings_hwdec_switch'),
                      value: quality.hardwareDecode,
                      onChanged: (val) => store.updateQualityConfig((q) => q.copyWith(hardwareDecode: val)),
                    ),
                  ),
                  const KonataSettingsDivider(),
                  AdaptiveSettingTile(
                    title: '实时画面去色带',
                    trailing: KonataSwitch(
                      key: const ValueKey('settings_deband_switch'),
                      value: quality.debandEnabled,
                      onChanged: (val) => store.updateQualityConfig((q) => q.copyWith(debandEnabled: val)),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: KonataAdaptiveTokens.settingsGap),
            KonataSurfaceCard(
              child: VideoAudioRouteControls(
                platform: platform,
                preferences: prefs,
                store: store,
                coordinator:
                    widget.audiophileCoordinator ??
                    (widget.preferencesStore == null
                        ? ref.watch(featurePlayerVideoDependenciesProvider).audiophileCoordinator
                        : null),
              ),
            ),
            const SizedBox(height: KonataAdaptiveTokens.settingsGap),
            KonataSurfaceCard(
              child: ListenableBuilder(
                listenable: shaderService,
                builder: (context, _) {
                  final shaderState = shaderService.state;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      AdaptiveResponsiveRow(
                        estimatedTrailingWidth: 220,
                        leading: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('自定义渲染着色器脚本', style: KonataTheme.cardTitleStyle(p)),
                            if (shaderState.directoryPath != null)
                              Text(
                                '目录: ${shaderState.directoryPath}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: p.textMuted, fontSize: 12),
                              ),
                          ],
                        ),
                        trailing: Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            KonataPillButton.ghost(
                              compact: true,
                              icon: Icons.refresh_rounded,
                              label: '刷新目录',
                              onPressed: () => unawaited(shaderService.refresh()),
                            ),
                            KonataPillButton.secondary(
                              compact: true,
                              icon: Icons.add_rounded,
                              label: '导入着色器',
                              onPressed: () => unawaited(_handleImportShaders(context)),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      if (shaderState.files.isEmpty)
                        Text('当前目录暂未扫描到可用着色器脚本文件。', style: TextStyle(color: p.textMuted, fontSize: 12.5))
                      else
                        for (final (index, entry) in shaderState.files.indexed) ...[
                          if (index > 0) const KonataSettingsDivider(),
                          AdaptiveSettingTile(
                            title: entry.name,
                            subtitle: entry.path,
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                KonataSwitch(
                                  value: quality.activeShaderPaths.contains(entry.path),
                                  onChanged: (enabled) => store.toggleShaderPath(entry.path, enabled),
                                ),
                                const SizedBox(width: 6),
                                KonataCapsuleIconButton(
                                  icon: Icons.delete_outline_rounded,
                                  tooltip: '删除着色器',
                                  size: 18,
                                  color: p.danger,
                                  onTap: () => unawaited(shaderService.deleteShaderFile(entry.path)),
                                ),
                              ],
                            ),
                          ),
                        ],
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: KonataAdaptiveTokens.settingsGap),
            KonataSurfaceCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('云端字幕字体子集化', style: KonataTheme.cardTitleStyle(p)),
                  const SizedBox(height: 12),
                  AdaptiveSettingTile(
                    title: '启用外挂字幕云端字体子集化',
                    padding: EdgeInsets.zero,
                    subtitle: '内置服务默认已授权。使用子集化时会发送字幕正文，可随时撤销授权。',
                    trailing: KonataSwitch(
                      value: prefs.enableCloudSubset,
                      onChanged: (enabled) {
                        if (!enabled) cloud?.cancelAllCloudSubsetTasks();
                        store.updateCloudSubsetSettings(enabled: enabled);
                      },
                    ),
                  ),
                  if (prefs.enableCloudSubset) ...[
                    const KonataSettingsDivider(),
                    AdaptiveSettingTile(
                      title: '每集自动子集化',
                      padding: EdgeInsets.zero,
                      subtitle: '每集加载后将选中的外挂 ASS 字幕正文发送至已授权服务。失败时保留原字幕。',
                      trailing: KonataSwitch(
                        key: const ValueKey('settings_autoCloudSubset'),
                        value: prefs.autoCloudSubset,
                        onChanged: (enabled) => store.update((current) => current.copyWith(autoCloudSubset: enabled)),
                      ),
                    ),
                  ],
                  const KonataSettingsDivider(gap: 12),
                  AdaptiveResponsiveRow(
                    minLeadingWidth: 260,
                    estimatedTrailingWidth: MediaQuery.textScalerOf(context).scale(14) * 10 + 64,
                    verticalGap: 12,
                    leading: KonataSoftTextField(
                      key: const ValueKey('settings_cloud_subset_endpoint'),
                      controller: _endpointController,
                      hintText: FontInAssCloudClient.defaultEndpointUrl,
                      dense: true,
                      height: 40,
                      onSubmitted: (val) {
                        if (val.trim() != store.read().fontInAssEndpoint) {
                          cloud?.cancelAllCloudSubsetTasks();
                        }
                        store.updateCloudSubsetSettings(endpointUrl: val.trim());
                      },
                    ),
                    trailing: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        KonataPillButton.ghost(
                          key: const ValueKey('settings_cloud_subset_reset_default_button'),
                          compact: true,
                          height: 40,
                          label: '恢复默认地址',
                          onPressed: () {
                            const endpoint = FontInAssCloudClient.defaultEndpointUrl;
                            if (store.read().fontInAssEndpoint != endpoint) {
                              cloud?.cancelAllCloudSubsetTasks();
                            }
                            _endpointController.text = endpoint;
                            store.updateCloudSubsetSettings(endpointUrl: endpoint);
                          },
                        ),
                        KonataPillButton.secondary(
                          key: const ValueKey('settings_cloud_subset_authorize_button'),
                          compact: true,
                          height: 40,
                          label: '本机授权',
                          onPressed: () {
                            final raw = _endpointController.text.trim();
                            final uri = Uri.tryParse(raw);
                            if (uri == null ||
                                uri.host.isEmpty ||
                                uri.userInfo.isNotEmpty ||
                                (uri.scheme != 'http' && uri.scheme != 'https') ||
                                cloud == null) {
                              showKonataToast(context, '请输入有效的服务端网络地址', isError: true);
                              return;
                            }
                            final origin = CloudSubsetOrigin.fromUri(uri);
                            if (raw != store.read().fontInAssEndpoint) {
                              cloud.cancelAllCloudSubsetTasks();
                            }
                            cloud.authorizeOrigin(uri);
                            setState(() {});
                            store.updateCloudSubsetSettings(endpointUrl: raw);
                            store.authorizeCloudSubsetOrigin(origin.key);
                            showKonataToast(context, '已授权来源 ${origin.key}');
                          },
                        ),
                      ],
                    ),
                  ),
                  for (final origin in prefs.authorizedCloudSubsetOrigins) ...[
                    const KonataSettingsDivider(gap: 12),
                    AdaptiveSettingTile(
                      title: origin,
                      padding: EdgeInsets.zero,
                      subtitle: cloud?.cloudClient.authorizationStore.authorizedOriginKeys.contains(origin) == true
                          ? '本机已授权'
                          : '待本机授权',
                      trailing: KonataPillButton.ghost(
                        compact: true,
                        label: '撤销授权',
                        onPressed: () {
                          final uri = Uri.tryParse(origin);
                          if (uri != null && uri.host.isNotEmpty && (uri.scheme == 'http' || uri.scheme == 'https')) {
                            cloud?.revokeOriginAndCancel(uri);
                          }
                          store.revokeCloudSubsetOrigin(origin);
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
