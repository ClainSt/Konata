/// 本机凭据读取故障不同于令牌缺失或服务端鉴权失败。
final class BangumiLocalCredentialUnavailable implements Exception {
  const BangumiLocalCredentialUnavailable();

  static const message = '无法访问本机 Bangumi 凭据，请重新读取或绑定有效令牌';

  @override
  String toString() => message;
}
