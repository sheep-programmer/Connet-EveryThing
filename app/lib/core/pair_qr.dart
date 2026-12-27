import 'dart:convert';
import 'dart:io';

import 'pair_join.dart';

const _identityPrefix = 'cet:identity:1:';
const _invitePrefix = 'cet:invite:1:';
const _maxInviteBytes = 1600;
final _publicKey = RegExp(r'^[0-9a-f]{64}$');

String _key(Object? value) {
  if (value is! String || !_publicKey.hasMatch(value)) {
    throw const FormatException('设备公钥格式无效');
  }
  return value;
}

String identityQr(String publicKey) => '$_identityPrefix${_key(publicKey)}';

String readIdentityQr(String raw) {
  if (!raw.startsWith(_identityPrefix)) {
    throw const FormatException('请扫描手机 CET 显示的身份码');
  }
  return _key(raw.substring(_identityPrefix.length));
}

class PairQrInvite {
  const PairQrInvite._(this.code, this.address, this.relay);

  final String code;
  final Map<String, dynamic> address;
  final String? relay;
  String get hostId => address['id'] as String;

  static String encode({
    required String code,
    required String recipient,
    required int expiresAtMs,
    required String addressJson,
    required String hostId,
  }) {
    final address = jsonDecode(addressJson);
    if (address is! Map || address['id'] != hostId) {
      throw const FormatException('宿主身份与公开地址不一致，请刷新宿主');
    }
    final raw =
        _invitePrefix +
        jsonEncode({
          'to': recipient,
          'code': code,
          'exp': expiresAtMs,
          'host': {'id': hostId, 'addrs': address['addrs']},
        });
    decode(raw, recipient: recipient);
    return raw;
  }

  static PairQrInvite decode(String raw, {required String recipient}) {
    if (raw.length > _maxInviteBytes ||
        utf8.encode(raw).length > _maxInviteBytes) {
      throw const FormatException('邀请内容过长，请使用短码配对');
    }
    if (!raw.startsWith(_invitePrefix)) {
      throw const FormatException('请扫描 Mac 上批准后显示的 CET 邀请码');
    }
    final value = jsonDecode(raw.substring(_invitePrefix.length));
    if (value is! Map || _key(value['to']) != recipient) {
      throw const FormatException('这份邀请绑定了另一台手机，请重新签发');
    }
    final expiry = value['exp'];
    if (expiry is! int || expiry <= DateTime.now().millisecondsSinceEpoch) {
      throw const FormatException('邀请已过期，请在 Mac 上重新签发');
    }
    final code = value['code'];
    final host = value['host'];
    if (code is! String || !isValidShortCode(code) || host is! Map) {
      throw const FormatException('邀请格式无效');
    }
    final hostId = _key(host['id']);
    final routes = host['addrs'];
    if (routes is! List || routes.isEmpty) {
      throw const FormatException('宿主还没有发布连接地址，请稍后刷新');
    }
    String? relay;
    final addresses = <Map<String, String>>[];
    for (final route in routes) {
      if (route is! Map ||
          route.length != 1 ||
          route.values.single is! String) {
        throw const FormatException('邀请中的连接地址无效');
      }
      final text = route.values.single as String;
      if (route.containsKey('Relay')) {
        final uri = Uri.tryParse(text);
        if (uri == null ||
            !{'https', 'http'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty ||
            uri.hasQuery ||
            uri.hasFragment) {
          throw const FormatException('邀请中的中继地址无效');
        }
        relay ??= text;
        addresses.add({'Relay': text});
      } else if (route.containsKey('Ip')) {
        final uri = Uri.tryParse('udp://$text');
        if (uri == null ||
            InternetAddress.tryParse(uri.host) == null ||
            !uri.hasPort ||
            uri.port < 1 ||
            uri.port > 65535 ||
            uri.userInfo.isNotEmpty ||
            uri.path.isNotEmpty ||
            uri.hasQuery ||
            uri.hasFragment) {
          throw const FormatException('邀请中的节点地址无效');
        }
        addresses.add({'Ip': text});
      } else {
        throw const FormatException('邀请包含当前版本无法识别的连接地址');
      }
    }
    return PairQrInvite._(normalizeShortCode(code), {
      'id': hostId,
      'addrs': addresses,
    }, relay);
  }
}
