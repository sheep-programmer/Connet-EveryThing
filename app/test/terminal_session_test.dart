import 'dart:async';
import 'dart:convert';

import 'package:cet_app/features/terminal/terminal_backend.dart';
import 'package:cet_app/features/terminal/terminal_session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_terminal_backend.dart';

TerminalSession make(
  FakeBackend backend, {
  ShellChoice shell = ShellChoice.zsh,
}) => TerminalSession(
  nodeId: 'node-a',
  nodeName: 'Mac mini',
  backend: backend,
  shell: shell,
  pollDelay: (_) => const Duration(milliseconds: 1),
  approvalPoll: const Duration(milliseconds: 5),
  approvalTimeout: const Duration(milliseconds: 200),
);

Future<void> eventually(
  bool Function() done, {
  String why = 'not reached',
}) async {
  final end = DateTime.now().add(const Duration(seconds: 3));
  while (DateTime.now().isBefore(end)) {
    if (done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  fail(why);
}

String screen(TerminalSession s) => s.terminal.buffer.getText();
List<int> bytes(String s) => utf8.encode(s);

class _Delayed extends FakeBackend {
  final tail = Completer<TerminalChunk>();
  final writing = Completer<String?>();
  final pending = Completer<void>();
  var oldReads = 0;
  @override
  Future<TerminalChunk> read(String nodeId, String sessionId) async {
    if (sessionId == 's1') {
      if (++oldReads == 1) return const TerminalChunk([], ended: 'exited');
      return tail.future;
    }
    return super.read(nodeId, sessionId);
  }

  @override
  Future<String?> write(String nodeId, String sessionId, List<int> data) async {
    if (sessionId == 'blocked') {
      if (!pending.isCompleted) pending.complete();
      return writing.future;
    }
    return super.write(nodeId, sessionId, data);
  }
}

void main() {
  test('旧终端延迟返回尾部数据不会关闭刚重连的新终端', () async {
    final backend = _Delayed();
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    await eventually(() => backend.oldReads == 2);
    backend.openResult = const TerminalOpenResult.session('s2');
    await session.restart();
    backend.tail.complete(TerminalChunk(bytes('stale-output')));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(session.isRunning, isTrue);
    expect(session.remoteId, 's2');
    expect(screen(session), isNot(contains('stale-output')));
  });
  test('旧写入挂起时新会话可立即接收输入，迟到的撤权只适用于旧会话', () async {
    final backend = _Delayed()
      ..openResult = const TerminalOpenResult.session('blocked');
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    session.send('old');
    await backend.pending.future;
    backend.openResult = const TerminalOpenResult.session('s2');
    await session.restart();
    session.send('new');
    await eventually(() => backend.writes.isNotEmpty);
    backend.writing.completeError(const TerminalAccessLost('recalled'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(session.isRunning, isTrue);
    expect(utf8.decode(backend.writes.single.bytes), 'new');
    expect(backend.writes.single.sessionId, 's2');
  });
  test('发送方向收到明确撤权后立即结束，队列和迟到的输出都被丢弃', () async {
    final backend = _Delayed()
      ..openResult = const TerminalOpenResult.session('blocked');
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    session.send('x' * 9000);
    await backend.pending.future;
    backend.writing.completeError(const TerminalAccessLost('forbidden'));
    await eventually(() => session.phase == SessionPhase.ended);
    backend.reads.add(TerminalChunk(bytes('private-output')));
    session.wake();
    session.send('late-input');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(screen(session), isNot(contains('private-output')));
    expect(session.message, contains('权限已收回'));
    expect(backend.writes, isEmpty);
  });

  test('瞬时离线保留原 PTY，停发输入且不会重放', () async {
    final backend = FakeBackend()
      ..reads.add(const TerminalChunk([], error: 'offline', transient: true));
    final s = make(backend);
    addTearDown(s.close);
    await s.start();
    await eventually(() => s.recovering);
    final id = s.remoteId;
    s.send('do-not-replay');
    backend.reads.add(TerminalChunk(bytes('resumed')));
    s.wake();
    await eventually(() => screen(s).contains('resumed'));
    expect(s.recovering, isFalse);
    expect(s.remoteId, id);
    expect(backend.opens, hasLength(1));
    expect(backend.written, isEmpty);
    backend.reads.add(const TerminalChunk([], lost: true, error: 'recalled'));
    s.wake();
    await eventually(() => s.phase == SessionPhase.ended);
  });
  test('opens the chosen shell and shows its output', () async {
    final backend = FakeBackend()..reads.add(TerminalChunk(bytes('hello\r\n')));
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    expect(session.phase, SessionPhase.running);
    expect(backend.opens.single.program, '/bin/zsh');
    expect(backend.opens.single.args, ['-l']);
    await eventually(() => screen(session).contains('hello'));
  });

  test('multi-byte characters split across reads are not mangled', () async {
    final all = bytes('你好，终端 ✓\r\n');
    final backend = FakeBackend()
      ..reads.addAll([
        TerminalChunk(all.sublist(0, 4)), // cuts 好 in the middle
        TerminalChunk(all.sublist(4, 10)), // cuts the next one too
        TerminalChunk(all.sublist(10)),
      ]);
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    await eventually(() => screen(session).contains('终端 ✓'));
    expect(screen(session), contains('你好，终端 ✓'));
    expect(screen(session), isNot(contains('�')));
  });

  test(
    'typed input reaches the shell in order, one request at a time',
    () async {
      final backend = FakeBackend();
      final session = make(backend);
      addTearDown(session.close);
      await session.start();
      final text = List.generate(2500, (i) => 'x${i % 10}').join();
      session.terminal.textInput(text);
      session.terminal.textInput('\r');
      await eventually(
        () =>
            backend.written.fold<int>(0, (n, b) => n + b.length) >=
            text.length + 1,
      );
      final sent = utf8.decode(backend.written.expand((b) => b).toList());
      expect(sent, '$text\r', reason: 'nothing lost, nothing reordered');
      expect(backend.written.every((b) => b.length <= 4096), isTrue);
      expect(backend.maxInFlightWrites, 1);
    },
  );

  test(
    'keystrokes typed before the shell exists are dropped, not replayed',
    () async {
      final backend = FakeBackend()..holdOpen = Completer<void>();
      final session = make(backend);
      addTearDown(session.close);
      final starting = session.start();
      session.terminal.textInput('rm -rf nothing\r');
      backend.holdOpen!.complete();
      await starting;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(backend.written, isEmpty);
    },
  );

  test('typing interrupts a backed-off read wait', () async {
    final backend = FakeBackend();
    final session = TerminalSession(
      nodeId: 'node-a',
      nodeName: 'Mac mini',
      backend: backend,
      shell: ShellChoice.zsh,
      pollDelay: (idle) => idle >= 1
          ? const Duration(seconds: 5)
          : const Duration(milliseconds: 1),
    );
    addTearDown(session.close);
    await session.start();
    await eventually(() => backend.readCount >= 1, why: 'the loop backed off');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final before = backend.readCount;
    session.terminal.textInput('ls\r');
    await eventually(
      () => backend.readCount > before,
      why: 'input did not wake the read loop',
    );
  });

  test('a paused session stops reading and resumes when woken', () async {
    final backend = FakeBackend();
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    await eventually(() => backend.readCount > 0);

    session.paused = true;
    session.wake();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final stopped = backend.readCount;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(backend.readCount, stopped, reason: 'no requests while hidden');

    session.paused = false;
    session.wake();
    await eventually(
      () => backend.readCount > stopped,
      why: 'the loop did not resume',
    );
  });

  test('a burst of resizes becomes one request with the final size', () async {
    final backend = FakeBackend();
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    backend.resizes.clear();
    for (final w in [90, 100, 110, 120]) {
      session.terminal.resize(w, 30);
    }
    await eventually(() => backend.resizes.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(backend.resizes, [(120, 30)]);
  });

  group('approval', () {
    test('waits for the host owner, then attaches the new session', () async {
      final backend = FakeBackend()
        ..openResult = const TerminalOpenResult.approval('approval-9')
        ..listed = {'old'};
      final session = make(backend);
      addTearDown(session.close);
      final starting = session.start();
      await eventually(() => session.phase == SessionPhase.awaitingApproval);
      expect(session.approvalId, 'approval-9');
      expect(session.message, contains('approval-9'));
      backend.listed = {'old', 'unrelated'};
      await Future<void>.delayed(const Duration(milliseconds: 22));
      expect(session.phase, SessionPhase.awaitingApproval);
      backend.approved['approval-9'] = 's7';
      backend.listed = {'old', 'unrelated', 's7'};
      await starting;
      expect(session.phase, SessionPhase.running);
      expect(session.remoteId, 's7', reason: 'not the pre-existing session');
    });

    test('an owner approves their own request, no waiting', () async {
      final backend = FakeBackend()
        ..openResult = const TerminalOpenResult.approval('approval-1')
        ..selfApprove = true
        ..approveResult = (sessionId: 'mine', error: null);
      final session = make(backend);
      addTearDown(session.close);
      await session.start(selfApprove: true);
      expect(session.phase, SessionPhase.running);
      expect(session.remoteId, 'mine');
    });

    test('a non-owner never approves for itself, even if asked to', () async {
      final backend = FakeBackend()
        ..openResult = const TerminalOpenResult.approval('approval-2')
        ..selfApprove = false;
      final session = make(backend);
      addTearDown(session.close);
      await session.start(selfApprove: true);
      expect(session.phase, SessionPhase.failed, reason: 'timed out waiting');
      expect(session.message, contains('审批已过期'));
    });

    test('a refused approval is shown, not swallowed', () async {
      final backend = FakeBackend()
        ..openResult = const TerminalOpenResult.approval('approval-3')
        ..selfApprove = true
        ..approveResult = (sessionId: null, error: 'approval expired');
      final session = make(backend);
      addTearDown(session.close);
      await session.start(selfApprove: true);
      expect(session.phase, SessionPhase.failed);
      expect(session.message, 'approval expired');
    });
  });

  test('a process that exits shows its last output, then the end', () async {
    final backend = FakeBackend()
      ..reads.addAll([
        TerminalChunk(bytes('bye\r\n'), ended: 'exited'),
        TerminalChunk(bytes('last words\r\n')),
      ]);
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    await eventually(() => session.phase == SessionPhase.ended);
    expect(screen(session), contains('bye'));
    expect(screen(session), contains('last words'));
    expect(session.message, contains('exited'));
  });

  test('losing access ends the session with the reason', () async {
    final backend = FakeBackend()
      ..reads.add(
        const TerminalChunk(
          [],
          error: 'command is outside credential scope',
          lost: true,
        ),
      );
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    await eventually(() => session.phase == SessionPhase.ended);
    expect(session.message, contains('outside credential scope'));
  });

  test(
    'persistent read errors fail the session instead of spinning forever',
    () async {
      final backend = FakeBackend();
      for (var i = 0; i < 20; i++) {
        backend.reads.add(const TerminalChunk([], error: 'transport down'));
      }
      final session = make(backend);
      addTearDown(session.close);
      await session.start();
      await eventually(() => session.phase == SessionPhase.failed);
      expect(session.message, contains('transport down'));
    },
  );

  test('an open error is reported and the session can be restarted', () async {
    final backend = FakeBackend()
      ..openResult = const TerminalOpenResult.failed('PTY host unavailable');
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    expect(session.phase, SessionPhase.failed);
    expect(session.message, 'PTY host unavailable');
    backend.openResult = const TerminalOpenResult.session('s2');
    await session.restart();
    expect(session.phase, SessionPhase.running);
    expect(backend.opens, hasLength(2));
  });

  test('a write error is surfaced and the stale input is discarded', () async {
    final backend = FakeBackend()..writeError = 'session closed';
    final session = make(backend);
    addTearDown(session.close);
    await session.start();
    session.terminal.textInput('abc');
    await eventually(() => session.message == 'session closed');
    backend.writeError = null;
    session.terminal.textInput('d');
    await eventually(() => backend.written.isNotEmpty);
    expect(utf8.decode(backend.written.expand((b) => b).toList()), 'd');
  });

  group('closing', () {
    test('tells the host exactly once and stops reading', () async {
      final backend = FakeBackend();
      final session = make(backend);
      await session.start();
      await session.close();
      await session.close();
      expect(backend.closed, ['s1']);
      backend.reads.add(TerminalChunk(bytes('late')));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(backend.reads, hasLength(1), reason: 'the read loop stopped');
    });

    test(
      'closing while the open request is in flight leaves no orphan shell',
      () async {
        final backend = FakeBackend()..holdOpen = Completer<void>();
        final session = make(backend);
        final starting = session.start();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await session.close();
        backend.holdOpen!.complete();
        await starting;
        await eventually(
          () => backend.closed.isNotEmpty,
          why: 'orphan was not closed',
        );
        expect(backend.closed, ['s1']);
      },
    );
  });
}
