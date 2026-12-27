import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/core_dir.dart';
import '../../services/access_desk.dart';
import '../../services/desk_peer.dart';
import '../../design/tokens.dart';
import '../terminal/direct/panels.dart';

class AccessPanel extends StatefulWidget {
  const AccessPanel({super.key});
  @override
  State<AccessPanel> createState() => _AccessPanelState();
}

class _AccessPanelState extends State<AccessPanel> {
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: accessDesk,
    builder: (context, _) {
      final desk = accessDesk;
      return DetailTile(
        '本机接入中心',
        desk.running
            ? '${desk.roots.length} 个目录 · ${desk.remaining.inMinutes} 分钟后关闭'
            : '临时密钥 · 多目录授权 · 文本脱敏',
        Icons.hub_rounded,
        actions: const [Icon(Icons.chevron_right_rounded)],
        onTap: () => showDialog<void>(
          context: context,
          builder: (_) => const AccessForm(),
        ),
      );
    },
  );
}

class AccessForm extends StatefulWidget {
  const AccessForm({super.key});
  @override
  State<AccessForm> createState() => _Form();
}

class _Form extends State<AccessForm> {
  final desk = accessDesk;
  final choices = <DeskRoot>[];
  int minutes = 30;
  String message = '';
  bool connecting = false;
  Future<void> connectPeer() async {
    final before = desk.bearer;
    final endpoint = await inputValue(
      context,
      '本机上游 MCP',
      hint: 'http://127.0.0.1:端口/mcp',
    );
    if (endpoint == null || !mounted) return;
    final alias = await inputValue(context, '工具前缀', hint: '小写字母和数字');
    if (alias == null || !mounted) return;
    final key = await inputValue(context, '上游密钥（按需填写）', secure: true);
    if (key == null || !mounted) return;
    setState(() => connecting = true);
    DeskPeer? candidate;
    try {
      final peer = candidate = DeskPeer(
        alias.trim(),
        Uri.parse(endpoint.trim()),
        key: key,
      );
      if (peer.uri.port == Uri.parse(desk.origin).port) {
        throw const FormatException('不能接入自身');
      }
      await peer.discover();
      if (peer.offered.isEmpty) throw StateError('对方没有声明可用的只读工具');
      if (!mounted) return;
      final selected = <String>{};
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (context, refresh) => AlertDialog(
            title: Text('选择 ${peer.alias} 的工具'),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('只读由上游自行声明。请仅接入可信服务，勾选后当前密钥将失效。'),
                    for (final n in peer.offered)
                      CheckboxListTile(
                        value: selected.contains(n),
                        title: Text(n),
                        onChanged: (v) => refresh(() {
                          if (v == true) {
                            selected.add(n);
                          } else {
                            selected.remove(n);
                          }
                        }),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () => Navigator.pop(ctx, true),
                child: const Text('授权所选工具'),
              ),
            ],
          ),
        ),
      );
      if (ok != true || !mounted || desk.bearer != before) return;
      desk.addPeer(peer, selected);
      candidate = null;
      message = '上游已接入，请重新复制接入配置';
    } catch (_) {
      message = '未能接入。请检查服务、前缀、密钥及只读声明。';
    } finally {
      candidate?.close();
      if (mounted) setState(() => connecting = false);
    }
  }

  Future<void> add() async {
    final mobile = Platform.isAndroid || Platform.isIOS;
    String? path;
    if (mobile) {
      final root = defaultCoreDataDir();
      if (root == null) return;
      path = (await Directory(
        '${Directory(root).parent.path}/shared',
      ).create(recursive: true)).path;
    } else {
      path = await inputValue(
        context,
        '授权项目目录',
        hint: '选择单独目录的绝对路径',
        action: '添加',
      );
    }
    if (path == null || path.trim().isEmpty || !mounted) return;
    final location = path.trim();
    if (choices.any((v) => v.path == location)) return;
    int next = 1;
    while (choices.any((v) => v.name == 'work$next')) {
      next++;
    }
    setState(
      () => choices.add((name: 'work$next', path: location, create: false)),
    );
  }

  Future<void> copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => message = '$label已复制');
  }

  Future<void> start() async {
    try {
      await desk.start(choices.toList(), ttl: Duration(minutes: minutes));
      if (mounted) setState(() => message = '');
    } catch (e) {
      if (mounted) {
        setState(
          () => message = e is StateError ? e.message : '启动失败，请检查核心版本和目录权限',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: desk,
    builder: (context, _) {
      final c = context.cet,
          on = desk.running,
          active = desk.running ? desk.roots : choices;
      final left = desk.remaining.inSeconds;
      return DeskDialog(
        title: '本机接入中心',
        subtitle: '只接受本机请求 · 退出应用时停止',
        icon: Icons.hub_rounded,
        width: 740,
        height: 680,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: c.brand.withValues(alpha: .08),
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: c.brand.withValues(alpha: .4)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        on
                            ? Icons.lock_clock_rounded
                            : Icons.lock_outline_rounded,
                        color: c.brand,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          on
                              ? '已连接 · ${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}'
                              : '服务已关闭',
                          style: context.text.titleMedium,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (on) ...[
                    SelectableText('${desk.origin}/mcp'),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          icon: const Icon(Icons.key_rounded, size: 17),
                          label: const Text('复制临时密钥'),
                          onPressed: () => copy(desk.bearer, '密钥'),
                        ),
                        OutlinedButton(
                          onPressed: () =>
                              copy('${desk.origin}/admin', '浏览器地址'),
                          child: const Text('复制管理台地址'),
                        ),
                        OutlinedButton(
                          onPressed: () => copy(desk.config, '含密钥的客户端配置'),
                          child: const Text('复制接入配置'),
                        ),
                        OutlinedButton(
                          onPressed: () {
                            desk.rotate();
                            setState(() => message = '旧密钥已失效');
                          },
                          child: const Text('轮换密钥'),
                        ),
                        OutlinedButton(
                          onPressed: desk.stop,
                          child: const Text('立即关闭'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    const Text('粘贴到浏览器打开管理台，再输入密钥。客户端配置包含临时密钥，请勿转发。'),
                  ] else ...[
                    const Text('先添加工作目录。只读是默认权限，开启新建后也不能覆盖已有文件。'),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final m in [15, 30, 60, 120])
                          ChoiceChip(
                            label: Text('$m 分钟'),
                            selected: m == minutes,
                            onSelected: desk.starting
                                ? null
                                : (_) => setState(() => minutes = m),
                          ),
                        FilledButton.icon(
                          key: const ValueKey('desk-start'),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: const Text('启动'),
                          onPressed: choices.isEmpty || desk.starting
                              ? null
                              : start,
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            if (message.isNotEmpty) InlineAlert(message),
            if (!on)
              DetailTile(
                '添加授权目录',
                Platform.isAndroid || Platform.isIOS
                    ? '使用应用的独立共享目录'
                    : '最多 8 个 · 文件路径仅对本机展示',
                Icons.create_new_folder_outlined,
                onTap: choices.length == 8 || desk.starting ? null : add,
              ),
            for (final r in active)
              DetailTile(
                '${r.name} · ${r.create ? "可新建" : "只读"}',
                r.path,
                Icons.folder_outlined,
                actions: [
                  if (!on)
                    Switch(
                      value: r.create,
                      onChanged: desk.starting
                          ? null
                          : (v) => setState(
                              () => choices[choices.indexOf(r)] = (
                                name: r.name,
                                path: r.path,
                                create: v,
                              ),
                            ),
                    ),
                  IconButton(
                    tooltip: '移除授权',
                    onPressed: desk.starting
                        ? null
                        : () async {
                            if (on) await desk.revoke(r.name);
                            if (mounted) setState(() => choices.remove(r));
                          },
                    icon: const Icon(Icons.remove_circle_outline_rounded),
                  ),
                ],
              ),
            const InlineAlert(
              '仅提供目录、搜索、技能清单和 256 KiB 以内的文本操作。常见凭据会自动遮盖，仍请避免授权敏感目录。',
            ),
            if (on) ...[
              DetailTile(
                '聚合本机工具',
                connecting ? '正在检查服务…' : '逐项授权 · 最多 4 个本机 HTTP 服务',
                Icons.account_tree_outlined,
                onTap: connecting ? null : connectPeer,
              ),
              for (final peer in desk.peers)
                DetailTile(
                  peer.alias,
                  '${peer.tools.length} 个工具 · ${peer.uri}',
                  Icons.hub_outlined,
                  actions: [
                    IconButton(
                      tooltip: '移除上游',
                      onPressed: () => desk.removePeer(peer.alias),
                      icon: const Icon(Icons.link_off_rounded),
                    ),
                  ],
                ),
            ],
            for (final line in desk.history.take(15))
              ListTile(
                dense: true,
                leading: const Icon(Icons.history_rounded, size: 18),
                title: Text(line),
              ),
          ],
        ),
      );
    },
  );
}
