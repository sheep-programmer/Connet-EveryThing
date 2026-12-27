// The app's own AI path against the real Rust core (FFI, local mode, real apps).
// Needs the core built (`cargo build -p cet-ffi`) and CET_LIVE_CORE=1.
import 'dart:io';

import 'package:cet_app/ai/ai_agent.dart';
import 'package:cet_app/ai/ai_client.dart';
import 'package:cet_app/ai/cet_toolbox.dart';
import 'package:cet_app/core/app_operations.dart';
import 'package:cet_app/core/core_open_ffi.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:flutter_test/flutter_test.dart';

String? _findLibrary() {
  final env = Platform.environment['CET_FFI_LIB'];
  if (env != null && File(env).existsSync()) return env;
  final name = Platform.isWindows
      ? 'cet_ffi.dll'
      : (Platform.isMacOS ? 'libcet_ffi.dylib' : 'libcet_ffi.so');
  var dir = Directory.current;
  for (var i = 0; i < 5; i++) {
    for (final profile in const ['debug', 'release']) {
      final f = File('${dir.path}/target/$profile/$name');
      if (f.existsSync()) return f.path;
    }
    dir = dir.parent;
  }
  return null;
}

void main() {
  final lib = _findLibrary();
  final enabled = Platform.environment['CET_LIVE_CORE'] == '1' && lib != null;

  test(
    'the app reads installed apps, and an AI write into TextEdit goes through approval and reads back',
    () async {
      final data = Directory.systemTemp.createTempSync('cet-live-core-');
      addTearDown(() => data.deleteSync(recursive: true));
      final core = await openRustCore(
        libraryPath: lib,
        tickMs: 250,
        mode: 'local',
        dataDir: data.path,
      );
      final repo = await CoreRepository.open(core);
      addTearDown(repo.dispose);
      // The same entry point the app and the AI use.
      final ops = repo.appOperations!;
      final node = repo.self.id;

      // 1. The AI reads the installed apps on this machine.
      final inventory = await ops.apps(node);
      expect(inventory.supported, isTrue, reason: inventory.reason);
      expect(
        inventory.apps.any((a) => a.bundleId == 'com.apple.TextEdit'),
        isTrue,
      );

      // 2. The AI asks to launch TextEdit; nothing starts until the owner approves.
      final launch = await ops.launch(node, 'com.apple.TextEdit');
      expect(launch.pending, isTrue);
      await repo.approve(launch.approvalId!);
      await Future<void>.delayed(const Duration(seconds: 2));

      // 3. Make a document so there is a text area, then read the interface.
      await Process.run('osascript', [
        '-e',
        'tell application "TextEdit" to make new document',
      ]);
      await Future<void>.delayed(const Duration(seconds: 1));
      var tree = await ops.uiTree(node, 'com.apple.TextEdit');
      final area = tree.elements.firstWhere((e) => e.role == 'AXTextArea');

      // 4. The AI writes a marker into the text area; the owner approves; it reads back.
      final marker = 'app-ai-${DateTime.now().millisecondsSinceEpoch}';
      final act = await ops.act(
        node,
        'com.apple.TextEdit',
        element: area.id,
        expectRole: 'AXTextArea',
        // Bind the write to the window it was read from, so it cannot land in another window.
        expectWindow: tree.window,
        kind: AppUiActKind.setText,
        text: marker,
      );
      expect(act.pending, isTrue);
      await repo.approve(act.approvalId!);
      await Future<void>.delayed(const Duration(seconds: 1));
      tree = await ops.uiTree(node, 'com.apple.TextEdit');
      final written = tree.elements
          .where((e) => e.role == 'AXTextArea')
          .map((e) => e.value ?? '')
          .join();
      expect(written, contains(marker));

      await Process.run('osascript', [
        '-e',
        'tell application "TextEdit" to quit saving no',
      ]);
    },
    skip: enabled ? null : 'set CET_LIVE_CORE=1 and build cet-ffi to run',
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'a real model, the real core: the AI lists this Mac\'s apps through its tools and answers from them',
    () async {
      final data = Directory.systemTemp.createTempSync('cet-live-model-core-');
      addTearDown(() => data.deleteSync(recursive: true));
      final core = await openRustCore(
        libraryPath: lib,
        tickMs: 250,
        mode: 'local',
        dataDir: data.path,
      );
      final repo = await CoreRepository.open(core);
      addTearDown(repo.dispose);
      final agent = AiAgent(
        client: AiClient(
          endpoint: Platform.environment['CET_AI_ENDPOINT'] ?? '',
          model: Platform.environment['CET_AI_MODEL'] ?? '',
          protocol: AiProtocol.openaiChat,
        ),
        toolbox: CetToolbox(
          apps: repo.appOperations!,
          nodeId: repo.self.id,
          terminalScreen: () => null,
        ),
      );
      final steps = await agent.send('这台设备上装了文本编辑吗？用工具查一下再回答。');
      final call = steps.firstWhere(
        (s) => s.kind == AiStepKind.toolCall && s.toolName == 'apps_list',
      );
      expect(call.toolName, 'apps_list');
      final result = steps.firstWhere(
        (s) => s.kind == AiStepKind.toolResult && s.toolName == 'apps_list',
      );
      expect(result.result.toString(), contains('com.apple.TextEdit'));
      expect(steps.last.text ?? '', isNotEmpty);
    },
    skip: enabled && (Platform.environment['CET_AI_ENDPOINT'] ?? '').isNotEmpty
        ? null
        : 'set CET_LIVE_CORE=1 and CET_AI_ENDPOINT to run',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
