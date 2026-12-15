import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

void main() {
  const cases = {
    '驼峰追番凭据': '{"bangumiPat":"fakeTOP16"}',
    '未完整的错误行': r'{"client_secret":"fakeTOP17\"fakeTAIL17',
    '多行头':
        'cookie: name=fakeTOP18; attr=fakeTAIL18\r\nAccept: application/json',
    '包含空格的主目录': r'C:\Users\some fakeTOP19\Videos\log',
    '代理基础头': 'Proxy-Authorization: Basic fakeTOP20==',
    '备用签名': 'https://fixture.invalid/path?auth_key=fakeTOP21&season=4',
    '云盘刷新字段': '{"refresh_token":"fakeTOP1","count":4}',
    '混合大小写字段': '{"ClientKey":"fakeTOP2","count":4}',
    '接口键': '{"api-key":"fakeTOP3","count":4}',
    '转义双引号': r'{"password":"fakeTOP4\"fakeTAIL4","count":4}',
    '编码查询': 'failed?access_token%3DfakeTOP5%2FfakeTAIL5%26page%3D4',
    '签名链接': 'https://fixture.invalid/asset?X-Amz-Signature=fakeTOP6&size=8',
    '云盘短签名': 'https://fixture.invalid/asset?sign=fakeTOP7&size=8',
    '共享目录': 'smb://guest:fakeTOP8@fixture.invalid/dir',
    '会话头': 'Cookie: session=fakeTOP9; attr=fakeTAIL9',
    '代理头': 'Proxy-Authorization: Bearer fakeTOP10',
    '表单单引号': "password='fakeTOP11 fakeTAIL11' count=1",
    '访问令牌': r'{"captcha_token":"fakeTOP12","verification_token":"fakeTAIL12"}',
    '用户目录': 'c:/users/fakeTOP13/Movies',
    '桌面日志': r'd:\users\fakeTOP14\Pictures',
    '代理设置': 'socks5://guest:fakeTOP15@fixture.invalid:1080',
  };
  for (final entry in cases.entries) {
    test('诊断和网络文本一致隐藏${entry.key}', () {
      final sanitized = DiagnosticTextSanitizer.redactForExport(entry.value);
      expect(sanitized, isNot(contains('fakeTOP')));
      expect(sanitized, isNot(contains('fakeTAIL')));
      expect(DiagnosticTextSanitizer.redactForExport(sanitized), sanitized);
      expect(
        NetworkErrorSanitizer.redactForDiagnosticsExport(entry.value),
        sanitized,
      );
    });
  }
  test('保留普通参数、端口和紧邻的上下文', () {
    const normal =
        'path=show/part.mkv retries=2 http://fixture.invalid:8080/movie?season=2&episode=4';
    expect(DiagnosticTextSanitizer.redactForExport(normal), normal);
    expect(
      DiagnosticTextSanitizer.redactSecrets('api_key=value&season=2'),
      contains('&season=2'),
    );
    expect(
      DiagnosticTextSanitizer.redactSecrets('token%3Daa%2Fbb%26season%3D2'),
      endsWith('%26season%3D2'),
    );
    expect(
      DiagnosticTextSanitizer.redactSecrets(r'{"password":"x\"y","count":3}'),
      endsWith(',"count":3}'),
    );
  });
  test('所有结构化字段统一识别凭据，普通参数保持可读', () {
    for (final field in [
      'clientKey',
      'api-key',
      'refreshToken',
      'access_token',
      'user_secret',
      'bangumi_pat',
      'cookie',
      'Proxy-Authorization',
      'signedUrl',
      'x-amz-signature',
    ]) {
      expect(
        DiagnosticTextSanitizer.isSensitiveKey(field),
        isTrue,
        reason: field,
      );
    }
    for (final field in [
      'path',
      'sourceId',
      'workId',
      'dispatch',
      'episode',
      'limit',
      'seconds',
      'count',
    ]) {
      expect(
        DiagnosticTextSanitizer.isSensitiveKey(field),
        isFalse,
        reason: field,
      );
    }
  });
}
