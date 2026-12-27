import 'package:cet_app/app/container_paths.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const old = '/data/Application/00000000-1111-2222-3333-444444444444';
  const next = '/data/Application/12121212-1111-2222-3333-444444444444';
  const base = '/Library/Application Support';
  test('更新后重新定位沙箱中的配对配置和 SSH 身份', () {
    for (final folder in [
      'MeshClient/cet/client/pairings/node/connections.json',
      'MeshClient/cet/client/identity.key',
      'cet/terminal/identities/key-42',
    ]) {
      expect(
        currentContainerPath('$old$base/$folder', home: next),
        '$next$base/$folder',
      );
    }
  });
  test('不修改其他应用、相对回退或外部密钥路径', () {
    for (final value in [
      '~/id_rsa',
      '$old$base/cet/core/secret',
      '$old$base/MeshClient/cet/client/../x',
      '/other$old$base/cet/terminal/identities/key-42',
    ]) {
      expect(currentContainerPath(value, home: next), value);
    }
  });
}
