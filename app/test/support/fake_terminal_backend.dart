import 'dart:async';

import 'package:cet_app/features/terminal/terminal_backend.dart';

/// A backend that does only what the test tells it to, and records everything.
class FakeBackend implements TerminalBackend, TerminalApprovalTracker {
  TerminalOpenResult openResult = const TerminalOpenResult.session('s1');
  bool selfApprove = false;
  ({String? sessionId, String? error}) approveResult = (
    sessionId: 's1',
    error: null,
  );
  final reads = <TerminalChunk>[];
  int readCount = 0;
  final written = <List<int>>[];
  final writes = <({String sessionId, List<int> bytes})>[];
  final resizes = <(int, int)>[];
  final closed = <String>[];
  final opens = <({String program, List<String> args, int cols, int rows})>[];
  Set<String> listed = {};
  final approved = <String, String>{};
  @override
  Future<TerminalOpenResult> resolveApproval(
    String nodeId,
    String approvalId,
  ) async {
    final session = approved[approvalId];
    if (session != null && listed.contains(session)) {
      return TerminalOpenResult.session(session);
    }
    return TerminalOpenResult.approval(approvalId);
  }

  String? writeError;
  Completer<void>? holdOpen;
  var inFlightWrites = 0, maxInFlightWrites = 0;

  @override
  bool get isDemo => false;
  @override
  bool canSelfApprove(String nodeId) => selfApprove;

  @override
  Future<TerminalOpenResult> open(
    String nodeId, {
    required String program,
    List<String> args = const [],
    String? cwd,
    required int cols,
    required int rows,
  }) async {
    opens.add((program: program, args: args, cols: cols, rows: rows));
    await holdOpen?.future;
    return openResult;
  }

  @override
  Future<({String? sessionId, String? error})> approve(
    String nodeId,
    String approvalId,
  ) async => approveResult;

  @override
  Future<Set<String>> sessions(String nodeId) async => Set.of(listed);

  @override
  Future<TerminalChunk> read(String nodeId, String sessionId) async {
    readCount++;
    return reads.isEmpty ? const TerminalChunk([]) : reads.removeAt(0);
  }

  @override
  Future<String?> write(
    String nodeId,
    String sessionId,
    List<int> bytes,
  ) async {
    maxInFlightWrites = ++inFlightWrites > maxInFlightWrites
        ? inFlightWrites
        : maxInFlightWrites;
    await Future<void>.delayed(const Duration(milliseconds: 1));
    inFlightWrites--;
    if (writeError != null) return writeError;
    written.add(bytes);
    writes.add((sessionId: sessionId, bytes: bytes));
    return null;
  }

  @override
  Future<String?> resize(
    String nodeId,
    String sessionId,
    int cols,
    int rows,
  ) async {
    resizes.add((cols, rows));
    return null;
  }

  @override
  Future<void> close(String nodeId, String sessionId) async =>
      closed.add(sessionId);
}
