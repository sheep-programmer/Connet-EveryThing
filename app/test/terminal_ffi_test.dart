import 'dart:io';

import 'package:cet_app/core/core_open_ffi.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/features/terminal/terminal_backend.dart';
import 'package:cet_app/features/terminal/terminal_session.dart';
import 'package:flutter_test/flutter_test.dart';

/// A real shell, through the real Rust core, with no fakes anywhere: this is the
/// path the terminal page takes in LIVE mode. Needs `cargo build -p cet-ffi`.
String? findLibrary() {
  final name = Platform.isMacOS ? 'libcet_ffi.dylib' : 'libcet_ffi.so';
  final env = Platform.environment['CET_FFI_LIB'];
  if (env != null && File(env).existsSync()) return env;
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

Future<void> eventually(
  bool Function() done, {
  String why = 'not reached',
  Duration timeout = const Duration(seconds: 10),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail(why);
}

void main() {
  final lib = findLibrary();
  final skip = lib == null
      ? '没有找到 Rust 动态库：先运行 cargo build -p cet-ffi'
      : (Platform.isWindows ? 'PTY 不支持 Windows' : null);

  late Directory dir;
  late CoreRepository repo;
  late TerminalBackend backend;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('cet-term-');
    final core = await openRustCore(
      libraryPath: lib,
      mode: 'local',
      dataDir: dir.path,
      tickMs: 0,
    );
    repo = await CoreRepository.open(core);
    backend = LiveTerminalBackend(repo.live!);
  });

  tearDown(() async {
    repo.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<TerminalSession> shell() async {
    final session = TerminalSession(
      nodeId: repo.nodes.single.id,
      nodeName: 'this machine',
      backend: backend,
      shell: ShellChoice.sh,
    );
    addTearDown(session.close);
    await session.start(selfApprove: true);
    expect(session.phase, SessionPhase.running, reason: session.message);
    return session;
  }

  void type(TerminalSession s, String line) {
    s.terminal.textInput(line);
    s.terminal.textInput('\r');
  }

  String screen(TerminalSession s) => s.terminal.buffer.getText();

  test(
    'the owner of the node approves their own terminal and gets a shell',
    () async {
      expect(backend.canSelfApprove(repo.nodes.single.id), isTrue);
      final s = await shell();
      type(s, 'echo cet-\$((6*7))-ok');
      await eventually(() => screen(s).contains('cet-42-ok'), why: screen(s));
    },
    skip: skip,
  );

  test('the shell has a home, a path and a UTF-8 locale', () async {
    final s = await shell();
    // The PTY may echo input before the shell runs it. Only the output
    // contains the joined marker, even when each read returns a single line.
    type(
      s,
      'echo "HOME=\$HOME"; echo "LANG=\$LANG"; command -v ls >/dev/null && echo has-"ls"',
    );
    await eventually(() => screen(s).contains('has-ls'), why: screen(s));
    final text = screen(s);
    expect(text, contains('HOME=/'));
    expect(text, matches(RegExp(r'LANG=\S*UTF-8')));
    expect(text, isNot(contains('HOME=\n')));
  }, skip: skip);

  test('non-ASCII text survives the whole round trip', () async {
    final s = await shell();
    type(s, "printf '你好，%s ✓\\n' '终端'");
    await eventually(() => screen(s).contains('你好，终端 ✓'), why: screen(s));
    expect(screen(s), isNot(contains('�')));
  }, skip: skip);

  test('resizing the view resizes the real terminal', () async {
    final s = await shell();
    s.terminal.resize(101, 33);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    type(s, 'stty size');
    await eventually(() => screen(s).contains('33 101'), why: screen(s));
  }, skip: skip);

  test(
    'control keys reach the process: Ctrl-C interrupts a running command',
    () async {
      final s = await shell();
      type(s, 'sleep 30');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      s.terminal.textInput('\x03');
      // Typed behind a 30 second sleep, this can only run if Ctrl-C really arrived.
      type(s, 'echo back-\$((1+1))');
      final started = DateTime.now();
      await eventually(() => screen(s).contains('back-2'), why: screen(s));
      expect(
        DateTime.now().difference(started),
        lessThan(const Duration(seconds: 10)),
      );
    },
    skip: skip,
  );

  test('a finished shell is reported as ended, with its last output', () async {
    final s = await shell();
    type(s, 'echo bye-"bye"; exit');
    await eventually(
      () => s.phase == SessionPhase.ended,
      why: 'phase=${s.phase}',
    );
    expect(screen(s), contains('bye-bye'));
    expect(s.message, contains('进程已结束'));
  }, skip: skip);

  test('closing a session ends the process on the host', () async {
    final s = await shell();
    final id = s.remoteId!;
    expect(await backend.sessions(repo.nodes.single.id), contains(id));
    await s.close();
    expect(await backend.sessions(repo.nodes.single.id), isNot(contains(id)));
  }, skip: skip);

  test('two shells run side by side without mixing their output', () async {
    final a = await shell();
    final b = await shell();
    expect(a.remoteId, isNot(b.remoteId));
    type(a, 'echo only-in-"a"');
    type(b, 'echo only-in-"b"');
    await eventually(
      () => screen(a).contains('only-in-a') && screen(b).contains('only-in-b'),
      why: '${screen(a)}\n---\n${screen(b)}',
    );
    expect(screen(a), isNot(contains('only-in-b')));
    expect(screen(b), isNot(contains('only-in-a')));
  }, skip: skip);

  test(
    'a program that does not exist fails visibly instead of hanging',
    () async {
      final s = TerminalSession(
        nodeId: repo.nodes.single.id,
        nodeName: 'this machine',
        backend: backend,
        shell: const ShellChoice('missing', '/bin/definitely-not-a-shell'),
      );
      addTearDown(s.close);
      await s.start(selfApprove: true);
      // Either the host refuses to start it, or the process exits at once.
      await eventually(
        () => s.phase == SessionPhase.failed || s.phase == SessionPhase.ended,
        why: 'phase=${s.phase}',
      );
    },
    skip: skip,
  );
  test('两个终端反序批准时只接入匹配的 PTY，拒绝的申请立即结束', () async {
    final node = repo.nodes.single.id;
    TerminalSession waiting() {
      final s = TerminalSession(
        nodeId: node,
        nodeName: 'lab',
        backend: backend,
        shell: ShellChoice.sh,
        approvalPoll: const Duration(milliseconds: 30),
      );
      addTearDown(s.close);
      return s;
    }

    final first = waiting(), second = waiting(), third = waiting();
    final openings = [first.start(), second.start(), third.start()];
    await eventually(
      () => [first, second, third].every((s) => s.approvalId != null),
    );
    final reverse = await backend.approve(node, second.approvalId!);
    expect(reverse.sessionId, isNotNull);
    await eventually(() => second.isRunning);
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(first.phase, SessionPhase.awaitingApproval);
    expect(third.phase, SessionPhase.awaitingApproval);
    final reject = await repo.live!.execute({
      '_node_id': node,
      'type': 'reject',
      'id': third.approvalId!,
    });
    expect(reject.ok, isTrue);
    await eventually(() => third.phase == SessionPhase.failed);
    expect(third.remoteId, isNull);
    final accepted = await backend.approve(node, first.approvalId!);
    await Future.wait(openings);
    expect(first.remoteId, accepted.sessionId);
    expect(second.remoteId, reverse.sessionId);
    expect(first.remoteId, isNot(second.remoteId));
    type(first, 'echo first-\$((19+3))');
    type(second, 'echo second-\$((12+5))');
    await eventually(
      () =>
          screen(first).contains('first-22') &&
          screen(second).contains('second-17'),
    );
    expect(screen(first), isNot(contains('second-17')));
    expect(screen(second), isNot(contains('first-22')));
  }, skip: skip);
}
