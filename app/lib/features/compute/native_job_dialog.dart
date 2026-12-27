import 'dart:convert';

import 'package:flutter/material.dart';

import '../../core/live_operations.dart';
import '../../data/models.dart';
import '../../design/tokens.dart';

/// An approval request, never an implicit permission to execute host commands.
class NativeJobDialog extends StatefulWidget {
  const NativeJobDialog({
    super.key,
    required this.pod,
    required this.operations,
  });
  final Pod pod;
  final LiveOperations operations;

  @override
  State<NativeJobDialog> createState() => _NativeJobDialogState();
}

class _NativeJobDialogState extends State<NativeJobDialog> {
  final _name = TextEditingController(text: 'native-task');
  final _program = TextEditingController(text: '/bin/echo');
  final _args = TextEditingController(text: '["Hello from T2"]');
  final _timeout = TextEditingController(text: '30');
  final _memory = TextEditingController(text: '128');
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final controller in [_name, _program, _args, _timeout, _memory]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    List<String> args;
    try {
      final value = jsonDecode(_args.text);
      if (value is! List || value.any((v) => v is! String)) {
        throw const FormatException();
      }
      args = value.cast<String>();
    } catch (_) {
      setState(() => _error = '参数必须是 JSON 字符串数组，例如 ["hello", "world"]');
      return;
    }
    final timeout = int.tryParse(_timeout.text);
    final memory = int.tryParse(_memory.text);
    if (_name.text.trim().isEmpty ||
        _name.text.trim().length > 80 ||
        !RegExp(r'^/(usr/)?bin/[^/\x00]+$').hasMatch(_program.text.trim()) ||
        args.length > 128 ||
        args.any((v) => utf8.encode(v).length > 8192 || v.contains('\x00')) ||
        args.fold<int>(0, (n, v) => n + utf8.encode(v).length) > 32768 ||
        timeout == null ||
        timeout < 1 ||
        timeout > 300 ||
        memory == null ||
        memory < 64 ||
        memory > 1024) {
      setState(() => _error = '请检查程序路径、名称和资源范围；参数总计最多 32 KiB');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.operations.execute({
      'type': 'submit_native_job',
      'pod_id': widget.pod.id,
      'name': _name.text.trim(),
      'spec': {
        'program': _program.text.trim(),
        'args': args,
        'env': <String, String>{},
        'timeout_s': timeout,
        'memory_mb': memory,
        'network': 'none',
      },
    });
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _busy = false;
        _error = result.errorMessage;
      });
      return;
    }
    final id = (result.data as Map)['approval_id'];
    final messenger = ScaffoldMessenger.of(context);
    Navigator.pop(context);
    messenger.showSnackBar(SnackBar(content: Text('等待目标设备本机审批：$id')));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('T2 · 请求原生计算'),
    content: SizedBox(
      width: 680,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '隔离执行 / 网络关闭 / 每次审批',
              style: TextStyle(color: context.cet.warning),
            ),
            const SizedBox(height: 8),
            const Text('工作目录为当前 Pod。仅运行单进程任务；程序需位于 /bin 或 /usr/bin。参数按数组传递。'),
            const SizedBox(height: 12),
            TextField(
              controller: _name,
              maxLength: 80,
              decoration: const InputDecoration(labelText: '任务名称'),
            ),
            TextField(
              controller: _program,
              decoration: const InputDecoration(labelText: '程序绝对路径'),
            ),
            TextField(
              controller: _args,
              minLines: 3,
              maxLines: 8,
              decoration: const InputDecoration(labelText: '参数 · JSON 字符串数组'),
            ),
            TextField(
              controller: _timeout,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '超时秒数 · 1–300'),
            ),
            TextField(
              controller: _memory,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '内存预算 MiB · 64–1024',
              ),
            ),
            const SizedBox(height: 12),
            const Text('内存和目录总量由看门狗监控，可能短暂超额；单文件另有限额。完整隔离限制见 Pod 详情。'),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: TextStyle(color: context.cet.critical),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(_busy ? '正在请求…' : '请求本机审批'),
      ),
    ],
  );
}
