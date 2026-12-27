import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/app_models.dart';
import 'package:flutter_test/flutter_test.dart';

CmdResult _ok(Object? data) => CmdResult(ok: true, data: data);

class _RecordingLive implements LiveOperations {
  final queries = <Map<String, Object?>>[];
  final commands = <Map<String, Object?>>[];
  CmdResult Function(Map<String, Object?>) answer = (_) => _ok({});

  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    queries.add(query);
    return answer(query);
  }

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async {
    commands.add(command);
    return answer(command);
  }

  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');

  @override
  Capabilities capabilitiesFor(String nodeId) => Capabilities.none;

  @override
  List<CoreConnection> get connections => const [];
}

Map<String, Object?> _inventoryJson({bool trusted = true}) => {
  'supported': true,
  'reason': '',
  'accessibility_trusted': trusted,
  'apps': [
    {
      'bundle_id': 'com.apple.TextEdit',
      'name': '文本编辑',
      'version': '1.20',
      'path': '/System/Applications/TextEdit.app',
    },
  ],
};

void main() {
  test(
    'an inventory says whether accessibility is trusted and why it is empty',
    () {
      final inventory = AppInventory.fromJson({
        'supported': false,
        'reason': '当前平台还没有应用清单实现',
        'accessibility_trusted': false,
        'apps': [],
      });
      expect(inventory.supported, isFalse);
      expect(inventory.reason, '当前平台还没有应用清单实现');
      expect(inventory.apps, isEmpty);

      final live = AppInventory.fromJson(_inventoryJson());
      expect(live.accessibilityTrusted, isTrue);
      expect(live.apps.single.bundleId, 'com.apple.TextEdit');
      expect(live.apps.single.name, '文本编辑');
    },
  );

  test('a secure field arrives without its value and stays marked secure', () {
    final tree = UiTree.fromJson({
      'bundle_id': 'com.example.login',
      'window': '登录',
      'truncated': false,
      'elements': [
        {
          'id': '0.1',
          'role': 'AXSecureTextField',
          'name': '密码',
          'value': null,
          'secure': true,
          'actions': <String>[],
        },
      ],
    });
    final element = tree.elements.single;
    expect(element.secure, isTrue);
    expect(element.value, isNull);
    expect(element.id, '0.1');
  });

  test(
    'apps are read from the routed node and never from another one',
    () async {
      final live = _RecordingLive()..answer = (_) => _ok(_inventoryJson());
      final apps = CoreAppOperations(live);

      final inventory = await apps.apps('host-a');

      expect(live.queries.single, {'type': 'app_list', '_node_id': 'host-a'});
      expect(inventory.apps.single.name, '文本编辑');
    },
  );

  test(
    'a launch waiting for the owner reports the approval, not a fake start',
    () async {
      final live = _RecordingLive()
        ..answer = (_) =>
            _ok({'status': 'pending_approval', 'approval_id': 'approval-1'});
      final result = await CoreAppOperations(live)
          .launch('host-a', 'com.apple.TextEdit');

      expect(live.commands.single, {
        'type': 'app_launch',
        'bundle_id': 'com.apple.TextEdit',
        '_node_id': 'host-a',
      });
      expect(result.approvalId, 'approval-1');
    },
  );

  test('a refused request surfaces the core message in Chinese', () async {
    final live = _RecordingLive()
      ..answer = (_) => CmdResult.error('invalid', '这是密码或钥匙串类应用，AI 不能读取或操作它');
    await expectLater(
      CoreAppOperations(live).uiTree('host-a', 'com.bitwarden.desktop'),
      throwsA(
        isA<AppError>().having((e) => e.message, 'message', contains('密码或钥匙串')),
      ),
    );
  });
}
