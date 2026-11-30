import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'local_source_gateway.dart';
import 'smb_source_gateway.dart';
import 'source_credential_store.dart';
import 'webdav_source_gateway.dart';

/// 根据媒体源协议类型构建对应的只读网关实例。
class MediaSourceGatewayFactory implements MediaSourceGatewayFactoryPort {
  /// 创建网关工厂。
  MediaSourceGatewayFactory({
    SourceCredentialStore? credentialStore,
    SecureStoragePort? secureStorage,
    this.webDavPool,
    this.currentSource,
    this.documentTreeGatewayBuilder,
    this.cloudDriveProviders = const [],
  }) : _credentialStore =
           credentialStore ??
           SourceCredentialStore(
             storage: secureStorage ?? InMemorySecureStorage(),
           );

  final SourceCredentialStore _credentialStore;

  /// 由宿主提供当前未删除媒体源身份，防止旧队列读取新连接的密码。
  final MediaSourceView? Function(SourceId id)? currentSource;

  /// 可选跨网关共享的 WebDAV 连接池。
  final WebDavConnectionPool? webDavPool;

  /// 系统授权目录由宿主实现，纯 Dart 网关不引入 Android 或 Flutter 依赖。
  final Future<MediaSourceGateway> Function(Uri tree)?
  documentTreeGatewayBuilder;
  final List<CloudDriveProviderContribution> cloudDriveProviders;

  /// 为指定 [source] 创建并初始化对应的 [MediaSourceGateway]。
  ///
  /// 当提供非空 [passwordOverride] 或设 [clearPassword] 为 `true` 时，优先覆盖已保存密码，
  /// 方便在配置编辑弹窗内实时测试连通性。
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    if (source.kind == MediaSourceKind.local) {
      if (MediaSourceLocation.isDocumentTree(source.location)) {
        final builder = documentTreeGatewayBuilder;
        if (builder == null) {
          throw const SourceAccessException(
            SourceAccessProblemKind.permission,
            '请在本机重新选择并授权本地目录',
          );
        }
        return builder(Uri.parse(source.location));
      }
      return LocalSourceGateway(rootPath: source.location);
    }

    if (source.kind == MediaSourceKind.cloudDrive) {
      final location = Uri.tryParse(source.location);
      if (location != null) {
        for (final provider in cloudDriveProviders) {
          if (provider.scheme == location.scheme) {
            return provider.create(source);
          }
        }
      }
      throw const SourceAccessException(
        SourceAccessProblemKind.authentication,
        '云盘驱动未启用或待登录',
      );
    }

    final effectivePassword = clearPassword
        ? null
        : (passwordOverride != null && passwordOverride.isNotEmpty
              ? passwordOverride
              : await _credentialStore.readForSource(
                  source,
                  currentSource: currentSource,
                ));

    if (!clearPassword &&
        (passwordOverride == null || passwordOverride.isEmpty) &&
        currentSource != null &&
        !SourceCredentialStore.sameConnection(
          source,
          currentSource!(source.id),
        )) {
      throw const SourceAccessException(
        SourceAccessProblemKind.authentication,
        '媒体源连接信息已改变，请重新选择媒体源',
      );
    }

    switch (source.kind) {
      case MediaSourceKind.local:
        throw StateError('本地媒体源已完成分发');
      case MediaSourceKind.webdav:
        final usePool = passwordOverride == null && !clearPassword;
        return WebDavSourceGateway(
          rootUri: Uri.parse(source.location),
          username: source.username,
          password: effectivePassword,
          connectionPool: usePool ? webDavPool : null,
        );
      case MediaSourceKind.cloudDrive:
        throw StateError('云盘驱动未完成分发');
      case MediaSourceKind.smb:
        return SmbSourceGateway(
          rootUri: Uri.parse(source.location),
          username: source.username ?? '',
          password: effectivePassword ?? '',
        );
    }
  }
}
