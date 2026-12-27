import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records what the app sends to the core and replies with a canned result.
class _FakeLive implements LiveOperations {
  _FakeLive(this.reply);

  final CmdResult reply;
  final List<Map<String, Object?>> sent = [];

  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    sent.add(query);
    return reply;
  }

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async {
    sent.add(command);
    return reply;
  }

  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');

  @override
  Capabilities capabilitiesFor(String nodeId) => throw UnimplementedError();

  @override
  List<CoreConnection> get connections => const [];
}

void main() {
  test('pressing a button sends the element path, the role and name the caller read, and the press kind', () async {
    final live = _FakeLive(
      const CmdResult(ok: true, data: {'element': '0.1', 'done': true}),
    );
    final ops = CoreAppOperations(live);
    final result = await ops.act(
      'desk',
      'com.apple.TextEdit',
      element: '0.1',
      expectRole: 'AXButton',
      expectName: '保存',
      kind: AppUiActKind.press,
    );
    expect(result.pending, isFalse);
    final sent = live.sent.single;
    expect(sent['type'], 'app_ui_act');
    expect(sent['_node_id'], 'desk');
    expect(sent['request'], {
      'bundle_id': 'com.apple.TextEdit',
      'element': '0.1',
      'expect_role': 'AXButton',
      'expect_name': '保存',
      'action': {'kind': 'press'},
    });
  });

  test('typing sends a set_text action with the text', () async {
    final live = _FakeLive(const CmdResult(ok: true, data: {'done': true}));
    await CoreAppOperations(live).act(
      'desk',
      'com.apple.TextEdit',
      element: '0.0.0',
      expectRole: 'AXTextArea',
      kind: AppUiActKind.setText,
      text: 'hello',
    );
    final request = live.sent.single['request']! as Map;
    expect(request['action'], {'kind': 'set_text', 'text': 'hello'});
    expect(request.containsKey('expect_name'), isFalse);
  });

  test('when the owner must approve, the result says so and carries the approval id', () async {
    final live = _FakeLive(
      const CmdResult(
        ok: true,
        data: {'status': 'pending_approval', 'approval_id': 'approval-7'},
      ),
    );
    final result = await CoreAppOperations(live).act(
      'desk',
      'com.apple.TextEdit',
      element: '0.1',
      expectRole: 'AXButton',
      kind: AppUiActKind.press,
    );
    expect(result.pending, isTrue);
    expect(result.approvalId, 'approval-7');
  });

  test('a refused action surfaces the core message', () async {
    final live = _FakeLive(
      const CmdResult(ok: false, errorMessage: '界面已变化，请重新读取'),
    );
    await expectLater(
      CoreAppOperations(live).act(
        'desk',
        'com.apple.TextEdit',
        element: '0.1',
        expectRole: 'AXButton',
        kind: AppUiActKind.press,
      ),
      throwsA(
        isA<AppError>().having((e) => e.message, 'message', '界面已变化，请重新读取'),
      ),
    );
  });
}
