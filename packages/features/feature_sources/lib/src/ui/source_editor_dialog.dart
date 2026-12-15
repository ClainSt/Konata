import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../providers.dart';
import '../state/sources_controller.dart';
import 'cloud_account_signin_dialog.dart';

/// 打开新建或编辑媒体源毛玻璃弹窗；保存成功时返回落库后的 `MediaSource` 实例。
Future<MediaSource?> showSourceEditorDialog(
  BuildContext context, {
  MediaSource? existingSource,
}) {
  return showKonataGlassDialog<MediaSource>(
    context: context,
    builder: (_) => _SourceEditorDialog(existingSource: existingSource),
  );
}

class _SourceEditorDialog extends ConsumerStatefulWidget {
  const _SourceEditorDialog({this.existingSource});

  final MediaSource? existingSource;

  @override
  ConsumerState<_SourceEditorDialog> createState() =>
      _SourceEditorDialogState();
}

class _SourceEditorDialogState extends ConsumerState<_SourceEditorDialog> {
  late MediaSourceKind _kind;
  late final TextEditingController _labelCtrl;
  late final TextEditingController _locationCtrl;
  late final TextEditingController _usernameCtrl;
  late final TextEditingController _passwordCtrl;

  bool _hasSavedPassword = false;
  bool _loadingSavedPassword = false;
  bool _passwordUnreadable = false;
  bool _clearPassword = false;
  bool _testing = false;
  bool _authorizing = false;
  bool _saving = false;
  int _connectionRevision = 0;
  MediaSource? _expectedSource;
  SourceTestResult? _testResult;
  String? _formError;
  Future<List<({String location, String? maskedPhone})>>? _cloudAccounts;

  Future<void> _authorizeCloud() async {
    if (_saving || _testing) return;
    final deps = ref.read(featureSourcesDependenciesProvider);
    final create = deps.createCloudSignIn;
    if (create == null) return;
    setState(() {
      _testing = true;
      _authorizing = true;
    });
    try {
      final location = await showCloudAccountSignInDialog(
        context,
        create(widget.existingSource?.location),
      );
      if (!mounted || location == null) return;
      setState(() {
        if (widget.existingSource == null) {
          _locationCtrl.text = location;
          _cloudAccounts = deps.listCloudAccountLocations?.call();
        }
        _formError = null;
        _testResult = null;
      });
    } catch (_) {
      if (mounted) setState(() => _formError = '无法初始化云盘授权');
    } finally {
      if (mounted) {
        setState(() {
          _testing = false;
          _authorizing = false;
        });
      }
    }
  }

  Future<void> _removeCloudAccount(String location) async {
    if (_saving || _testing) return;
    final deps = ref.read(featureSourcesDependenciesProvider);
    final remove = deps.removeCloudAccountLocation;
    if (remove == null) return;
    setState(() {
      _testing = true;
      _authorizing = true;
      _formError = null;
    });
    try {
      final account = Uri.parse(location).host;
      final sources = await ref.read(sourcesControllerProvider).listSources();
      if (!mounted) return;
      final boundCount = sources
          .where(
            (source) =>
                source.kind == MediaSourceKind.cloudDrive &&
                Uri.tryParse(source.location)?.host == account,
          )
          .length;
      final confirmed = await showKonataGlassDialog<bool>(
        context: context,
        builder: (dialogContext) => KonataGlassDialog(
          title: '解除账号授权？',
          width: 440,
          actions: [
            KonataPillButton.ghost(
              label: '取消',
              onPressed: () => Navigator.of(dialogContext).pop(false),
            ),
            KonataPillButton.danger(
              label: '确认解除授权',
              onPressed: () => Navigator.of(dialogContext).pop(true),
            ),
          ],
          child: Text(
            boundCount == 0
                ? '将删除此账号在本机保存的登录授权，下次使用需重新登录。不会删除云盘文件。'
                : '此账号已绑定 $boundCount 个媒体源。解除授权后将暂时无法扫描或播放这些资源，重新登录同一账号即可恢复。媒体源、索引、播放记录和云盘文件均会保留。',
          ),
        ),
      );
      if (!mounted || confirmed != true) return;
      await remove(location);
      if (!mounted) return;
      setState(() {
        if (widget.existingSource == null && _locationCtrl.text == location) {
          _locationCtrl.clear();
        }
        _cloudAccounts = deps.listCloudAccountLocations?.call();
        _testResult = null;
      });
      showKonataToast(context, '已解除本机账号授权');
    } catch (_) {
      if (mounted) setState(() => _formError = '解除授权失败，请重试');
    } finally {
      if (mounted) {
        setState(() {
          _testing = false;
          _authorizing = false;
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    final src = widget.existingSource;
    _expectedSource = src;
    _kind = src?.kind ?? MediaSourceKind.local;
    _labelCtrl = TextEditingController(text: src?.label ?? '');
    _locationCtrl = TextEditingController(text: src?.location ?? '');
    _usernameCtrl = TextEditingController(text: src?.username ?? '');
    _passwordCtrl = TextEditingController();
    if (src != null &&
        src.kind != MediaSourceKind.local &&
        src.kind != MediaSourceKind.cloudDrive) {
      _loadingSavedPassword = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadSavedPasswordFlag(src.id);
      });
    }
  }

  Future<void> _loadSavedPasswordFlag(String sourceId) async {
    if (!mounted) return;
    setState(() => _loadingSavedPassword = true);
    try {
      final pwd = await ref
          .read(sourcesControllerProvider)
          .readSavedPassword(sourceId);
      if (!mounted) return;
      setState(() {
        _hasSavedPassword = pwd != null && pwd.isNotEmpty;
        _passwordUnreadable = false;
      });
    } catch (_) {
      if (!mounted) return;
      // 不可读不等于密码缺失，保留原记录并允许用户重新输入或明确清除。
      setState(() {
        _passwordUnreadable = true;
        _hasSavedPassword = false;
      });
    } finally {
      if (mounted) setState(() => _loadingSavedPassword = false);
    }
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    _locationCtrl.dispose();
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  // 地址、用户名或密码变化后，旧网关的测试结果不再代表当前草稿。
  void _connectionChanged(String _) {
    _connectionRevision++;
    if (_testResult != null || _formError != null) {
      setState(() {
        _testResult = null;
        _formError = null;
      });
    }
  }

  void _setClearPassword(bool value) {
    _connectionChanged('');
    setState(() {
      _clearPassword = value;
      if (value) _passwordCtrl.clear();
    });
  }

  Future<void> _pickLocalDirectory() async {
    if (_saving || _testing) return;
    try {
      final picker = ref.read(featureSourcesDependenciesProvider).filePicker;
      final picked = await picker.pickDirectory(dialogTitle: '选择本地动画媒体目录');
      if (!mounted ||
          _saving ||
          _kind != MediaSourceKind.local ||
          picked == null ||
          picked.trim().isEmpty) {
        return;
      }
      _connectionRevision++;
      final trimmed = picked.trim();
      setState(() {
        _locationCtrl.text = trimmed;

        _formError = null;
        _testResult = null;
      });
    } catch (_) {
      if (mounted) {
        showKonataToast(context, '打开系统目录选择器失败，请重试', isError: true);
      }
    }
  }

  Future<void> _runTestConnection() async {
    if (_saving || _testing) return;
    if (_kind != MediaSourceKind.local &&
        _kind != MediaSourceKind.cloudDrive &&
        _passwordCtrl.text.isEmpty &&
        !_clearPassword &&
        (_loadingSavedPassword || _passwordUnreadable)) {
      setState(() {
        _testResult = SourceTestResult(
          success: false,
          message: _loadingSavedPassword
              ? '正在读取已存密码，请稍后重试'
              : '请重新输入密码或明确清除后再测试连通',
        );
        _formError = null;
      });
      return;
    }
    final revision = _connectionRevision;
    setState(() {
      _testing = true;
      _formError = null;
      _testResult = null;
    });
    final controller = ref.read(sourcesControllerProvider);
    final res = await controller.testConnection(
      sourceId: widget.existingSource?.id,
      kind: _kind,
      location: _locationCtrl.text,
      username: _usernameCtrl.text,
      password: _passwordCtrl.text,
      clearPassword: _clearPassword,
    );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = revision == _connectionRevision ? res : null;
    });
  }

  Future<void> _submit() async {
    if (_saving || _testing) return;
    final controller = ref.read(sourcesControllerProvider);
    final validated = controller.validateLocation(_kind, _locationCtrl.text);
    if (!validated.isValid) {
      setState(() {
        _formError = validated.errorMessage ?? '媒体源地址格式无效';
      });
      return;
    }

    final effectiveLabel = _labelCtrl.text.trim();

    setState(() {
      _saving = true;
      _formError = null;
    });

    final SourceActionResult res;
    try {
      res = await controller.saveSource(
        existingId: widget.existingSource?.id,
        expectedSource: _expectedSource,
        kind: _kind,
        label: effectiveLabel,
        location: validated.normalizedLocation,
        username: _usernameCtrl.text,
        password: _passwordCtrl.text,
        clearPassword: _clearPassword,
      );
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _formError = '保存媒体源失败，请刷新后重试';
        });
      }
      return;
    }
    if (!mounted) return;
    if (res.success && res.source != null) {
      completeKonataDialog(context, res.source);
      return;
    }
    setState(() {
      _saving = false;
      if (res.source != null) _expectedSource = res.source;
      _formError = res.errorMessage ?? '保存失败，请检查表单内容';
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final isEdit = widget.existingSource != null;
    final isRemote = _kind != MediaSourceKind.local;
    final isCloud = _kind == MediaSourceKind.cloudDrive;
    final deps = ref.watch(featureSourcesDependenciesProvider);
    final accountLoader = deps.listCloudAccountLocations;
    final lockedCloud =
        widget.existingSource?.kind == MediaSourceKind.cloudDrive;
    final allowCloud = (accountLoader != null && !isEdit) || lockedCloud;
    void changeKind(MediaSourceKind next) {
      if (_saving ||
          _testing ||
          lockedCloud ||
          (isEdit && next == MediaSourceKind.cloudDrive)) {
        return;
      }
      setState(() {
        if (next != _kind && (next == MediaSourceKind.cloudDrive || isCloud)) {
          _locationCtrl.clear();
          _usernameCtrl.clear();
          _passwordCtrl.clear();
          _clearPassword = false;
        }
        if (next == MediaSourceKind.cloudDrive) {
          _cloudAccounts = accountLoader?.call();
        }
        _kind = next;
        _testResult = null;
        _formError = null;
        if (next == MediaSourceKind.local) {
          _clearPassword = false;
        }
      });
    }

    final screen = MediaQuery.sizeOf(context);
    final maxBodyHeight = (screen.height * 0.68).clamp(200.0, 520.0);

    final dialog = KonataGlassDialog(
      width: 484,
      title: isEdit ? '编辑媒体源' : '添加媒体源',
      onClose: (_saving || _testing)
          ? () {}
          : () => Navigator.of(context).pop(),
      actionsLeading:
          isCloud &&
              ref.watch(featureSourcesDependenciesProvider).createCloudSignIn !=
                  null
          ? KonataPillButton.secondary(
              label: '登录账号',
              compact: true,
              onPressed: (_saving || _testing) ? null : _authorizeCloud,
            )
          : null,
      actions: [
        KonataPillButton.secondary(
          label: _testing && !_authorizing ? '测试中...' : '测试连通',
          compact: true,
          onPressed: (_saving || _testing) ? null : _runTestConnection,
        ),
        KonataPillButton.ghost(
          label: '取消',
          compact: true,
          onPressed: (_saving || _testing)
              ? null
              : () => Navigator.of(context).pop(),
        ),
        KonataPillButton.primary(
          label: _saving ? '保存中...' : '保存',
          compact: true,
          onPressed: (_saving || _testing) ? null : _submit,
        ),
      ],
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxBodyHeight),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (allowCloud)
                KonataDropdown<MediaSourceKind>(
                  key: const ValueKey('source_kind_dropdown'),
                  value: _kind,
                  enabled: !_saving && !_testing && !lockedCloud,
                  options: const [
                    KonataDropdownOption(
                      value: MediaSourceKind.local,
                      label: '本地目录',
                    ),
                    KonataDropdownOption(
                      value: MediaSourceKind.webdav,
                      label: 'WebDAV',
                    ),
                    KonataDropdownOption(
                      value: MediaSourceKind.smb,
                      label: 'SMB 共享',
                    ),
                    KonataDropdownOption(
                      value: MediaSourceKind.cloudDrive,
                      label: '光鸭云盘（实验性）',
                    ),
                  ],
                  onChanged: changeKind,
                )
              else
                KonataSegmentedCapsule<MediaSourceKind>(
                  selected: _kind,
                  expand: true,
                  options: const [
                    KonataSegmentOption(
                      value: MediaSourceKind.local,
                      label: '本地目录',
                      icon: Icons.folder_outlined,
                    ),
                    KonataSegmentOption(
                      value: MediaSourceKind.webdav,
                      label: 'WebDAV',
                      icon: Icons.cloud_outlined,
                    ),
                    KonataSegmentOption(
                      value: MediaSourceKind.smb,
                      label: 'SMB 共享',
                      icon: Icons.dns_outlined,
                    ),
                  ],
                  onChanged: changeKind,
                ),
              const SizedBox(height: 16),
              KonataSmoothSectionSwitcher(
                switchKey: _kind,
                alignment: Alignment.topLeft,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    KonataSoftTextField(
                      controller: _labelCtrl,
                      label: '显示名称（可选，留空自动命名）',
                      hintText: '例如：NAS 番剧库 / BDRip 归档盘',
                      prefixIcon: Icons.label_outline_rounded,
                    ),
                    const SizedBox(height: 12),
                    if (isCloud)
                      if (lockedCloud)
                        Text('已绑定云盘媒体源：${widget.existingSource!.label}')
                      else
                        FutureBuilder<
                          List<({String location, String? maskedPhone})>
                        >(
                          future: _cloudAccounts,
                          builder: (context, snapshot) {
                            if (snapshot.connectionState ==
                                ConnectionState.waiting) {
                              return const Text('正在读取本机授权状态…');
                            }
                            final locations =
                                snapshot.data ??
                                const <
                                  ({String location, String? maskedPhone})
                                >[];
                            if (locations.isEmpty) {
                              return Text(
                                snapshot.hasError
                                    ? '读取本机授权失败，请检查安全存储'
                                    : '本机尚无已授权光鸭账号，请先完成客户端授权',
                              );
                            }
                            final selected =
                                locations.any(
                                  (account) =>
                                      account.location == _locationCtrl.text,
                                )
                                ? _locationCtrl.text
                                : null;
                            return Row(
                              children: [
                                Expanded(
                                  child: KonataDropdown<String>(
                                    value: selected,
                                    hintText: '选择已授权账号',
                                    options: [
                                      for (var i = 0; i < locations.length; i++)
                                        KonataDropdownOption(
                                          value: locations[i].location,
                                          label:
                                              '光鸭账号 ${i + 1}${locations[i].maskedPhone == null ? '' : ' (${locations[i].maskedPhone})'}',
                                        ),
                                    ],
                                    enabled: !_saving && !_testing,
                                    onChanged: (location) => setState(() {
                                      _locationCtrl.text = location;
                                      _formError = null;
                                      _testResult = null;
                                    }),
                                  ),
                                ),
                                if (deps.removeCloudAccountLocation !=
                                    null) ...[
                                  const SizedBox(width: 8),
                                  KonataPillButton.secondary(
                                    key: const ValueKey(
                                      'source_remove_cloud_account',
                                    ),
                                    label: '解除授权',
                                    icon: Icons.delete_outline_rounded,
                                    compact: true,
                                    onPressed:
                                        _saving || _testing || selected == null
                                        ? null
                                        : () => _removeCloudAccount(selected),
                                  ),
                                ],
                              ],
                            );
                          },
                        )
                    else
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Expanded(
                            child: KonataSoftTextField(
                              controller: _locationCtrl,
                              onChanged: _connectionChanged,
                              label: switch (_kind) {
                                MediaSourceKind.local => '本地目录路径',
                                MediaSourceKind.webdav => 'WebDAV 地址',
                                MediaSourceKind.smb => 'SMB 共享地址',
                                MediaSourceKind.cloudDrive => '云盘',
                              },
                              hintText: switch (_kind) {
                                MediaSourceKind.local =>
                                  KonataAdaptiveTokens.isAndroid
                                      ? '/storage/emulated/0/Anime'
                                      : r'D:\Anime',
                                MediaSourceKind.webdav =>
                                  KonataNetworkConfig.defaultWebDavHint,
                                MediaSourceKind.smb =>
                                  'smb://192.168.1.2/Anime',
                                MediaSourceKind.cloudDrive => '由云盘登录生成',
                              },
                              prefixIcon: isRemote
                                  ? Icons.link_rounded
                                  : Icons.folder_open_rounded,
                            ),
                          ),
                          if (!isRemote) ...[
                            const SizedBox(width: 10),
                            Padding(
                              padding: const EdgeInsets.only(bottom: 2),
                              child: KonataPillButton.secondary(
                                label: '浏览',
                                icon: Icons.folder_open_rounded,
                                onPressed: _testing
                                    ? null
                                    : _pickLocalDirectory,
                              ),
                            ),
                          ],
                        ],
                      ),
                    if (isRemote && !isCloud) ...[
                      const SizedBox(height: 12),
                      KonataSoftTextField(
                        controller: _usernameCtrl,
                        onChanged: _connectionChanged,
                        label: '用户名（可选）',
                        hintText: _kind == MediaSourceKind.smb
                            ? '匿名共享可留空或填 guest'
                            : '账号名',
                        prefixIcon: Icons.person_outline_rounded,
                      ),
                      const SizedBox(height: 12),
                      IgnorePointer(
                        ignoring: _clearPassword,
                        child: Opacity(
                          opacity: _clearPassword ? 0.5 : 1,
                          child: KonataSoftTextField(
                            controller: _passwordCtrl,
                            obscureText: true,
                            label: _clearPassword
                                ? '密码（保存后将清空已存密码）'
                                : _passwordUnreadable
                                ? '密码（读取失败，留空保持原记录）'
                                : _loadingSavedPassword
                                ? '密码（正在读取本机凭据）'
                                : (_hasSavedPassword
                                      ? '密码（已加密存储，留空保持不变）'
                                      : '密码（安全加密存储）'),
                            prefixIcon: Icons.lock_outline_rounded,
                            onChanged: (v) {
                              _connectionChanged(v);
                              if (v.isNotEmpty && _clearPassword) {
                                setState(() => _clearPassword = false);
                              }
                            },
                          ),
                        ),
                      ),
                      if (isEdit && _passwordUnreadable) ...[
                        const SizedBox(height: 8),
                        const _StatusCallout(
                          isSuccess: false,
                          text: '无法读取已存密码。留空保留原记录，重新输入可恢复。',
                        ),
                        const SizedBox(height: 6),
                        KonataPillButton.ghost(
                          label: '重新读取密码',
                          compact: true,
                          onPressed:
                              (_saving || _testing || _loadingSavedPassword)
                              ? null
                              : () => _loadSavedPasswordFlag(
                                  widget.existingSource!.id,
                                ),
                        ),
                      ],
                      if (isEdit &&
                          (_hasSavedPassword || _passwordUnreadable)) ...[
                        const SizedBox(height: 6),
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _setClearPassword(!_clearPassword),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Row(
                                children: [
                                  Checkbox(
                                    value: _clearPassword,
                                    onChanged: (v) =>
                                        _setClearPassword(v ?? false),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: Text(
                                      '清除已存储的登录密码',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: p.textSecondary,
                                        fontSize: KonataTheme.fontSizeBodyXs,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                    const SizedBox(height: 12),
                    if (_testing && !_authorizing) ...[
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                p.progressFill,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '正在检测媒体源连通性…',
                            style: TextStyle(
                              fontSize: KonataTheme.fontSizeBodyXs,
                              color: p.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (_testResult != null) ...[
                      const SizedBox(height: 12),
                      _StatusCallout(
                        isSuccess: _testResult!.success,
                        text: _testResult!.message,
                      ),
                    ],
                    if (_formError != null) ...[
                      const SizedBox(height: 12),
                      _StatusCallout(isSuccess: false, text: _formError!),
                    ],
                    const SizedBox(height: 4),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return PopScope<MediaSource>(
      canPop: !_saving,
      child: AbsorbPointer(
        absorbing: _saving,
        child: ExcludeFocus(excluding: _saving, child: dialog),
      ),
    );
  }
}

class _StatusCallout extends StatelessWidget {
  const _StatusCallout({required this.isSuccess, required this.text});

  final bool isSuccess;
  final String text;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final badge = isSuccess ? p.successBadge : p.dangerBadge;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: badge.bg,
        borderRadius: KonataTheme.borderRadiusControl,
        border: Border.all(color: badge.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isSuccess
                ? Icons.check_circle_outline_rounded
                : Icons.error_outline_rounded,
            size: 16,
            color: badge.fg,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: KonataTheme.fontSizeBodyXs,
                color: badge.fg,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
