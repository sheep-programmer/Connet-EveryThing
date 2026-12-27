import 'package:cet_app/ai/acp/acp_client.dart';
import 'package:cet_app/ai/acp/acp_rpc.dart';
import 'package:flutter_test/flutter_test.dart';

import 'acp_fake_agent.dart';

Future<void> _flush() => Future<void>.delayed(Duration.zero);

Future<AcpPermissionRequest> _nextRequest(AcpSession session) async =>
    (await session.events.firstWhere((e) => e is AcpPermissionRequest))
        as AcpPermissionRequest;

void main() {
  test('握手后记下 agent 的名字、能力，并声明本端不提供文件和终端', () async {
    final agent = FakeAgent(name: 'codex-acp', title: 'Codex');
    final client = await AcpClient.start(agent.link);

    expect(client.agentName, 'Codex');
    expect(client.agentCapabilities, {'loadSession': false});
    expect(client.isClosed, isFalse);

    final params = agent.initializeParams!;
    expect(params['protocolVersion'], AcpClient.protocolVersion);
    expect(params['clientCapabilities'], {
      'fs': {'readTextFile': false, 'writeTextFile': false},
      'terminal': false,
    });
    await client.close();
    expect(agent.link.killed, isTrue);
  });

  test('没有 title 时用 name；两者都没有时显示 agent', () async {
    final named = await AcpClient.start(FakeAgent(name: 'gem').link);
    expect(named.agentName, 'gem');
    await named.close();

    final anonymous = FakeAgent(name: '');
    final client = await AcpClient.start(anonymous.link);
    expect(client.agentName, 'agent');
    await client.close();
  });

  test('协议版本不一致时拒绝连接，并杀掉进程', () async {
    final agent = FakeAgent(protocolVersion: 2);
    await expectLater(
      AcpClient.start(agent.link),
      throwsA(
        isA<AcpError>().having((e) => e.message, 'message', contains('协议 2')),
      ),
    );
    expect(agent.link.killed, isTrue);
  });

  test('initialize 失败时抛出 AcpError，说明握手失败', () async {
    final agent = FakeAgent(failInitialize: true);
    await expectLater(
      AcpClient.start(agent.link),
      throwsA(
        isA<AcpError>()
            .having((e) => e.message, 'message', contains('握手失败'))
            .having((e) => e.message, 'message', contains('auth required')),
      ),
    );
    expect(agent.link.killed, isTrue);
  });

  test('新建会话把 cwd 原样交给 agent，返回会话编号', () async {
    final agent = FakeAgent(sessionId: 'abc');
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/Users/me/project');
    expect(agent.cwd, '/Users/me/project');
    expect(session.id, 'abc');
    expect(session.busy, isFalse);
    await client.close();
  });

  test('一轮提问：文字片段按顺序到达，返回 end_turn，提问原文送到 agent', () async {
    final agent = FakeAgent(replies: ['你好', '，世界']);
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/');
    final events = <AcpEvent>[];
    final sub = session.events.listen(events.add);

    final stop = await session.prompt('打个招呼');
    await _flush();

    expect(stop, 'end_turn');
    expect(session.busy, isFalse);
    expect(
      events.whereType<AcpTextChunk>().map((e) => e.text).join(),
      '你好，世界',
    );
    final prompt = agent.prompts.single['prompt'] as List;
    expect(prompt, [
      {'type': 'text', 'text': '打个招呼'},
    ]);
    await sub.cancel();
    await client.close();
  });

  test('上一条还没回完时再发会被拒绝', () async {
    final agent = FakeAgent(askPermission: true);
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/');
    final first = session.prompt('第一条');
    await _nextRequest(session);

    expect(session.busy, isTrue);
    await expectLater(
      session.prompt('第二条'),
      throwsA(
        isA<AcpError>().having((e) => e.message, 'message', '上一条消息还没有回复完'),
      ),
    );
    session.cancel();
    await first;
    await client.close();
  });

  test('批准请求以事件形式出现，选项带上 isReject，回答会送回 agent', () async {
    final agent = FakeAgent(askPermission: true, replies: ['我要运行命令。']);
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/');
    final prompt = session.prompt('列出文件');

    final request = await _nextRequest(session);
    expect(request.toolCallId, 'call-1');
    expect(request.title, 'ls -la');
    expect(request.kind, 'execute');
    expect(request.options.map((o) => o.name), ['允许一次', '拒绝']);
    expect(request.options.first.isReject, isFalse);
    expect(request.options.last.isReject, isTrue);
    expect(request.resolved, isFalse);

    request.answer('allow');
    expect(request.resolved, isTrue);
    expect(request.chosenOptionId, 'allow');
    // 已经答过，再答或取消都无效。
    request.answer('reject');
    request.cancel();
    expect(request.chosenOptionId, 'allow');

    expect(await prompt, 'end_turn');
    expect(agent.permissionAnswers.single, {
      'outcome': 'selected',
      'optionId': 'allow',
    });
    await client.close();
  });

  test('取消一轮：待批准的请求当作取消，agent 收到 cancelled', () async {
    final agent = FakeAgent(askPermission: true);
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/');
    final prompt = session.prompt('做点事');

    final request = await _nextRequest(session);
    session.cancel();

    expect(request.resolved, isTrue);
    expect(request.chosenOptionId, isNull);
    expect(await prompt, 'cancelled');
    expect(agent.cancelled, isTrue);
    expect(agent.permissionAnswers.single['outcome'], 'cancelled');
    await client.close();
  });

  test('工具调用、计划、思考片段都映射成对应的事件', () async {
    final agent = FakeAgent();
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/');
    final events = <AcpEvent>[];
    final sub = session.events.listen(events.add);

    agent.notifyUpdate({
      'sessionUpdate': 'tool_call',
      'toolCallId': 't1',
      'title': '读文件',
      'kind': 'read',
      'status': 'in_progress',
    });
    agent.notifyUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 't1',
      'status': 'completed',
    });
    agent.notifyUpdate({
      'sessionUpdate': 'plan',
      'entries': [
        {'content': '第一步', 'status': 'completed'},
        {'content': '第二步', 'status': 'in_progress'},
      ],
    });
    agent.notifyUpdate({
      'sessionUpdate': 'agent_thought_chunk',
      'content': {'type': 'text', 'text': '想想'},
    });
    // 不认识的类型直接忽略，不影响后面。
    agent.notifyUpdate({'sessionUpdate': 'something_new'});
    agent.notifyUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': '完成'},
    });
    await _flush();

    final tool = events.whereType<AcpToolUpdate>().toList();
    expect(tool.map((t) => t.status), ['in_progress', 'completed']);
    expect(tool.first.title, '读文件');
    expect(tool.last.title, isNull);

    final plan = events.whereType<AcpPlanEvent>().single.items;
    expect(plan.map((i) => i.content), ['第一步', '第二步']);
    expect(plan.map((i) => i.status), ['completed', 'in_progress']);

    expect(events.whereType<AcpThoughtChunk>().single.text, '想想');
    expect(events.whereType<AcpTextChunk>().single.text, '完成');
    expect(events.length, 5);

    await sub.cancel();
    await client.close();
  });

  test('agent 请求了本端不支持的方法，回 -32601', () async {
    final agent = FakeAgent();
    final client = await AcpClient.start(agent.link);
    await client.newSession(cwd: '/');
    agent.link.send({
      'jsonrpc': '2.0',
      'id': 77,
      'method': 'fs/read_text_file',
      'params': {'sessionId': 'sess-1', 'path': '/etc/hosts'},
    });
    await _flush();
    expect(agent.errorReplies.single['code'], AcpRpcError.methodNotFound);
    await client.close();
  });

  test('agent 进程退出：连接标记为关闭，会话事件流结束，closed 给出原因', () async {
    final agent = FakeAgent();
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/');
    final ended = session.events.toList();

    agent.link.exit(3);

    expect(await client.closed, isNotEmpty);
    expect(client.isClosed, isTrue);
    await ended;
    await expectLater(client.newSession(cwd: '/'), throwsA(isA<AcpError>()));
  });

  test('进程退出时还在等的批准请求会被当作取消', () async {
    final agent = FakeAgent(askPermission: true);
    final client = await AcpClient.start(agent.link);
    final session = await client.newSession(cwd: '/');
    final prompt = session.prompt('x');
    final request = await _nextRequest(session);

    agent.link.exit(1);
    await client.closed;

    expect(request.resolved, isTrue);
    await expectLater(prompt, throwsA(isA<AcpError>()));
  });
}
