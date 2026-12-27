import 'dart:async';

import 'package:cet_app/ai/acp/acp_rpc.dart';
import 'package:cet_app/features/terminal/ai_conversation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'acp_fake_agent.dart';

/// 反复让出事件循环，直到条件满足（最多约 2 秒）。不用 timer，免得假 agent 的流被卡住。
Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 2000 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(condition(), isTrue, reason: '等待的条件没有出现');
}

void main() {
  late FakeAgent agent;
  late AiConversation conversation;

  AiConversation fresh() => AiConversation('desk');

  Future<void> connect(AiConversation c, {FakeAgent? with_}) => c.connect(
    fakeDetected(),
    cwd: '/Users/me',
    connector: (with_ ?? agent).connect,
  );

  setUp(() {
    agent = FakeAgent(name: 'codex-acp', title: 'Codex');
    conversation = fresh();
  });

  tearDown(() {
    conversation.dispose();
  });

  test('连接成功：标记为已连接，显示 agent 名字和状态条目', () async {
    await connect(conversation);

    expect(conversation.connected, isTrue);
    expect(conversation.connecting, isFalse);
    expect(conversation.agentName, 'Codex');
    expect(conversation.agent?.spec.id, 'codex');
    expect(agent.cwd, '/Users/me');
    expect(conversation.entries.last, isA<AiStatusEntry>());
    expect((conversation.entries.last as AiStatusEntry).text, '已连接 Codex');
  });

  test('连接中：connecting 为真，连接期间不能再连', () async {
    final pending = connect(conversation);
    expect(conversation.connecting, isTrue);
    await pending;
    expect(conversation.connecting, isFalse);
  });

  test('启动失败：写一条错误条目，不算已连接', () async {
    await conversation.connect(
      fakeDetected(),
      cwd: '/',
      connector: (_) async => throw const AcpError('找不到 codex-acp'),
    );

    expect(conversation.connected, isFalse);
    final last = conversation.entries.last;
    expect(last, isA<AiErrorEntry>());
    expect((last as AiErrorEntry).text, '找不到 codex-acp');
  });

  test('握手失败（非 AcpError）也会显示，并带上原因', () async {
    await conversation.connect(
      fakeDetected(),
      cwd: '/',
      connector: (_) async => throw StateError('boom'),
    );
    expect(conversation.connected, isFalse);
    expect((conversation.entries.last as AiErrorEntry).text, contains('boom'));
  });

  test('发一条消息：用户条目 trim 后显示，回复流式拼成一条', () async {
    await connect(conversation);
    await conversation.send('  你好  ');

    expect(conversation.busy, isFalse);
    final user = conversation.entries.whereType<AiUserEntry>().single;
    expect(user.text, '你好');
    final reply = conversation.entries.whereType<AiReplyEntry>().single;
    expect(reply.text, '好的，我看到了。');
  });

  test('空白消息不发送；发送中 busy 为真', () async {
    await connect(conversation);
    await conversation.send('   ');
    expect(conversation.entries.whereType<AiUserEntry>(), isEmpty);
    expect(agent.prompts, isEmpty);

    final sending = conversation.send('问一下');
    expect(conversation.busy, isTrue);
    await sending;
    expect(conversation.busy, isFalse);
  });

  test('终端屏幕作为背景只发给 agent，不出现在对话里', () async {
    await connect(conversation);
    await conversation.send('为什么报错', context: '这是终端屏幕：\n\$ make\nerror: x');

    final sent = (agent.prompts.single['prompt'] as List).single as Map;
    final text = sent['text'] as String;
    expect(text, contains('\$ make'));
    expect(text, endsWith('为什么报错'));

    final shown = conversation.entries
        .map(
          (e) => e is AiUserEntry
              ? e.text
              : e is AiReplyEntry
              ? e.text
              : '',
        )
        .join('\n');
    expect(shown, isNot(contains('make')));
  });

  test('没有连接时发消息：给出提示，不会崩', () async {
    await conversation.send('喂');
    expect(conversation.entries.single, isA<AiErrorEntry>());
    expect(agent.prompts, isEmpty);
  });

  test('批准请求出现为条目，答复后 agent 收到选择', () async {
    agent = FakeAgent(askPermission: true, replies: ['我来运行。']);
    await connect(conversation);

    final sending = conversation.send('跑一下 ls');
    await _until(() => conversation.entries.any((e) => e is AiPermissionEntry));
    final request = conversation.entries
        .whereType<AiPermissionEntry>()
        .single
        .request;
    expect(request.resolved, isFalse);

    conversation.answerPermission(request, 'allow');
    await sending;

    expect(request.chosenOptionId, 'allow');
    expect(agent.permissionAnswers.single['optionId'], 'allow');
    expect(
      conversation.entries.whereType<AiToolEntry>().single.status,
      'completed',
    );
  });

  test('工具调用同一个编号的更新落在同一条上', () async {
    agent = FakeAgent(askPermission: true, replies: ['一']);
    await connect(conversation);
    final sending = conversation.send('x');
    await _until(() => conversation.entries.any((e) => e is AiPermissionEntry));
    final request = conversation.entries
        .whereType<AiPermissionEntry>()
        .single
        .request;
    conversation.answerPermission(request, 'reject');
    await sending;

    final tools = conversation.entries.whereType<AiToolEntry>().toList();
    expect(tools.length, 1);
    expect(tools.single.title, 'ls -la');
    expect(tools.single.kind, 'execute');
    expect(tools.single.status, 'failed');
  });

  test('取消：待批准的请求被当作取消，本轮以「已停止」结束', () async {
    agent = FakeAgent(askPermission: true);
    await connect(conversation);

    final sending = conversation.send('做点事');
    await _until(() => conversation.entries.any((e) => e is AiPermissionEntry));
    conversation.cancel();
    await sending;

    final request = conversation.entries
        .whereType<AiPermissionEntry>()
        .single
        .request;
    expect(request.resolved, isTrue);
    expect(request.chosenOptionId, isNull);
    expect(conversation.busy, isFalse);
    expect((conversation.entries.last as AiStatusEntry).text, '已停止');
  });

  test('断开：标记为未连接，保留对话内容，并杀掉进程', () async {
    await connect(conversation);
    await conversation.send('你好');
    conversation.disconnect();

    expect(conversation.connected, isFalse);
    expect(conversation.agentName, isNull);
    expect(agent.link.killed, isTrue);
    expect(conversation.entries.whereType<AiUserEntry>(), isNotEmpty);
    expect((conversation.entries.last as AiStatusEntry).text, '已断开 Codex');
  });

  test('清空对话：内容清掉、连接保留，待批准的请求当作取消', () async {
    agent = FakeAgent(askPermission: true);
    await connect(conversation);
    final sending = conversation.send('x');
    await _until(() => conversation.entries.any((e) => e is AiPermissionEntry));
    final request = conversation.entries
        .whereType<AiPermissionEntry>()
        .single
        .request;

    conversation.clearHistory();
    await sending;

    expect(request.resolved, isTrue);
    expect(conversation.entries, isEmpty);
    expect(conversation.connected, isTrue);
  });

  test('agent 进程意外退出：显示连接已断开，不再 connected', () async {
    await connect(conversation);
    agent.link.exit(1);
    await _until(() => !conversation.connected);

    expect(
      (conversation.entries.last as AiStatusEntry).text,
      startsWith('连接已断开'),
    );
  });

  test('换 agent：先断开旧的，再连新的', () async {
    await connect(conversation);
    final second = FakeAgent(name: 'claude', title: 'Claude Code');
    await conversation.connect(
      fakeDetected(
        id: 'claude',
        name: 'Claude Code',
        binary: 'claude-agent-acp',
      ),
      cwd: '/Users/me',
      connector: second.connect,
    );

    expect(agent.link.killed, isTrue);
    expect(conversation.agentName, 'Claude Code');
    expect(conversation.connected, isTrue);
  });

  test('TerminalAiStore 按设备复用同一段对话；清空只清内容，不断连接', () async {
    final store = TerminalAiStore();
    addTearDown(store.dispose);

    final a = store.conversationFor('desk');
    expect(identical(store.conversationFor('desk'), a), isTrue);
    expect(store.peek('laptop'), isNull);
    expect(store.all, [a]);

    await connect(a);
    await a.send('你好');
    store.clear('desk');

    expect(a.entries, isEmpty);
    expect(a.connected, isTrue);
  });

  test('TerminalAiStore.dispose 断开所有 agent', () async {
    final store = TerminalAiStore();
    await connect(store.conversationFor('desk'));
    store.dispose();
    expect(agent.link.killed, isTrue);
    expect(store.all, isEmpty);
  });

  test('流式文本按帧合并通知，结束时立即刷新且文本完整', () async {
    final gate = Completer<void>();
    agent = FakeAgent(replies: [], promptGate: gate);
    await connect(conversation);
    final sending = conversation.send('持续回答');
    await _until(() => agent.prompts.isNotEmpty);

    var notifications = 0;
    conversation.addListener(() => notifications++);
    for (final text in ['第一', '第二', '第三']) {
      agent.notifyUpdate({
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': text},
      });
    }
    await _until(
      () =>
          conversation.entries.whereType<AiReplyEntry>().singleOrNull?.text ==
          '第一第二第三',
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(notifications, lessThan(3));

    gate.complete();
    await sending;
    expect(
      conversation.entries.whereType<AiReplyEntry>().single.text,
      '第一第二第三',
    );
    final settled = notifications;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(notifications, settled);
  });

  test('对话条目超过上限时，最早的内容被丢弃', () async {
    await connect(conversation);
    for (var i = 0; i < TerminalAiStore.entryLimit + 5; i++) {
      await conversation.send('第 $i 条');
    }
    expect(conversation.entries.length, TerminalAiStore.entryLimit);
    final first = conversation.entries.whereType<AiUserEntry>().first;
    expect(first.text, isNot('第 0 条'));
  });
}
