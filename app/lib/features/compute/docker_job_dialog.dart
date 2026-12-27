import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../design/tokens.dart';
import '../../services/docker_host.dart';

class DockerJobDialog extends StatefulWidget {
  const DockerJobDialog({super.key, required this.host, required this.large});
  final DockerHost host;
  final bool large;
  @override
  State<DockerJobDialog> createState() => _DockerJobDialogState();
}

class _DockerJobDialogState extends State<DockerJobDialog> {
  final editor = TextEditingController(
    text: r'''set -eu
printf 'Workspace    %s\n' "$PWD"
printf 'User ID      %s\n' "$(id -u)"
printf 'Network      %s\n' "$(ls /sys/class/net)"
printf 'CET sandbox\n' > sample.txt
wc -c sample.txt''',
  );
  bool running = false;
  String? error;
  ({int code, String output, int elapsedMs})? result;

  @override
  void dispose() {
    editor.dispose();
    super.dispose();
  }

  Future<void> run() async {
    if (running) return;
    setState(() {
      running = true;
      error = null;
      result = null;
    });
    try {
      result = await widget.host.runScript(editor.text, large: widget.large);
    } on DockerFailure catch (e) {
      error = e.message;
    } catch (_) {
      error = '执行失败，请确认 Docker 引擎可用。';
    }
    if (mounted) setState(() => running = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final r = result;
    final ok = r?.code == 0;
    final mono = TextStyle(
      fontFamily: 'JetBrainsMono',
      fontSize: 13.5,
      height: 1.5,
      color: c.textPrimary,
    );
    return Dialog(
      insetPadding: const EdgeInsets.all(14),
      backgroundColor: c.surfaceRaised,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 700),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    foregroundColor: c.brand,
                    backgroundColor: c.brandSoft,
                    child: const Icon(Icons.terminal_rounded),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('一次性任务', style: context.text.titleLarge),
                        Text(
                          '${DockerHost.image}   /   ${widget.large ? '1 核 · 256 MiB' : '0.5 核 · 64 MiB'}',
                          style: context.text.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭任务窗口',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              TextField(
                controller: editor,
                enabled: !running,
                minLines: 6,
                maxLines: 12,
                style: mono,
                keyboardType: TextInputType.multiline,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: '/bin/sh  ·  /work',
                  filled: true,
                  fillColor: c.surfaceSunken,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.lock_outline, size: 17, color: c.good),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '仅在新容器中运行，不挂载本机目录。最长 15 秒，退出即清理文件。关闭窗口不会中止已提交的脚本。',
                      style: context.text.bodySmall?.copyWith(
                        color: c.textSecondary,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
              if (running)
                const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: LinearProgressIndicator(),
                ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(error!, style: TextStyle(color: c.critical)),
                ),
              if (r != null) ...[
                const SizedBox(height: 16),
                Container(
                  decoration: BoxDecoration(
                    color: c.surfaceSunken,
                    border: Border.all(color: c.borderSubtle),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  padding: const EdgeInsets.fromLTRB(14, 6, 8, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(
                            ok
                                ? Icons.check_circle_outline
                                : Icons.error_outline,
                            color: ok ? c.good : c.critical,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '退出码 ${r.code}  ·  ${r.elapsedMs} ms',
                              style: context.text.labelLarge,
                            ),
                          ),
                          IconButton(
                            tooltip: '复制输出',
                            onPressed: () => Clipboard.setData(
                              ClipboardData(text: r.output),
                            ),
                            icon: const Icon(Icons.copy_rounded, size: 17),
                          ),
                        ],
                      ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 205),
                        child: SingleChildScrollView(
                          child: SelectableText(
                            r.output.isEmpty ? '没有输出' : r.output,
                            style: mono.copyWith(
                              color: ok ? c.good : c.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  key: const ValueKey('docker-job-run'),
                  onPressed: running ? null : run,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(
                    running
                        ? '执行中…'
                        : r == null
                        ? '执行脚本'
                        : '再次运行',
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
