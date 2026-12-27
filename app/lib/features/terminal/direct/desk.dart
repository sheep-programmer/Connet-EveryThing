import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:dartssh2/dartssh2.dart';

import '../../../app/app_state.dart';
import '../../../design/tokens.dart';
import '../terminal_session.dart';
import '../terminal_pack.dart';
import '../terminal_workspace.dart';
import 'profiles.dart';
import 'documents.dart';
import 'direct_backend.dart';
import 'socket_tools.dart';
import 'host_editor.dart';
import 'panels.dart';
import 'file_desk.dart';
import 'recordings.dart';
import 'identities.dart';
import 'readings.dart';

bool directSession(TerminalSession? s) => s?.backend is DirectBackend;
SecureLink? _link(TerminalSession? s) => s?.backend is DirectBackend
    ? (s!.backend as DirectBackend).link(s.remoteId)
    : null;
bool directFiles(TerminalSession? s) => _link(s)?.closed == false;
Future<void> browseDirect(BuildContext context, TerminalSession session) async {
  final link = _link(session);
  if (link == null || link.closed) return;
  await showDialog<void>(
    context: context,
    builder: (_) => FileDesk(link, session.nodeName),
  );
}

Book? _book;
Future<void> openDesk(BuildContext context, {Book? storage}) async {
  final ws = context.terminals;
  final nav = Navigator.of(context, rootNavigator: true);
  late final Book book;
  try {
    book = storage ?? (_book ??= Book.local()..load());
  } catch (e) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('主机资料无法打开 · ${safeError(e)}')));
    return;
  }
  final host = await showDialog<Host>(
    context: context,
    builder: (_) => ConnectionDesk(book, ws),
  );
  if (host == null || !context.mounted) return;
  if (ws.blockedReason != null) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(ws.blockedReason!)));
    return;
  }
  if (host.wire == Wire.telnet &&
      !await approveAction(
        context,
        '使用明文 Telnet？',
        '${host.address}\n连接和输入没有加密，请勿传输敏感信息。',
        action: '继续连接',
      )) {
    return;
  }
  if (!context.mounted) return;
  final backend = DirectBackend(
    host,
    book,
    (h, prompt) async {
      final ctx = nav.overlay?.context;
      if (ctx == null || !ctx.mounted) return null;
      return inputValue(
        ctx,
        '${h.address}\n$prompt',
        secure: true,
        action: '认证',
      );
    },
    (h, algo, fp) async {
      final ctx = nav.overlay?.context;
      if (ctx == null || !ctx.mounted) return false;
      return approveAction(
        ctx,
        '核对 SSH 主机指纹',
        '${h.address}\n$algo\n$fp\n\n请通过可信渠道与服务器管理员核对。信任后会保存在本机，后续指纹变化将拒绝连接。',
        action: '信任并连接',
      );
    },
  );
  ws.setOverview(false);
  ws.openTab(
    TerminalTarget(
      id: 'direct:${host.id}',
      name: host.name,
      protocol: host.protocol,
      transport: backend,
    ),
  );
}

Future<void> saveScreen(BuildContext context, String text) async {
  if (text.trim().isEmpty) return;
  if (!await approveAction(
        context,
        '保存当前屏幕？',
        '只保存当前可见的文本，可能包含敏感信息。可在「连接与工具 → 屏幕」里查看或删除。',
        action: '保存',
      ) ||
      !context.mounted) {
    return;
  }
  try {
    final book = _book ??= Book.local()..load();
    final file = File(
      p.join(
        book.dir.path,
        'screens',
        '${DateTime.now().millisecondsSinceEpoch}-${newId()}.txt',
      ),
    );
    Book.storePrivate(file, text);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已保存到连接与工具 · 屏幕')));
  } catch (_) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('保存失败，请检查本机目录权限')));
  }
}

bool _packLoaded = false;
void loadTerminalPack() {
  if (_packLoaded) return;
  try {
    final f = File(p.join(Book.local().dir.path, 'extension.json'));
    if (f.existsSync() && f.lengthSync() <= 65536) {
      terminalPack.value = TerminalPack.parse(f.readAsStringSync());
    }
    _packLoaded = true;
  } on Object {
    /* Keep the built-in palette if the local file is unavailable. */
  }
}

enum _Tab {
  hosts('主机', Icons.dns_outlined),
  keys('身份', Icons.vpn_key_outlined),
  tunnels('转发', Icons.alt_route_rounded),
  snippets('片段', Icons.data_object_rounded),
  status('状态', Icons.monitor_heart_outlined),
  casts('录制', Icons.movie_outlined),
  screens('屏幕', Icons.screenshot_monitor_rounded),
  extensions('扩展', Icons.extension_outlined);

  const _Tab(this.label, this.icon);
  final String label;
  final IconData icon;
}

class ConnectionDesk extends StatefulWidget {
  const ConnectionDesk(this.book, this.ws, {super.key});
  final Book book;
  final TerminalWorkspace ws;
  @override
  State<ConnectionDesk> createState() => _DeskState();
}

class _DeskState extends State<ConnectionDesk> {
  Book get book => widget.book;
  TerminalSession? get active => widget.ws.activeSession;
  SecureLink? get link => _link(active);
  _Tab tab = _Tab.hosts;
  bool busy = false;
  String search = '', info = '';
  final collapsed = <String>{};
  List<String> agent = [];
  Future<void> guard(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      info = '';
    });
    try {
      await action();
    } catch (e) {
      info = safeError(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> edit([Host? host, Wire wire = Wire.ssh]) async {
    final changed = await showDialog<(Host, bool)>(
      context: context,
      builder: (_) => HostEditor(book, initial: host, wire: wire),
    );
    if (changed == null || !mounted) return;
    final h = changed.$1;
    if (host == null) {
      book.hosts.add(h);
    } else {
      book.hosts[book.hosts.indexOf(host)] = h;
    }
    book.save();
    if (changed.$2 && mounted) Navigator.pop(context, h);
  }

  void connect(Host h) {
    try {
      h.validate();
    } catch (_) {
      guard(() => edit(h));
      return;
    }
    Navigator.pop(context, h);
  }

  Future<void> importFile() async {
    late final String source;
    if (mobileDocuments) {
      final picked = await pickDocument(4 * 1024 * 1024);
      if (picked == null) return;
      source = picked.text;
    } else {
      final path = await inputValue(
        context,
        '导入 Netcatty 主机',
        hint: '本机 CSV 或 JSON 文件的绝对路径',
        action: '预览',
      );
      if (path == null || path.trim().isEmpty) return;
      final file = File(expandHome(path.trim()));
      if (await file.length() > 4 * 1024 * 1024) {
        throw const FormatException('文件超过 4 MB');
      }
      source = await file.readAsString();
    }
    final batch = importHosts(source, book.hosts);
    final report =
        '新增 ${batch.hosts.length} 台，重复 ${batch.duplicates} 台，跳过 ${batch.skipped} 条。';
    if (batch.hosts.isEmpty) {
      info = report;
      return;
    }
    if (!mounted) return;
    final accepted = await approveAction(
      context,
      '确认导入主机？',
      '$report\n密码和口令不会导入。请核对私钥路径、跳板与代理设置。导入后不会自动连接。\n\n${batch.hosts.take(12).map((h) => h.address).join("\n")}',
      action: '导入',
    );
    if (!accepted) return;
    book.hosts.addAll(batch.hosts);
    book.save();
    info = report;
  }

  Widget button(
    String label,
    IconData icon,
    VoidCallback onTap, {
    bool primary = false,
    Key? key,
  }) {
    final glyph = Icon(icon, size: 17);
    return primary
        ? FilledButton.icon(
            key: key,
            onPressed: busy ? null : onTap,
            icon: glyph,
            label: Text(label),
          )
        : OutlinedButton.icon(
            key: key,
            onPressed: busy ? null : onTap,
            icon: glyph,
            label: Text(label),
          );
  }

  Widget hostList() {
    final list =
        book.hosts
            .where(
              (h) => '${h.name} ${h.address} ${h.tags} ${h.group} ${h.note}'
                  .toLowerCase()
                  .contains(search.toLowerCase()),
            )
            .toList()
          ..sort((a, b) => a.group.compareTo(b.group));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            button(
              '新建 SSH',
              Icons.add_rounded,
              () => guard(edit),
              primary: true,
              key: const ValueKey('new-ssh'),
            ),
            button(
              'Telnet',
              Icons.settings_ethernet,
              () => guard(() => edit(null, Wire.telnet)),
            ),
            if (!mobileDocuments)
              button(
                '串口',
                Icons.usb_rounded,
                () => guard(() => edit(null, Wire.serial)),
              ),
            button('导入', Icons.file_download_outlined, () => guard(importFile)),
          ],
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Icon(Icons.dns_outlined, size: 16, color: context.cet.brand),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                '${book.hosts.length} 台主机 · 选择一项开始连接',
                style: context.text.bodySmall?.copyWith(
                  color: context.cet.textSecondary,
                ),
              ),
            ),
            if (active != null)
              Flexible(
                child: Text(
                  '当前：${active!.nodeName}',
                  style: context.text.labelSmall?.copyWith(
                    color: context.cet.good,
                  ),
                  textAlign: TextAlign.end,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),
        TextField(
          onChanged: (v) => setState(() => search = v),
          decoration: const InputDecoration(
            prefixIcon: Icon(Icons.search_rounded),
            hintText: '搜索主机、分组或标签',
          ),
        ),
        const SizedBox(height: 14),
        Expanded(
          child: list.isEmpty
              ? ListView(
                  children: [
                    DetailTile(
                      search.isEmpty ? '通过 SSH 直连' : '没有匹配的主机',
                      search.isEmpty ? '输入地址和用户名即可连接，无需安装远端 CET。' : '试试其他名称或地址',
                      Icons.terminal_rounded,
                      onTap: search.isEmpty ? () => guard(edit) : null,
                    ),
                    if (search.isEmpty)
                      DetailTile(
                        '从 Netcatty 迁移',
                        '读取导出的 CSV 文件，保留分组和标签。',
                        Icons.drive_file_move_outline,
                        onTap: () => guard(importFile),
                      ),
                  ],
                )
              : ListView.builder(
                  itemCount: list.length,
                  itemBuilder: (_, index) {
                    final h = list[index];
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (index == 0 || list[index - 1].group != h.group)
                          Material(
                            color: Colors.transparent,
                            child: InkWell(
                              onTap: search.isNotEmpty
                                  ? null
                                  : () => setState(() {
                                      if (!collapsed.remove(h.group)) {
                                        collapsed.add(h.group);
                                      }
                                    }),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(4, 7, 0, 10),
                                child: Row(
                                  children: [
                                    Icon(
                                      collapsed.contains(h.group) &&
                                              search.isEmpty
                                          ? Icons.chevron_right
                                          : Icons.expand_more,
                                      size: 18,
                                    ),
                                    const SizedBox(width: 6),
                                    Icon(
                                      Icons.folder_outlined,
                                      size: 16,
                                      color: context.cet.brand,
                                    ),
                                    const SizedBox(width: 7),
                                    Expanded(
                                      child: Text(
                                        h.group.isEmpty ? '未分组' : h.group,
                                        style: context.text.labelMedium,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        if (search.isNotEmpty || !collapsed.contains(h.group))
                          DetailTile(
                            h.name,
                            '${h.protocol}  ·  ${h.address}${h.tags.isEmpty ? "" : "  ·  ${h.tags}"}',
                            h.wire == Wire.serial
                                ? Icons.usb_rounded
                                : h.wire == Wire.telnet
                                ? Icons.lan_outlined
                                : Icons.dns_outlined,
                            tone: h.wire == Wire.telnet
                                ? context.cet.warning
                                : context.cet.brand,
                            onTap: () => connect(h),
                            actions: [
                              IconButton(
                                tooltip: '连接',
                                onPressed: () => connect(h),
                                icon: const Icon(
                                  Icons.arrow_outward_rounded,
                                  size: 18,
                                ),
                              ),
                              PopupMenuButton<String>(
                                onSelected: (key) => guard(() async {
                                  if (key == 'edit') return edit(h);
                                  if (await approveAction(
                                    context,
                                    '移除主机？',
                                    '仅移除 ${h.name} 的连接资料，保留指纹和密钥文件。',
                                    action: '移除',
                                  )) {
                                    book.hosts.remove(h);
                                    book.save();
                                  }
                                }),
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'edit',
                                    child: Text('编辑'),
                                  ),
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: Text('移除'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  Future<void> entry(bool key, [String? old]) async {
    final map = key ? book.keyFiles : book.snippets;
    final title =
        old ??
        (await inputValue(
          context,
          key ? '登记私钥' : '新建命令片段',
          hint: '名称',
        ))?.trim();
    if (title == null || title.isEmpty || !mounted) return;
    if (old == null && map.containsKey(title)) throw StateError('名称已存在');
    final body = await inputValue(
      context,
      key ? '私钥绝对路径' : '片段内容 · 不要保存口令',
      value: map[title] ?? '',
      lines: key ? 1 : 6,
      action: '保存',
    );
    if (body == null || body.trim().isEmpty) return;
    if (key) {
      final file = File(expandHome(body.trim()));
      if (!file.isAbsolute ||
          !await file.exists() ||
          await file.length() > 1024 * 1024) {
        throw StateError('请使用可读取的私钥文件');
      }
      SSHKeyPair.isEncryptedPem(await file.readAsString());
    } else if (body.length > 32000) {
      throw const FormatException('片段超过长度限制');
    }
    map[title] = key ? body.trim() : body;
    book.save();
  }

  Future<void> newKey() async {
    final name = (await inputValue(
      context,
      '生成 Ed25519 密钥',
      hint: '密钥名称',
    ))?.trim();
    if (name == null || !mounted) return;
    final password = await inputValue(
      context,
      '设置密钥口令',
      secure: true,
      hint: '至少 8 个字符',
    );
    if (password == null || !mounted) return;
    final check = await inputValue(context, '再次输入口令', secure: true);
    if (check == null || !mounted) return;
    if (check != password) throw StateError('两次输入不一致');
    final pub = await generateIdentity(book, name, password);
    if (mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('已生成密钥 · 公钥'),
          content: SelectableText('$pub\n\n私钥路径\n${book.keyFiles[name]}'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('完成'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> insertCommand(String command) async {
    final session = active;
    if (session == null || !session.isRunning) throw StateError('请先打开一个终端');
    final text = command.trimRight();
    if (text.isEmpty) return;
    if (!await approveAction(
      context,
      '插入到 ${session.nodeName}？',
      '$text\n\n不会追加回车。多行内容可能触发命令执行。',
      action: '插入',
    )) {
      return;
    }
    if (!mounted || active != session || !session.isRunning) return;
    session.send(text);
    session.rememberCommand(text);
    Navigator.pop(context);
  }

  Widget collection(bool key) {
    final map = key ? book.keyFiles : book.snippets;
    return ListView(
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            button(
              key ? (mobileDocuments ? '导入私钥' : '登记私钥') : '新建片段',
              Icons.add_rounded,
              () => guard(() async {
                if (key && mobileDocuments) {
                  await pickIdentity(book);
                } else {
                  await entry(key);
                }
              }),
              primary: true,
            ),
            if (key)
              button('生成密钥', Icons.lock_outline_rounded, () => guard(newKey)),
            if (!key)
              button(
                '输入命令',
                Icons.keyboard_rounded,
                () => guard(() async {
                  final cmd = await inputValue(
                    context,
                    '插入命令',
                    hint: '仅保留本次会话的插入记录',
                  );
                  if (cmd != null && mounted) await insertCommand(cmd);
                }),
              ),
            if (key && canUseAgent)
              button(
                '获取 Agent 身份',
                Icons.badge_outlined,
                () => guard(() async {
                  agent = (await agentIdentities())
                      .map((id) => '${id.type}  ·  ${id.comment ?? ""}')
                      .toList();
                }),
              ),
          ],
        ),
        const SizedBox(height: 12),
        InlineAlert(
          key ? '本机仅登记密钥路径。移除条目不会删除原文件。' : '点击片段可预览并插入活动窗格。多行命令需要明确确认。',
        ),
        for (final item in map.entries)
          DetailTile(
            item.key,
            item.value,
            key ? Icons.key : Icons.code_rounded,
            onTap: key
                ? () => guard(() => entry(true, item.key))
                : () => guard(() => insertCommand(item.value)),
            actions: [
              IconButton(
                tooltip: '编辑',
                icon: const Icon(Icons.edit_outlined, size: 18),
                onPressed: () => guard(() => entry(key, item.key)),
              ),
              remove(item.key, map),
            ],
          ),
        if (!key && active != null)
          for (final cmd in active!.recentCommands)
            DetailTile(
              cmd,
              '本次会话 · 最近插入',
              Icons.history_rounded,
              onTap: () => guard(() => insertCommand(cmd)),
              actions: [
                IconButton(
                  tooltip: '清除此条',
                  onPressed: () =>
                      setState(() => active?.recentCommands.remove(cmd)),
                  icon: const Icon(Icons.clear, size: 16),
                ),
              ],
            ),
        if (key) ...[
          for (final id in agent)
            DetailTile(id, '本机 SSH Agent', Icons.badge_outlined),
          const SizedBox(height: 14),
          Text('已信任主机 · ${book.pins.length}', style: context.text.titleSmall),
          const SizedBox(height: 8),
          for (final pin in book.pins.entries)
            DetailTile(
              pin.key,
              pin.value,
              Icons.verified_user_outlined,
              tone: context.cet.good,
              onTap: () => showDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text(pin.key),
                  content: SelectableText(pin.value),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              ),
              actions: [remove(pin.key, book.pins)],
            ),
        ],
      ],
    );
  }

  Widget remove(String name, Map<String, String> map) => IconButton(
    tooltip: '移除',
    icon: const Icon(Icons.delete_outline_rounded, size: 18),
    onPressed: () => guard(() async {
      if (await approveAction(
        context,
        '移除记录？',
        map == book.pins ? '移除 $name 后下次连接要重新核验，请先核实新指纹。' : name,
        action: '移除',
      )) {
        map.remove(name);
        book.save();
      }
    }),
  );
  Widget forwarders() {
    final session = active;
    final ssh = link;
    if (ssh == null || ssh.closed || session == null) {
      return ListView(
        children: [
          DetailTile(
            '需要活动 SSH 连接',
            '选择主机连接后，即可开启本地、远程或动态转发。',
            Icons.route_rounded,
            onTap: () => setState(() => tab = _Tab.hosts),
          ),
        ],
      );
    }
    return ListView(
      children: [
        DetailTile(
          session.nodeName,
          '随当前 SSH 会话关闭 · 请求绑定 127.0.0.1',
          Icons.link_rounded,
          tone: context.cet.good,
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final t in TunnelKind.values)
              button(
                tunnelName(t),
                Icons.add_rounded,
                () => guard(() async {
                  final args = await showDialog<(int, String, int)>(
                    context: context,
                    builder: (_) => ForwardForm(t),
                  );
                  if (args != null && session == active) {
                    await ssh.forward(t, args.$1, args.$2, args.$3);
                  }
                }),
              ),
          ],
        ),
        const SizedBox(height: 15),
        for (final t in ssh.tunnels)
          DetailTile(
            '${tunnelName(t.kind)}  ·  127.0.0.1:${t.handle.port}',
            t.destination,
            Icons.alt_route_rounded,
            actions: [
              IconButton(
                tooltip: '停止转发',
                onPressed: () => guard(() => ssh.stop(t)),
                icon: const Icon(Icons.stop_circle_outlined),
              ),
            ],
          ),
      ],
    );
  }

  Widget casts() {
    final session = active;
    final recordings = Cast.list(book);
    return ListView(
      children: [
        if (session != null && session.isRunning)
          DetailTile(
            session.recording ? '停止录制' : '录制当前终端',
            session.nodeName,
            session.recording
                ? Icons.stop_circle_outlined
                : Icons.fiber_manual_record_rounded,
            tone: context.cet.critical,
            onTap: () => guard(() async {
              if (session.recording) {
                session.stopRecording();
                return;
              }
              if (await approveAction(
                    context,
                    '录制 ${session.nodeName}？',
                    '仅记录输出。回显和屏幕可能包含敏感信息。录制以明文保存在本机，单次最多 16 MB。',
                    action: '开始录制',
                  ) &&
                  mounted &&
                  session.isRunning) {
                Cast(session, book).start();
                Navigator.pop(context);
              }
            }),
          ),
        if (recordings.isEmpty) const InlineAlert('这里将显示本机录制，选择一条即可回放。'),
        for (final file in recordings)
          DetailTile(
            p.basename(file.path),
            '${(file.lengthSync() / 1024).toStringAsFixed(1)} KB  ·  ${file.lastModifiedSync().toLocal().toString().split(".").first}',
            Icons.play_circle_outline_rounded,
            onTap: () => guard(() async {
              final events = await Cast.load(file);
              if (!mounted) return;
              await showDialog<void>(
                context: context,
                builder: (_) => Replay(events),
              );
            }),
            actions: [
              IconButton(
                tooltip: '文件路径',
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    content: SelectableText(file.path),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('关闭'),
                      ),
                    ],
                  ),
                ),
                icon: const Icon(Icons.folder_outlined),
              ),
              if (!widget.ws.tabs.any(
                (t) => t.sessions.any((s) => s.recording),
              ))
                IconButton(
                  tooltip: '删除录制',
                  onPressed: () => guard(() async {
                    if (await approveAction(
                      context,
                      '删除录制？',
                      p.basename(file.path),
                      action: '删除',
                    )) {
                      await file.delete();
                    }
                  }),
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
            ],
          ),
      ],
    );
  }

  Widget extensions() {
    final pack = terminalPack.value;
    final f = File(p.join(book.dir.path, 'extension.json'));
    return ListView(
      children: [
        DetailTile(
          pack?.name ?? '使用内置配色',
          '纯数据扩展 · 只改变背景、高亮和命令片段，不能执行脚本或访问密钥。',
          Icons.palette_outlined,
        ),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            button(
              pack == null ? '创建扩展' : '编辑扩展',
              Icons.tune_rounded,
              () => guard(() async {
                final old = f.existsSync() && f.lengthSync() < 65536
                    ? await f.readAsString()
                    : TerminalPack.sample;
                if (!mounted) return;
                final text = await inputValue(
                  context,
                  'CET 扩展 · JSON',
                  value: old,
                  lines: 10,
                  action: '预览',
                );
                if (text == null || !mounted) return;
                final next = TerminalPack.parse(text);
                if (!await approveAction(
                  context,
                  '启用「${next.name}」？',
                  '${next.keywords.length} 条关键词规则 · ${next.shortcuts.length} 个片段。启用后替换当前扩展，不会执行命令。',
                  action: '启用',
                )) {
                  return;
                }
                Book.storePrivate(f, text);
                terminalPack.value = next;
              }),
              primary: true,
            ),
            if (pack != null)
              button(
                '恢复默认',
                Icons.restore_rounded,
                () => guard(() async {
                  if (!await approveAction(
                    context,
                    '移除当前扩展？',
                    '此操作会删除本地扩展设置。',
                    action: '移除',
                  )) {
                    return;
                  }
                  if (await f.exists()) await f.delete();
                  terminalPack.value = null;
                }),
              ),
          ],
        ),
        const SizedBox(height: 14),
        if (pack != null) ...[
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final e in pack.keywords.entries)
                Chip(
                  avatar: CircleAvatar(backgroundColor: e.value),
                  label: Text(e.key),
                ),
            ],
          ),
          const SizedBox(height: 12),
          for (final e in pack.shortcuts.entries)
            DetailTile(
              e.key,
              e.value,
              Icons.code_rounded,
              onTap: active?.isRunning != true
                  ? null
                  : () => guard(() async {
                      final target = active!;
                      if (await approveAction(
                            context,
                            '插入到 ${target.nodeName}？',
                            e.value,
                            action: '仅填入',
                          ) &&
                          target.isRunning &&
                          !target.recovering) {
                        target.send(e.value);
                        if (mounted) Navigator.of(context).pop();
                      }
                    }),
            ),
        ] else
          const InlineAlert('点击创建可编辑内置示例，也可以粘贴自己的配置。片段只允许单行，每次填入前都会显示目标和完整内容。'),
      ],
    );
  }

  Widget screens() {
    final folder = Directory(p.join(book.dir.path, 'screens'));
    final files = folder.existsSync()
        ? folder
              .listSync(followLinks: false)
              .whereType<File>()
              .where((f) => f.path.endsWith('.txt'))
              .toList()
        : <File>[];
    files.sort((a, b) => b.path.compareTo(a.path));
    if (files.isEmpty) {
      return ListView(
        children: [
          const DetailTile(
            '没有已保存的屏幕',
            '在终端右键菜单中选择「保存当前屏幕」，可先滚动到需要的输出。',
            Icons.screenshot_monitor_outlined,
          ),
        ],
      );
    }
    return ListView.builder(
      itemCount: files.length,
      itemBuilder: (context, i) {
        final file = files[i];
        return DetailTile(
          file.lastModifiedSync().toLocal().toString().split('.').first,
          '${file.lengthSync()} B · 本机文本',
          Icons.description_outlined,
          onTap: () => guard(() async {
            if (await file.length() > 1024 * 1024) throw StateError('文件过大');
            final text = await file.readAsString();
            if (!context.mounted) return;
            await showDialog<void>(
              context: context,
              builder: (_) => DeskDialog(
                title: '屏幕记录',
                subtitle: '仅包含保存时可见的文本',
                icon: Icons.screenshot_monitor_rounded,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(18),
                  child: SelectableText(text),
                ),
              ),
            );
          }),
          actions: [
            IconButton(
              tooltip: '删除记录',
              onPressed: () => guard(() async {
                if (await approveAction(
                  context,
                  '删除这份记录？',
                  '删除后无法恢复',
                  action: '删除',
                )) {
                  await file.delete();
                }
              }),
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => DeskDialog(
    title: '连接与工具',
    subtitle:
        active?.nodeName ??
        (mobileDocuments ? 'SSH · Telnet' : 'SSH · Telnet · 串口'),
    icon: Icons.terminal_rounded,
    actions: [
      if (directFiles(active))
        IconButton(
          tooltip: 'SFTP 文件',
          onPressed: () => browseDirect(context, active!),
          icon: const Icon(Icons.folder_copy_outlined),
        ),
    ],
    child: Column(
      children: [
        SizedBox(
          height: 58,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            children: [
              for (final item in _Tab.values)
                Padding(
                  padding: const EdgeInsets.only(right: 7),
                  child: ChoiceChip(
                    avatar: Icon(
                      item.icon,
                      size: 16,
                      color: tab == item
                          ? context.cet.brand
                          : context.cet.textSecondary,
                    ),
                    label: Text(item.label),
                    selected: tab == item,
                    showCheckmark: false,
                    onSelected: busy
                        ? null
                        : (_) => setState(() {
                            tab = item;
                            info = '';
                          }),
                  ),
                ),
            ],
          ),
        ),
        if (info.isNotEmpty) InlineAlert(info),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
            child: switch (tab) {
              _Tab.hosts => hostList(),
              _Tab.keys => collection(true),
              _Tab.tunnels => forwarders(),
              _Tab.snippets => collection(false),
              _Tab.status => StatusPanel(link),
              _Tab.casts => casts(),
              _Tab.screens => screens(),
              _Tab.extensions => extensions(),
            },
          ),
        ),
      ],
    ),
  );
}

String tunnelName(TunnelKind kind) => switch (kind) {
  TunnelKind.local => '本地转发',
  TunnelKind.remote => '远程转发',
  TunnelKind.dynamic => '动态转发',
};

class ForwardForm extends StatefulWidget {
  const ForwardForm(this.kind, {super.key});
  final TunnelKind kind;
  @override
  State<ForwardForm> createState() => _ForwardState();
}

class _ForwardState extends State<ForwardForm> {
  String bind = '0', target = '127.0.0.1', dest = '', error = '';
  @override
  Widget build(BuildContext context) {
    final local = widget.kind == TunnelKind.local;
    final dynamic = widget.kind == TunnelKind.dynamic;
    return AlertDialog(
      title: Text(tunnelName(widget.kind)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InlineAlert(
              dynamic
                  ? '本机 SOCKS5，仅监听回环地址。'
                  : local
                  ? '从本机端口转发到 SSH 服务端可访问的目标。'
                  : '从服务端端口转发到本地目标。请先确认服务端 GatewayPorts 策略不会扩大监听范围。',
            ),
            TextFormField(
              initialValue: bind,
              onChanged: (v) => bind = v,
              decoration: const InputDecoration(labelText: '监听端口 · 0 自动选择'),
            ),
            if (!dynamic) ...[
              const SizedBox(height: 12),
              TextFormField(
                initialValue: target,
                onChanged: (v) => target = v,
                decoration: const InputDecoration(labelText: '目标地址'),
              ),
              const SizedBox(height: 12),
              TextFormField(
                onChanged: (v) => dest = v,
                decoration: const InputDecoration(labelText: '目标端口'),
              ),
            ],
            if (error.isNotEmpty) InlineAlert(error),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            try {
              Navigator.pop(context, (
                checkedPort(bind, zero: true),
                checkedHost(target.trim()),
                dynamic ? 0 : checkedPort(dest),
              ));
            } on FormatException catch (e) {
              setState(() => error = e.message);
            }
          },
          child: const Text('启动转发'),
        ),
      ],
    );
  }
}
