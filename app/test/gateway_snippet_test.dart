import 'package:cet_app/features/compute/compute_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the copyable gateway example points at the daemon default port', () {
    // cetd listens on 127.0.0.1:4788 by default (--gateway-listen); a stale port here
    // sends users' requests to nothing.
    expect(gatewayEnvExample, contains('http://127.0.0.1:4788/v1'));
    expect(gatewayEnvExample, isNot(contains('11435')));
  });

  test(
    'the example does not ship a template placeholder as if it were a key',
    () {
      expect(gatewayEnvExample, isNot(contains('{{')));
      expect(gatewayEnvExample, contains('OPENAI_API_KEY=<'));
    },
  );
}
