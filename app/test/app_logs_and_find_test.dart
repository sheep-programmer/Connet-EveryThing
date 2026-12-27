import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/cet_toolbox.dart';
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

const _logsReply = CmdResult(
  ok: true,
  data: {
    'source': 'journald',
    'executable': 'gedit',
    'lines': ['2026-10-31 error: disk full', 'token=***'],
    'truncated': true,
  },
);

AiToolCall _call(String name, Map<String, dynamic> arguments) =>
    AiToolCall(id: 'call-1', name: name, arguments: arguments);

void main() {
  group('app_logs', () {
    test(
      'the core query carries the bounds and the executable comes back',
      () async {
        final live = _FakeLive(_logsReply);
        final logs = await CoreAppOperations(live)
            .logs('desk', 'org.gnome.gedit');
        expect(live.sent.single, {
          'type': 'app_logs',
          'bundle_id': 'org.gnome.gedit',
          'minutes': 15,
          'limit': 100,
          '_node_id': 'desk',
        });
        expect(logs.executable, 'gedit');
        expect(logs.lines, hasLength(2));
        expect(logs.truncated, isTrue);
      },
    );

    test('a keyword filter is sent when given', () async {
      final live = _FakeLive(_logsReply);
      await CoreAppOperations(live).logs(
        'desk',
        'org.gnome.gedit',
        minutes: 5,
        limit: 20,
        contains: 'error',
      );
      expect(live.sent.single['contains'], 'error');
      expect(live.sent.single['minutes'], 5);
      expect(live.sent.single['limit'], 20);
    });

    test('the toolbox runs app_logs with the same defaults', () async {
      final live = _FakeLive(_logsReply);
      final toolbox = CetToolbox(
        apps: CoreAppOperations(live),
        nodeId: 'desk',
        terminalScreen: () => null,
      );
      final result = await toolbox.run(
        _call('app_logs', {'bundle_id': 'org.gnome.gedit'}),
      );
      expect(live.sent.single['minutes'], 15);
      expect(result['executable'], 'gedit');
      expect(result['lines'], ['2026-10-31 error: disk full', 'token=***']);
      expect(result, isNot(contains('error')));
    });

    test(
      'the toolbox refuses a non-integer bound instead of guessing',
      () async {
        final live = _FakeLive(_logsReply);
        final toolbox = CetToolbox(
          apps: CoreAppOperations(live),
          nodeId: 'desk',
          terminalScreen: () => null,
        );
        final result = await toolbox.run(
          _call('app_logs', {
            'bundle_id': 'org.gnome.gedit',
            'minutes': 'five',
          }),
        );
        expect(result['error'], contains('minutes'));
        expect(live.sent, isEmpty);
      },
    );
  });

  group('app_front', () {
    const frontReply = CmdResult(
      ok: true,
      data: {
        'bundle_id': 'com.apple.TextEdit',
        'name': '文本编辑',
        'sensitive': false,
      },
    );

    test(
      'the core query carries no arguments and the answer is parsed',
      () async {
        final live = _FakeLive(frontReply);
        final front = await CoreAppOperations(live).front('desk');
        expect(live.sent.single, {'type': 'app_front', '_node_id': 'desk'});
        expect(front.bundleId, 'com.apple.TextEdit');
        expect(front.name, '文本编辑');
        expect(front.sensitive, isFalse);
      },
    );

    test(
      'an answer without an identifier is an error, not an empty app',
      () async {
        final live = _FakeLive(const CmdResult(ok: true, data: {'name': 'x'}));
        await expectLater(
          CoreAppOperations(live).front('desk'),
          throwsA(isA<FormatException>()),
        );
      },
    );

    test('the toolbox reports a password app as sensitive and a refusal as a result', () async {
      final live = _FakeLive(
        const CmdResult(
          ok: true,
          data: {
            'bundle_id': 'com.bitwarden.desktop',
            'name': 'Bitwarden',
            'sensitive': true,
          },
        ),
      );
      final toolbox = CetToolbox(
        apps: CoreAppOperations(live),
        nodeId: 'desk',
        terminalScreen: () => null,
      );
      final result = await toolbox.run(_call('app_front', {}));
      expect(result['sensitive'], isTrue);
      expect(result['bundle_id'], 'com.bitwarden.desktop');

      final failing = CetToolbox(
        apps: CoreAppOperations(
          _FakeLive(
            const CmdResult(ok: false, errorMessage: 'Linux 暂不支持读取前台应用'),
          ),
        ),
        nodeId: 'desk',
        terminalScreen: () => null,
      );
      final error = await failing.run(_call('app_front', {}));
      expect(error['error'], contains('暂不支持'));
    });
  });

  group('app_ui_act by name', () {
    test('find sends the role and name and no element path', () async {
      final live = _FakeLive(
        const CmdResult(ok: true, data: {'element': '0.1', 'done': true}),
      );
      final result = await CoreAppOperations(live).act(
        'desk',
        'com.apple.TextEdit',
        find: const AppUiFind(role: 'AXButton', name: '保存'),
        kind: AppUiActKind.press,
      );
      expect(result.pending, isFalse);
      expect(live.sent.single['request'], {
        'bundle_id': 'com.apple.TextEdit',
        'find': {'role': 'AXButton', 'name': '保存'},
        'action': {'kind': 'press'},
      });
    });

    test('expectWindow is sent with a path so the core can refuse a changed window', () async {
      final live = _FakeLive(
        const CmdResult(ok: true, data: {'element': '0.1', 'done': true}),
      );
      await CoreAppOperations(live).act(
        'desk',
        'com.apple.TextEdit',
        element: '0.1',
        expectRole: 'AXTextArea',
        expectWindow: '未命名',
        kind: AppUiActKind.setText,
        text: 'hi',
      );
      expect(live.sent.single['request'], containsPair('expect_window', '未命名'));
    });

    test(
      'neither a path nor a find is refused before the core is asked',
      () async {
        final live = _FakeLive(const CmdResult(ok: true, data: {}));
        await expectLater(
          CoreAppOperations(live)
              .act('desk', 'com.apple.TextEdit', kind: AppUiActKind.press),
          throwsA(isA<AppError>()),
        );
        expect(live.sent, isEmpty);
      },
    );

    test('a path and a find together are refused', () async {
      final live = _FakeLive(const CmdResult(ok: true, data: {}));
      await expectLater(
        CoreAppOperations(live).act(
          'desk',
          'com.apple.TextEdit',
          element: '0.1',
          find: const AppUiFind(role: 'AXButton', name: '保存'),
          kind: AppUiActKind.press,
        ),
        throwsA(isA<AppError>()),
      );
      expect(live.sent, isEmpty);
    });

    test(
      'the toolbox passes find through and reports a refusal as a result',
      () async {
        final live = _FakeLive(
          const CmdResult(
            ok: true,
            data: {'status': 'pending_approval', 'approval_id': 'a1'},
          ),
        );
        final toolbox = CetToolbox(
          apps: CoreAppOperations(live),
          nodeId: 'desk',
          terminalScreen: () => null,
        );
        final queued = await toolbox.run(
          _call('app_ui_act', {
            'bundle_id': 'com.apple.TextEdit',
            'find': {'role': 'AXButton', 'name': '保存'},
            'action': 'press',
          }),
        );
        expect(queued, {'status': 'pending_approval', 'approval_id': 'a1'});
        expect(
          live.sent.single['request'],
          containsPair('find', {'role': 'AXButton', 'name': '保存'}),
        );

        final bare = await toolbox.run(
          _call('app_ui_act', {
            'bundle_id': 'com.apple.TextEdit',
            'action': 'press',
          }),
        );
        expect(bare['error'], isA<String>());
        expect(live.sent, hasLength(1));
      },
    );

    test('the toolbox advertises app_logs and find', () {
      final toolbox = CetToolbox(
        apps: CoreAppOperations(_FakeLive(const CmdResult(ok: true, data: {}))),
        nodeId: 'desk',
        terminalScreen: () => null,
      );
      final names = {for (final tool in toolbox.tools) tool.name: tool};
      expect(names, contains('app_logs'));
      final act = names['app_ui_act']!.parameters;
      expect(act['required'], ['bundle_id', 'action']);
      expect((act['properties'] as Map), contains('find'));
    });
  });
}
