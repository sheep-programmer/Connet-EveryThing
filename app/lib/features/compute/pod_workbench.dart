import 'dart:convert';

import 'package:flutter/material.dart';

import '../../core/live_operations.dart';
import '../../core/protocol.dart';
import '../../data/models.dart';
import '../../data/mesh_repository.dart';
import 'share_file.dart';
import '../../design/tokens.dart';
import '../../design/widgets/term.dart';
import 'native_job_dialog.dart';
import 'pod_transfers.dart';

/// Files and compute use the same scoped backend path in FFI, daemon and QUIC modes.
class PodWorkbench extends StatefulWidget {
  const PodWorkbench({
    super.key,
    required this.pod,
    required this.operations,
    this.online = true,
  });
  final Pod pod;
  final LiveOperations operations;
  final bool online;
  @override
  State<PodWorkbench> createState() => _PodWorkbenchState();
}

class _PodWorkbenchState extends State<PodWorkbench> {
  String _path = '';
  String? _error;
  bool _loading = false;
  List<Map<String, dynamic>> _entries = [];
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant PodWorkbench oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pod.id != widget.pod.id) {
      _path = '';
      _entries = [];
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    final result = await widget.operations.query({
      'type': 'files',
      'pod_id': widget.pod.id,
      'path': _path,
    });
    if (!mounted || generation != _generation) return;
    setState(() {
      _loading = false;
      if (result.ok) {
        _entries = [
          for (final e in (result.data as Map)['entries'] as List)
            (e as Map).cast<String, dynamic>(),
        ];
      } else {
        _entries = [];
        _error = result.errorMessage;
      }
    });
  }

  String _child(String name) => _path.isEmpty ? name : '$_path/$name';

  Future<void> _create(bool directory) async {
    final values = await showDialog<Map<String, String>>(
      context: context,
      builder: (_) =>
          _Editor(title: directory ? '新建文件夹' : '新建文本文件', directory: directory),
    );
    if (values == null || !mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    final result = await widget.operations.execute({
      'type': directory ? 'create_directory' : 'write_file',
      'pod_id': widget.pod.id,
      'path': _child(values['name']!),
      if (!directory) 'content': values['content'],
    });
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _loading = false;
        _error = result.errorMessage;
      });
    } else {
      await _load();
    }
  }

  Future<void> _read(Map<String, dynamic> entry) async {
    if (entry['directory'] == true) {
      setState(() => _path = _child(entry['name'] as String));
      await _load();
      return;
    }
    final result = await widget.operations.query({
      'type': 'read_file',
      'pod_id': widget.pod.id,
      'path': _child(entry['name'] as String),
    });
    if (!mounted) return;
    if (!result.ok) {
      setState(() => _error = result.errorMessage);
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(entry['name'] as String),
        content: SizedBox(
          width: 720,
          height: 400,
          child: SingleChildScrollView(
            child: SelectableText((result.data as Map)['content'] as String),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final usable = widget.online && widget.pod.state != PodState.paused;
    final repo = widget.operations is MeshRepository
        ? widget.operations as MeshRepository
        : null;
    final policy = widget.operations.accessFor(widget.pod.nodeId);
    final writable = policy.allows('write');
    final jobs = policy.allows('jobs');
    return TermPanel(
      title: 'WORKSPACE',
      zh: '文件与计算',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!writable || !jobs)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(
                children: [
                  Icon(
                    Icons.shield_outlined,
                    size: 17,
                    color: context.cet.warning,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      [
                        if (!writable) '文件只读',
                        if (!jobs) '任务提交已关闭',
                      ].join('  ·  '),
                    ),
                  ),
                ],
              ),
            ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TermAction(
                '上一级',
                icon: Icons.arrow_upward,
                onTap: _path.isEmpty || _loading
                    ? null
                    : () {
                        final parts = _path.split('/')..removeLast();
                        setState(() => _path = parts.join('/'));
                        _load();
                      },
              ),
              TermAction(
                '刷新文件',
                icon: Icons.refresh,
                onTap: _loading ? null : _load,
              ),
              TermAction(
                '新建文件夹',
                icon: Icons.create_new_folder_outlined,
                onTap: !usable || !writable || _loading
                    ? null
                    : () => _create(true),
              ),
              TermAction(
                '新建文本文件',
                icon: Icons.note_add_outlined,
                onTap: !usable || !writable || _loading
                    ? null
                    : () => _create(false),
              ),
              if (widget.pod.tier == IsolationTier.t1)
                TermAction(
                  '提交 WASM 任务',
                  icon: Icons.play_circle_outline,
                  tone: ActionTone.primary,
                  onTap: !usable || !jobs
                      ? null
                      : () => showDialog<void>(
                          context: context,
                          builder: (_) => _JobComposer(
                            pod: widget.pod,
                            operations: widget.operations,
                          ),
                        ),
                ),
              if (widget.pod.tier == IsolationTier.t2)
                TermAction(
                  '请求 T2 原生任务',
                  icon: Icons.memory,
                  tone: ActionTone.primary,
                  onTap: !usable || !jobs
                      ? null
                      : () => showDialog<void>(
                          context: context,
                          builder: (_) => NativeJobDialog(
                            pod: widget.pod,
                            operations: widget.operations,
                          ),
                        ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          SelectableText(
            'pod://${widget.pod.name}/${_path.isEmpty ? '' : '$_path/'}',
            style: context.text.bodySmall,
          ),
          const SizedBox(height: 8),
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                _error!,
                style: TextStyle(color: context.cet.critical),
              ),
            ),
          if (!_loading && _entries.isEmpty && _error == null)
            const Padding(
              padding: EdgeInsets.all(20),
              child: Text('目录为空，可以新建文件夹或文本文件。'),
            ),
          if (_entries.isNotEmpty)
            SizedBox(
              height: (_entries.length * 42.0).clamp(42, 280),
              child: Material(
                type: MaterialType.transparency,
                child: ListView.builder(
                  itemCount: _entries.length,
                  itemBuilder: (context, index) {
                    final e = _entries[index];
                    return ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      leading: Icon(
                        e['directory'] == true
                            ? Icons.folder_rounded
                            : Icons.description_rounded,
                        size: 18,
                      ),
                      title: Text(
                        e['name'] as String,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            e['directory'] == true ? 'DIR' : '${e['bytes']} B',
                            style: context.text.bodySmall,
                          ),
                          if (repo != null &&
                              e['directory'] != true &&
                              canPublish(repo, widget.pod))
                            IconButton(
                              tooltip: '一次性公网链接',
                              icon: Icon(
                                Icons.add_link_rounded,
                                color: context.cet.brand,
                                size: 19,
                              ),
                              onPressed: () {
                                final path = _child(e['name'] as String);
                                showDialog<void>(
                                  context: context,
                                  builder: (_) => ShareFileDialog(
                                    repo: repo,
                                    pod: widget.pod,
                                    path: path,
                                    size: e['bytes'] as int,
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                      onTap: _loading ? null : () => _read(e),
                    );
                  },
                ),
              ),
            ),
          const SizedBox(height: 10),
          Text(
            '文本编辑器以 UTF-8 保存，每个文本文件最多 256 KiB；同名文件不会被覆盖。WASM 只能读取任务中声明的输入文件。',
            style: context.text.bodySmall,
          ),
          PodTransfers(
            podId: widget.pod.id,
            nodeId: widget.pod.nodeId,
            operations: widget.operations,
            online: widget.online,
          ),
        ],
      ),
    );
  }
}

class _Editor extends StatefulWidget {
  const _Editor({required this.title, required this.directory});
  final String title;
  final bool directory;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  final _name = TextEditingController();
  final _content = TextEditingController();
  String? _error;
  @override
  void dispose() {
    _name.dispose();
    _content.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        RegExp(r'[/\\:\x00]').hasMatch(name)) {
      setState(() => _error = '请输入一个文件名，不包含路径或特殊分隔符');
      return;
    }
    if (utf8.encode(_content.text).length > 256 * 1024) {
      setState(() => _error = '内容超过 256 KiB');
      return;
    }
    Navigator.pop(context, {'name': name, 'content': _content.text});
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 640,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _name,
              autofocus: true,
              maxLength: 180,
              decoration: const InputDecoration(labelText: '名称'),
            ),
            if (!widget.directory)
              TextField(
                controller: _content,
                minLines: 6,
                maxLines: 14,
                maxLength: 262144,
                decoration: const InputDecoration(labelText: 'UTF-8 内容'),
              ),
            if (_error != null)
              Text(_error!, style: TextStyle(color: context.cet.critical)),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _save, child: const Text('创建')),
    ],
  );
}

class _JobComposer extends StatefulWidget {
  const _JobComposer({required this.pod, required this.operations});
  final Pod pod;
  final LiveOperations operations;
  @override
  State<_JobComposer> createState() => _JobComposerState();
}

class _JobComposerState extends State<_JobComposer> {
  final _name = TextEditingController(text: 'compute-42');
  final _module = TextEditingController(
    text: '(module\n  (func (export "run") (result i64)\n    i64.const 6\n    i64.const 7\n    i64.mul))',
  );
  final _export = TextEditingController(text: 'run');
  final _fuel = TextEditingController(text: '1000000');
  final _memory = TextEditingController(text: '16');
  final _inputs = TextEditingController();
  final _artifact = TextEditingController(text: '0');
  bool _busy = false;
  String? _error;
  @override
  void dispose() {
    for (final c in [
      _name,
      _module,
      _export,
      _fuel,
      _memory,
      _inputs,
      _artifact,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    final fuel = int.tryParse(_fuel.text);
    final memory = int.tryParse(_memory.text);
    final artifactLimit = int.tryParse(_artifact.text);
    final inputs = <Map<String, Object>>[];
    for (final raw in _inputs.text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final separator = line.lastIndexOf('=');
      final path = separator < 1 ? '' : line.substring(0, separator).trim();
      final maxBytes = separator < 1
          ? null
          : int.tryParse(line.substring(separator + 1).trim());
      if (path.isEmpty ||
          maxBytes == null ||
          maxBytes < 1 ||
          maxBytes > 1048576) {
        setState(() => _error = '输入文件格式应为 Pod 相对路径=最大字节数（1–1048576）');
        return;
      }
      inputs.add({'path': path, 'max_bytes': maxBytes});
    }
    if (_name.text.trim().isEmpty ||
        _export.text.trim().isEmpty ||
        fuel == null ||
        fuel < 1 ||
        fuel > 10000000 ||
        memory == null ||
        memory < 1 ||
        memory > 64 ||
        artifactLimit == null ||
        artifactLimit < 0 ||
        artifactLimit > 1048576 ||
        inputs.length > 16 ||
        utf8.encode(_module.text).length > 65536) {
      setState(() => _error = '请检查名称、资源范围及输入数量；WAT 最多 64 KiB');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.operations.execute({
      'type': 'submit_job',
      'pod_id': widget.pod.id,
      'name': _name.text.trim(),
      'spec': {
        'module': _module.text,
        'export': _export.text.trim(),
        'fuel': fuel,
        'memory_mb': memory,
        'inputs': inputs,
        'artifact_limit_bytes': artifactLimit,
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
    final id = (result.data as Map)['job_id'] as String;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.pop(context);
    // The task row exposes result refresh; submitting never claims completion.
    messenger.showSnackBar(SnackBar(content: Text('任务已排队：$id')));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('提交 WASM 任务'),
    content: SizedBox(
      width: 680,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _name,
              maxLength: 80,
              decoration: const InputDecoration(labelText: '任务名称'),
            ),
            TextField(
              controller: _module,
              minLines: 6,
              maxLines: 12,
              maxLength: 65536,
              decoration: const InputDecoration(labelText: 'WAT 模块 · 无宿主导入'),
            ),
            TextField(
              controller: _export,
              decoration: const InputDecoration(labelText: '导出函数 · () → i64'),
            ),
            TextField(
              controller: _fuel,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'Fuel · 1–10000000'),
            ),
            TextField(
              controller: _memory,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '线性内存 MiB · 1–64'),
            ),
            TextField(
              controller: _inputs,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(
                labelText: '显式输入 · 每行 Pod相对路径=最大字节数',
                hintText: 'inputs/data.bin=65536',
                helperText: '最多 16 个，合计最多 4 MiB；空白表示无文件输入',
              ),
            ),
            TextField(
              controller: _artifact,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '产物缓冲区字节数 · 0–1048576',
                helperText: 'WASM 通过 cet.artifact_write 追加写入，结果以 base64 返回',
              ),
            ),
            if (_error != null)
              Text(_error!, style: TextStyle(color: context.cet.critical)),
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
        child: Text(_busy ? '正在提交…' : '提交计算'),
      ),
    ],
  );
}

Future<void> showJobOutput(
  BuildContext context,
  LiveOperations operations,
  String id,
) => showDialog<void>(
  context: context,
  builder: (_) => _Output(operations: operations, id: id),
);

class _Output extends StatefulWidget {
  const _Output({required this.operations, required this.id});
  final LiveOperations operations;
  final String id;
  @override
  State<_Output> createState() => _OutputState();
}

class _OutputState extends State<_Output> {
  late Future<CmdResult> _result = _load();
  Future<CmdResult> _load() =>
      widget.operations.query({'type': 'job_output', 'job_id': widget.id});
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('任务结果 · ${widget.id}'),
    content: SizedBox(
      width: 640,
      height: 320,
      child: FutureBuilder<CmdResult>(
        future: _result,
        builder: (ctx, s) {
          if (s.hasError) return const Text('结果查询失败，请刷新重试');
          if (!s.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final result = s.data!;
          return SingleChildScrollView(
            child: SelectableText(
              result.ok
                  ? const JsonEncoder.withIndent('  ').convert(result.data)
                  : result.errorMessage ?? '读取失败',
            ),
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => setState(() => _result = _load()),
        child: const Text('刷新结果'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}
