import 'dart:convert';

import 'package:flutter/material.dart';

import '../../core/cluster_operations.dart';
import '../../core/local_file_read.dart';
import '../../design/tokens.dart';

/// 导入一个已签名的模型清单及其内容寻址对象。
///
/// 清单文件从本机读取（控制 RPC 接收字节），对象目录由运行核心的那台机器
/// 解析：本机核心就是本机路径，daemon / QUIC 节点则是那台节点上的路径。
/// 签名与分片校验全部在 Rust 核心完成，界面不做“看起来成功”的假导入。
Future<ModelImportResult?> showModelImportDialog(
  BuildContext context, {
  required ClusterOperations cluster,
}) => showDialog<ModelImportResult>(
  context: context,
  builder: (_) => _ModelImportDialog(cluster: cluster),
);

class _ModelImportDialog extends StatefulWidget {
  const _ModelImportDialog({required this.cluster});
  final ClusterOperations cluster;

  @override
  State<_ModelImportDialog> createState() => _ModelImportDialogState();
}

class _ModelImportDialogState extends State<_ModelImportDialog> {
  final _manifest = TextEditingController();
  final _objects = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _manifest.dispose();
    _objects.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final manifestProblem = absolutePathProblem(_manifest.text, '签名清单文件');
    final objectProblem = absolutePathProblem(_objects.text, '对象目录');
    final problem = manifestProblem ?? objectProblem;
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });

    final file = await readLocalModelManifest(_manifest.text);
    if (!mounted) return;
    if (!file.ok) {
      setState(() {
        _busy = false;
        _error = file.error;
      });
      return;
    }
    final bytes = file.bytes!;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) {
        throw const FormatException();
      }
    } on Object {
      setState(() {
        _busy = false;
        _error = '清单不是有效的 JSON 对象；请选择 cet-model 生成的签名清单';
      });
      return;
    }

    try {
      final result = await widget.cluster.importModel(
        manifest: bytes,
        objectRoot: _objects.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(result);
    } on ClusterError catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error.message;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '导入失败：$error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return AlertDialog(
      title: const Text('导入模型'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '导入已签名的模型清单与对应的分片对象。签名在核心校验；'
                '界面上传的是清单文件本身，权重仍留在对象目录里。',
                style: context.text.bodyMedium,
              ),
              const SizedBox(height: 14),
              TextField(
                key: const ValueKey('model-import-manifest'),
                controller: _manifest,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: '签名清单文件（本机绝对路径）',
                  hintText: '/private/models/model.manifest.json',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('model-import-objects'),
                controller: _objects,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: '对象目录（核心所在机器的绝对路径）',
                  hintText: '/var/lib/cet/models/objects',
                ),
              ),
              const SizedBox(height: 10),
              Text(
                '对象目录必须包含清单里每个 shard 的内容寻址文件。'
                '本机核心使用本机路径；远程节点使用该节点上的路径。'
                '清单上限 512 KiB，更大的清单请用 CLI 或 MCP 导入。',
                style: context.text.bodySmall?.copyWith(color: c.textMuted),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  key: const ValueKey('model-import-error'),
                  style: context.text.bodySmall?.copyWith(color: c.critical),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('model-import-submit'),
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('导入'),
        ),
      ],
    );
  }
}
