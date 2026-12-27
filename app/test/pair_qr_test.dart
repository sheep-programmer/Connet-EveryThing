import 'dart:convert';

import 'package:cet_app/core/pair_qr.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final phone = 'ab' * 32;
  final mac = 'cd' * 32;
  final routes = [
    {'Ip': '192.168.1.2:4011'},
    {'Ip': '[2001:db8::1]:4011'},
    {'Relay': 'https://relay.example.test/'},
  ];
  String issue({int? expiry, List<Object>? addresses}) => PairQrInvite.encode(
    code: 'ABCD-EFGH',
    recipient: readIdentityQr(identityQr(phone)),
    expiresAtMs:
        expiry ??
        DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch,
    addressJson: jsonEncode({
      'id': mac,
      'addrs': addresses ?? routes,
      'private': 'never-encode',
    }),
    hostId: mac,
  );

  test('two QR codes transfer only the bound public identity, code and public routes', () {
    final raw = issue();
    final invite = PairQrInvite.decode(raw, recipient: phone);
    expect(raw, isNot(contains('never-encode')));
    expect(invite.code, 'ABCDEFGH');
    expect(invite.address, {'id': mac, 'addrs': routes});
    expect(invite.relay, 'https://relay.example.test/');
    expect(
      PairQrInvite.decode(
        issue(addresses: [routes.first]),
        recipient: phone,
      ).relay,
      isNull,
    );
  });

  test(
    'rejects wrong QR type, recipient, expiry, size and unusable routes',
    () {
      expect(() => readIdentityQr(issue()), throwsFormatException);
      for (final raw in [
        identityQr(phone),
        'https://example.org',
        issue().replaceFirst(phone, mac),
        'x' * 4096,
      ]) {
        expect(
          () => PairQrInvite.decode(raw, recipient: phone),
          throwsFormatException,
        );
      }
      expect(() => issue(expiry: 1), throwsFormatException);
      for (final addresses in [
        <Object>[],
        [
          {'Ip': 'test:0'},
        ],
        [
          {'Relay': 'file:///foo'},
        ],
      ]) {
        expect(() => issue(addresses: addresses), throwsFormatException);
      }
    },
  );
}
