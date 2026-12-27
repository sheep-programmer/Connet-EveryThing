import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../../ai/acp/acp_agents.dart';
import '../../ai/acp/acp_client.dart';
import '../../ai/acp/acp_rpc.dart';

/// 对话里显示的一条内容。界面按顺序渲染这些条目。
sealed class AiEntry {
  const AiEntry();
}

/// 用户自己发的一句话。
class AiUserEntry extends AiEntry {
  const AiUserEntry(this.text);
  final String text;
}

/// agent 的正文。流式：每个文字块都追加到这一条上。
class AiReplyEntry extends AiEntry {
  AiReplyEntry();
  String text = '';
}

/// agent 的思考过程。淡色显示，同样是流式追加。
class AiThoughtEntry extends AiEntry {
  AiThoughtEntry();
  String text = '';
}

/// 一次工具调用。同一个 [toolCallId] 的更新都落在这一条上。
class AiToolEntry extends AiEntry {
  AiToolEntry(this.toolCallId);
  final String toolCallId;
  String? title;
  String? kind;

  /// `pending`、`in_progress`、`completed`、`failed` 之一，未知时为空。
  String? status;
}

/// agent 请求批准。界面给出 agent 提供的选项按钮。
class AiPermissionEntry extends AiEntry {
  const AiPermissionEntry(this.request);
  final AcpPermissionRequest request;
}

/// agent 的计划清单，每次更新整体替换。
class AiPlanEntry extends AiEntry {
  AiPlanEntry();
  List<AcpPlanItem> items = const [];
}

/// 连接、断开之类的状态提示。
class AiStatusEntry extends AiEntry {
  const AiStatusEntry(this.text);
  final String text;
}

/// 出错的提示（启动失败、握手失败、本轮出错）。
class AiErrorEntry extends AiEntry {
  const AiErrorEntry(this.text);
  final String text;
}

/// 连接一个本机 agent，返回已完成握手的 [AcpClient]。界面用真实进程，测试用假的。
typedef AcpConnector = Future<AcpClient> Function(AcpDetected agent);

/// 一台设备上的一段对话：连接的 agent、会话、以及界面要显示的条目。
class AiConversation extends ChangeNotifier {
  AiConversation(this.nodeId);

  final String nodeId;

  // Draft data is session-owned. It is never serialized or shared between panes.
  String draft = '';

  // History is read-only, scoped to this pane and kept in memory. Tool calls,
  // permission decisions and captured terminal buffers never enter it.
  final _archive = <List<({String text, bool user})>>[];
  List<List<({String text, bool user})>> get archive =>
      List.unmodifiable(_archive);
  void archiveAndDisconnect() {
    if (_busy || _connecting || _disposed) return;
    final messages = <({String text, bool user})>[];
    var remaining = 32000;
    for (final e in _entries.reversed) {
      final text = switch (e) {
        AiUserEntry(:final text) || AiReplyEntry(:final text) => text,
        _ => '',
      };
      if (text.trim().isEmpty) continue;
      final value = text.length > remaining
          ? '${text.substring(0, remaining)}…'
          : text;
      messages.add((text: value, user: e is AiUserEntry));
      remaining -= value.length;
      if (remaining <= 0) break;
    }
    if (messages.isNotEmpty) {
      _archive.insert(0, List.unmodifiable(messages.reversed));
      if (_archive.length > 8) _archive.removeLast();
    }
    final unsent = draft;
    disconnect();
    clearHistory();
    draft = unsent;
  }

  void clearArchive() {
    _archive.clear();
    _changed();
  }

  bool includeOutput = true;
  String? attachment;
  bool attachmentIsSelection = false;
  void attach(String value, {required bool selection}) {
    attachment = value;
    attachmentIsSelection = selection;
    includeOutput = true;
    _changed();
  }

  void useOutput(bool include) {
    includeOutput = include;
    attachment = null;
    attachmentIsSelection = false;
    _changed();
  }

  final List<AiEntry> _entries = [];

  AcpDetected? _agent;
  AcpClient? _client;
  AcpSession? _session;
  StreamSubscription<AcpEvent>? _sub;
  bool _busy = false;
  bool _connecting = false;
  bool _disposed = false;
  Timer? _changeTimer;

  // 本轮在中途被清空：剩下的事件和收尾提示都丢弃，直到下一轮开始。
  bool _turnCleared = false;

  // 当前正在流式写入的条目；收到别的类型的事件时就换一条新的。
  AiReplyEntry? _reply;
  AiThoughtEntry? _thought;
  AiPlanEntry? _plan;
  final Map<String, AiToolEntry> _tools = {};

  /// 只读视图，界面直接遍历。
  List<AiEntry> get entries => UnmodifiableListView(_entries);

  AcpDetected? get agent => _agent;

  /// agent 显示的名字；没有连接时为空。
  String? get agentName => _client?.agentName;

  bool get connected => _session != null;
  bool get connecting => _connecting;

  /// 这一台设备上的提问还在跑。别的设备不受影响。
  bool get busy => _busy;

  /// 连接一个 agent：先断开旧的，再启动新进程、握手、开会话。失败会写一条错误条目。
  Future<void> connect(
    AcpDetected agent, {
    required String cwd,
    required AcpConnector connector,
  }) async {
    if (_connecting || _busy || _disposed) return;
    disconnect();
    _connecting = true;
    _changed();
    AcpClient? client;
    try {
      client = await connector(agent);
      if (_disposed) {
        await client.close();
        return;
      }
      final session = await client.newSession(cwd: cwd);
      if (_disposed) {
        await client.close();
        return;
      }
      _attach(agent, client, session);
      _push(AiStatusEntry('已连接 ${client.agentName}'));
    } on AcpError catch (error) {
      await client?.close();
      _push(AiErrorEntry(error.message));
    } catch (error) {
      await client?.close();
      _push(AiErrorEntry('连接失败：$error'));
    } finally {
      _connecting = false;
      _changed();
    }
  }

  /// 发一条消息。[context] 是附加给 agent 的背景（例如终端屏幕），只发给 agent，不显示在对话里。
  Future<void> send(String text, {String? context}) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || _busy) return;
    final session = _session;
    if (session == null) {
      _push(const AiErrorEntry('还没有连接 agent'));
      return;
    }
    _add(AiUserEntry(trimmed));
    _busy = true;
    _turnCleared = false;
    _reply = null;
    _thought = null;
    _changed();
    try {
      final payload = context == null ? trimmed : '$context\n\n$trimmed';
      final stop = await session.prompt(payload);
      if (_turnCleared) {
        // 已被清空，收尾不再写入。
      } else if (stop == 'cancelled') {
        _push(const AiStatusEntry('已停止'));
      } else if (stop != 'end_turn') {
        _push(AiStatusEntry('本轮结束：$stop'));
      }
    } on AcpError catch (error) {
      if (!_turnCleared) _push(AiErrorEntry(error.message));
    } catch (error) {
      if (!_turnCleared) _push(AiErrorEntry('$error'));
    } finally {
      _busy = false;
      _reply = null;
      _thought = null;
      _changed();
    }
  }

  /// 中止当前这一轮。
  void cancel() => _session?.cancel();

  /// 用户点了某个批准选项。
  void answerPermission(AcpPermissionRequest request, String optionId) {
    request.answer(optionId);
    _changed();
  }

  /// 断开 agent 并杀掉进程。对话内容保留。
  void disconnect() {
    final client = _client;
    if (client == null) return;
    final name = client.agentName;
    _forget();
    _push(AiStatusEntry('已断开 $name'));
    unawaited(client.close());
  }

  /// 清空对话内容，连接保留。还没答的批准一律当作取消，免得 agent 一直等。
  /// 如果正在回答，这一轮也一并停止，剩下的输出不再写进对话。
  void clearHistory() {
    if (_busy) {
      _turnCleared = true;
      _session?.cancel();
    }
    for (final entry in _entries) {
      if (entry is AiPermissionEntry) entry.request.cancel();
    }
    draft = '';
    attachment = null;
    attachmentIsSelection = false;
    _entries.clear();
    _reply = null;
    _thought = null;
    _plan = null;
    _tools.clear();
    _changed();
  }

  void _attach(AcpDetected agent, AcpClient client, AcpSession session) {
    _agent = agent;
    _client = client;
    _session = session;
    _sub = session.events.listen(_onEvent);
    unawaited(
      client.closed.then((reason) {
        // 已经主动断开或换了 agent，就不再提示。
        if (!identical(_client, client)) return;
        _forget();
        _push(AiStatusEntry('连接已断开：$reason'));
      }),
    );
  }

  /// 忘掉当前连接，但不关闭进程（调用方负责）。
  void _forget() {
    _sub?.cancel();
    _sub = null;
    _agent = null;
    _client = null;
    _session = null;
    _reply = null;
    _thought = null;
    _plan = null;
    _tools.clear();
  }

  void _onEvent(AcpEvent event) {
    if (_turnCleared) return;
    var streamingText = false;
    switch (event) {
      case AcpTextChunk(:final text):
        streamingText = true;
        _thought = null;
        var reply = _reply;
        if (reply == null) {
          reply = AiReplyEntry();
          _reply = reply;
          _add(reply);
        }
        reply.text += text;
      case AcpThoughtChunk(:final text):
        streamingText = true;
        _reply = null;
        var thought = _thought;
        if (thought == null) {
          thought = AiThoughtEntry();
          _thought = thought;
          _add(thought);
        }
        thought.text += text;
      case AcpToolUpdate(
        :final toolCallId,
        :final title,
        :final kind,
        :final status,
      ):
        _reply = null;
        _thought = null;
        var tool = _tools[toolCallId];
        if (tool == null) {
          tool = AiToolEntry(toolCallId);
          _tools[toolCallId] = tool;
          _add(tool);
        }
        tool.title = title ?? tool.title;
        tool.kind = kind ?? tool.kind;
        tool.status = status ?? tool.status;
      case AcpPlanEvent(:final items):
        _reply = null;
        _thought = null;
        var plan = _plan;
        if (plan == null) {
          plan = AiPlanEntry();
          _plan = plan;
          _add(plan);
        }
        plan.items = items;
      case AcpPermissionRequest():
        _reply = null;
        _thought = null;
        _add(AiPermissionEntry(event));
    }
    if (streamingText) {
      _changedSoon();
    } else {
      _changed();
    }
  }

  void _add(AiEntry entry) {
    _entries.add(entry);
    final extra = _entries.length - TerminalAiStore.entryLimit;
    if (extra > 0) _entries.removeRange(0, extra);
  }

  void _push(AiEntry entry) {
    _add(entry);
    _changed();
  }

  void _changedSoon() {
    if (_disposed || _changeTimer != null) return;
    _changeTimer = Timer(const Duration(milliseconds: 16), _changed);
  }

  void _changed() {
    _changeTimer?.cancel();
    _changeTimer = null;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _changeTimer?.cancel();
    _archive.clear();
    draft = '';
    attachment = null;
    final client = _client;
    _forget();
    if (client != null) unawaited(client.close());
    super.dispose();
  }
}

/// 每台设备一段对话的容器。终端页持有它：收起 AI 助手、关掉窄屏弹层之后，
/// 再打开看到的还是原来的对话和连接；收起期间到达的回答也会落回这里。
class TerminalAiStore {
  final Map<String, AiConversation> _conversations = {};

  /// 每次对话保留的条目上限；更早的内容整段丢弃，避免长期使用后内存无界增长。
  static const entryLimit = 400;

  AiConversation? peek(String nodeId) => _conversations[nodeId];

  /// 这台设备的对话，没有就新建一段（还没有连接任何 agent）。
  AiConversation conversationFor(String nodeId) =>
      _conversations.putIfAbsent(nodeId, () => AiConversation(nodeId));

  Iterable<AiConversation> get all => _conversations.values;

  /// 清空这台设备的对话内容，连接保留。
  void clear(String nodeId) => _conversations[nodeId]?.clearHistory();

  /// 页面销毁时断开所有 agent、杀掉进程。
  void dispose() {
    for (final conversation in _conversations.values) {
      conversation.dispose();
    }
    _conversations.clear();
  }
}
