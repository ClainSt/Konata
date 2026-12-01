import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';

void main() {
  test('公开应用编号仅在专用验收车道启用', () {
    for (final lane in ['', 'main', 'other_lane']) {
      expect(
        resolveBangumiOAuthDevelopmentClientId(
          lane: lane,
          clientId: 'fixture-app',
        ),
        isNull,
      );
    }
    expect(
      resolveBangumiOAuthDevelopmentClientId(
        lane: 'bangumi_oauth_host',
        clientId: '  ',
      ),
      isNull,
    );
    expect(
      resolveBangumiOAuthDevelopmentClientId(
        lane: 'bangumi_oauth_host',
        clientId: ' fixture-app ',
      ),
      'fixture-app',
    );
  });
}
