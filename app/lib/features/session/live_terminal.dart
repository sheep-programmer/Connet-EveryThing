import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/term.dart';

class LiveTerminal extends StatefulWidget {
  const LiveTerminal({
    super.key,
    required this.nodeId,
    required this.operations,
  });

  final String nodeId;
  final LiveOperations operations;

  @override
  State<LiveTerminal> createState() => _LiveTerminalState();
}

class _LiveTerminalState extends State<LiveTerminal> {
  final _program = TextEditingController(text: '/bin/sh');
  final _args = TextEditingController();
  final _cwd = TextEditingController();
  final _input = TextEditingController();
  final _output = ScrollController();
  final _knownSessions = <String>{};

  Timer? _timer;
  String? _sessionId;
  String? _approvalId;
  String? _error;
  String _status = '未连接';

  /// 按行保存输出，视图用 ListView.builder 惰性布局；否则每次轮询都要对
  /// 数百 KB 的整段文字重新排版。
  final _lines = <String>[''];
  int _lineChars = 0;
  List<Map<String, dynamic>> _sessions = const [];
  bool _busy = false;
  bool _polling = false;
  bool _closed = false;

  /// 最多保留的行数与字符数，防止长时间运行的会话吃满内存。
  static const _maxLines = 2000;
  static const _maxChars = 256 * 1024;

  /// 页面被其它路由盖住时暂停轮询，回来后下一拍自动恢复。
  bool get _visible {
    if (!mounted) return false;
    return ModalRoute.of(context)?.isCurrent ?? true;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_refreshSessions());
    _timer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (_closed || !_visible) return;
      if (_sessionId != null && !_polling) {
        unawaited(_readOutput());
      } else if (_approvalId != null && !_polling) {
        unawaited(_refreshSessions());
      }
    });
  }

  @override
  void dispose() {
    _closed = true;
    _timer?.cancel();
    final session = _sessionId;
    if (session != null) {
      unawaited(
        widget.operations.execute({
          'type': 'terminal_close',
          '_node_id': widget.nodeId,
          'request': {'session_id': session},
        }),
      );
    }
    _program.dispose();
    _args.dispose();
    _cwd.dispose();
    _input.dispose();
    _output.dispose();
    super.dispose();
  }

  Map<String, Object?> _routed(Map<String, Object?> value) => {
    '_node_id': widget.nodeId,
    ...value,
  };

  void _showError(CmdResult result, [String? fallback]) {
    if (!mounted) return;
    setState(() {
      _error = result.errorMessage ?? fallback ?? '操作失败';
      _busy = false;
    });
  }

  Future<void> _open() async {
    final program = _program.text.trim();
    if (program.isEmpty) {
      setState(() => _error = '程序路径不能为空');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = '正在请求宿主审批';
    });
    final result = await widget.operations.execute(
      _routed({
        'type': 'terminal_open',
        'spec': {
          'program': program,
          'args': _args.text
              .split('\n')
              .map((arg) => arg.trim())
              .where((arg) => arg.isNotEmpty)
              .toList(),
          if (_cwd.text.trim().isNotEmpty) 'cwd': _cwd.text.trim(),
          'cols': 100,
          'rows': 30,
        },
      }),
    );
    if (!mounted) return;
    if (!result.ok) {
      _showError(result);
      return;
    }
    final data = result.data;
    final session = data is Map ? data['session_id'] : null;
    final approval = data is Map ? data['approval_id'] : null;
    setState(() {
      _busy = false;
      if (session is String) {
        _attach(session);
      } else if (approval is String) {
        _approvalId = approval;
        _status = '等待宿主所有者批准';
      } else {
        _error = '核心没有返回会话或审批标识';
        _status = '未连接';
      }
    });
  }

  Future<void> _refreshSessions() async {
    if (_closed || _polling) return;
    _polling = true;
    try {
      final result = await widget.operations.query(
        _routed({'type': 'terminal_list'}),
      );
      if (!mounted) return;
      if (!result.ok) {
        if (_approvalId != null) _showError(result);
        return;
      }
      final data = result.data;
      final raw = data is Map ? data['sessions'] : null;
      final sessions = <Map<String, dynamic>>[
        if (raw is List)
          for (final item in raw)
            if (item is Map) item.cast<String, dynamic>(),
      ];
      final current = sessions
          .map((session) => session['session_id'])
          .whereType<String>()
          .toSet();
      String? attach;
      if (_approvalId != null) {
        for (final id in current.difference(_knownSessions)) {
          attach = id;
          break;
        }
      }
      setState(() {
        _sessions = sessions;
        _knownSessions
          ..clear()
          ..addAll(current);
        if (attach != null) _attach(attach);
      });
    } finally {
      _polling = false;
    }
  }

  void _attach(String session) {
    _sessionId = session;
    _approvalId = null;
    _status = '已连接 · 宿主权限';
    _error = null;
    _resetTranscript('终端 $session 已建立。输出与文件内容均按不可信数据处理。');
  }

  void _resetTranscript(String first) {
    _lines
      ..clear()
      ..add(first);
    _lineChars = first.length;
  }

  Future<void> _readOutput() async {
    final session = _sessionId;
    if (_closed || _polling || session == null) return;
    _polling = true;
    try {
      final result = await widget.operations.query(
        _routed({
          'type': 'terminal_read',
          'request': {'session_id': session, 'max_bytes': 65536},
        }),
      );
      if (!mounted) return;
      if (!result.ok) {
        final code = result.errorCode;
        if (code == 'forbidden' ||
            code == 'unauthorized' ||
            code == 'recalled') {
          setState(() {
            _sessionId = null;
            _status = '会话已断开';
            _error = result.errorMessage;
          });
        }
        return;
      }
      final data = result.data;
      final encoded = data is Map ? data['data_base64'] : null;
      final status = data is Map ? data['status'] : null;
      if (encoded is String && encoded.isNotEmpty) {
        final text = utf8.decode(base64Decode(encoded), allowMalformed: true);
        _append(text);
      }
      if (status is Map && status['state'] != 'running' && mounted) {
        setState(() => _status = '进程已结束 · ${status['state']}');
      }
    } finally {
      _polling = false;
    }
  }

  void _append(String value) {
    final clean = value
        .replaceAll(RegExp(r'\x1B(?:[@-Z\\-_]|\[[0-?]*[ -/]*[@-~])'), '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    if (clean.isEmpty || !mounted) return;
    setState(() {
      final parts = clean.split('\n');
      _lineChars += clean.length;
      _lines[_lines.length - 1] += parts.first;
      for (var i = 1; i < parts.length; i++) {
        _lines.add(parts[i]);
      }
      while (_lines.length > _maxLines ||
          (_lineChars > _maxChars && _lines.length > 1)) {
        final removed = _lines.removeAt(0);
        _lineChars -= removed.length + 1;
      }
    });
    _scrollToEnd();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_output.hasClients) return;
      _output.jumpTo(_output.position.maxScrollExtent);
    });
  }

  Future<void> _write(List<int> bytes) async {
    final session = _sessionId;
    if (session == null) return;
    final result = await widget.operations.execute(
      _routed({
        'type': 'terminal_write',
        'request': {'session_id': session, 'data_base64': base64Encode(bytes)},
      }),
    );
    if (!result.ok) _showError(result);
  }

  Future<void> _close() async {
    final session = _sessionId;
    if (session == null) return;
    setState(() => _busy = true);
    final result = await widget.operations.execute(
      _routed({
        'type': 'terminal_close',
        'request': {'session_id': session},
      }),
    );
    if (!mounted) return;
    if (!result.ok) {
      _showError(result);
      return;
    }
    setState(() {
      _sessionId = null;
      _busy = false;
      _status = '已断开';
      _resetTranscript('');
    });
    await _refreshSessions();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final mono = monoStyle(context, size: 13, color: const Color(0xFFD7D6D0));
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF151514),
        border: Border.all(color: c.borderSubtle),
      ),
      child: _sessionId != null
          ? _terminalView(mono)
          : _approvalId != null
          ? _approvalView()
          : _openView(),
    );
  }

  Widget _openView() {
    return ListView(
      children: [
        Text('打开宿主终端', style: context.text.titleLarge),
        const SizedBox(height: 6),
        const Text('程序和参数不经过 shell 拼接。每次打开都需要目标设备所有者进行 L3 审批。'),
        const SizedBox(height: 16),
        TextField(
          key: const ValueKey('terminal-program'),
          controller: _program,
          decoration: const InputDecoration(labelText: '程序绝对路径'),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('terminal-args'),
          controller: _args,
          maxLines: 3,
          decoration: const InputDecoration(labelText: 'argv（每行一个参数，可留空）'),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('terminal-cwd'),
          controller: _cwd,
          decoration: const InputDecoration(labelText: '工作目录（可选绝对路径）'),
        ),
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            TermAction(
              _busy ? '正在请求…' : '请求打开终端',
              key: const ValueKey('terminal-open'),
              tone: ActionTone.primary,
              onTap: _busy ? null : _open,
            ),
            TermAction('刷新会话', onTap: _refreshSessions),
          ],
        ),
        if (_sessions.isNotEmpty) ...[
          const SizedBox(height: 18),
          Text('可恢复的自有会话', style: context.text.labelLarge),
          const SizedBox(height: 8),
          for (final session in _sessions)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text('终端 ${session['session_id']}'),
              subtitle: Text(
                '${(session['status'] as Map?)?['state'] ?? '未知'}',
              ),
              trailing: TermAction(
                '接入',
                onTap: () => setState(() {
                  _attach(session['session_id'] as String);
                }),
              ),
            ),
        ],
        if (_error != null) _errorView(),
      ],
    );
  }

  Widget _approvalView() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('等待宿主审批', style: context.text.headlineSmall),
            const SizedBox(height: 10),
            SelectableText('审批 ID：$_approvalId'),
            const SizedBox(height: 8),
            const Text(
              '请在目标设备的活动页批准，或由宿主所有者执行 cet approve <审批 ID>。批准后会话会自动出现在这里。',
            ),
            const SizedBox(height: 12),
            TermAction('取消等待', onTap: () => setState(() => _approvalId = null)),
            if (_error != null) _errorView(),
          ],
        ),
      ),
    );
  }

  Widget _terminalView(TextStyle mono) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '$_sessionId · $_status',
                overflow: TextOverflow.ellipsis,
                style: context.text.labelMedium,
              ),
            ),
            TermAction('Ctrl-C', onTap: () => _write(const [3])),
            const SizedBox(width: 6),
            TermAction('关闭', onTap: _busy ? null : _close),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            color: Colors.black26,
            child: SelectionArea(
              child: ListView.builder(
                key: const ValueKey('terminal-output'),
                controller: _output,
                itemCount: _lines.length,
                itemBuilder: (context, index) => Text(
                  // 空行也要占一行高度。
                  _lines[index].isEmpty ? ' ' : _lines[index],
                  style: mono,
                ),
              ),
            ),
          ),
        ),
        if (_error != null) _errorView(),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('terminal-input'),
                controller: _input,
                autofocus: true,
                style: mono,
                decoration: const InputDecoration(
                  hintText: '输入后按 Enter 发送到 PTY',
                  isCollapsed: true,
                ),
                onSubmitted: (value) {
                  _input.clear();
                  unawaited(_write(utf8.encode('$value\n')));
                },
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _errorView() {
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(
        _error!,
        style: context.text.bodySmall?.copyWith(color: context.cet.critical),
      ),
    );
  }
}
