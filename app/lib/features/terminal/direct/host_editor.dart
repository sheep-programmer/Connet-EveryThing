import 'dart:io';

import 'package:flutter/material.dart';

import '../../../design/tokens.dart';
import 'profiles.dart';
import 'documents.dart';
import 'panels.dart';
import 'direct_backend.dart';

class HostEditor extends StatefulWidget {
  const HostEditor(this.book, {super.key, this.initial, this.wire = Wire.ssh});
  final Book book;
  final Host? initial;
  final Wire wire;
  @override
  State<HostEditor> createState() => _EditorState();
}

class _EditorState extends State<HostEditor> {
  late Wire wire = widget.initial?.wire ?? widget.wire;
  late Login login = widget.initial?.login == Login.agent && !canUseAgent
      ? Login.password
      : widget.initial?.login ?? Login.password;
  late final label = ctrl(widget.initial?.label);
  late final host = ctrl(widget.initial?.host);
  late final port = ctrl(
    widget.initial?.port.toString() ?? (wire == Wire.telnet ? '23' : '22'),
  );
  late final user = ctrl(widget.initial?.user);
  late final group = ctrl(widget.initial?.group);
  late final tags = ctrl(widget.initial?.tags);
  late final note = ctrl(widget.initial?.note);
  late final jumps = ctrl(widget.initial?.jumps);
  late final proxy = ctrl(widget.initial?.proxy);
  late final keyFile = ctrl(widget.initial?.keyPath);
  late final baud = ctrl(widget.initial?.baud.toString() ?? '115200');
  final _controllers = <TextEditingController>[];
  TextEditingController ctrl(String? text) {
    final c = TextEditingController(text: text ?? '');
    _controllers.add(c);
    return c;
  }

  String error = '';
  bool advanced = false;
  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  void save(bool open) {
    final h = Host(
      id: widget.initial?.id,
      label: label.text.trim(),
      host: host.text.trim(),
      wire: wire,
      user: wire == Wire.ssh ? user.text.trim() : '',
      port: int.tryParse(port.text) ?? 0,
      login: login,
      keyPath: login == Login.key ? keyFile.text.trim() : '',
      baud: int.tryParse(baud.text) ?? 0,
      group: group.text.trim(),
      tags: tags.text.trim(),
      note: note.text.trim(),
      jumps: wire == Wire.ssh ? jumps.text.trim() : '',
      proxy: wire == Wire.ssh ? proxy.text.trim() : '',
    );
    try {
      h.validate();
      Navigator.pop(context, (h, open));
    } catch (e) {
      setState(() => error = safeError(e));
    }
  }

  Widget field(
    TextEditingController c,
    String label,
    IconData icon, {
    String? hint,
    String? key,
    Widget? suffix,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      key: key == null ? null : ValueKey(key),
      controller: c,
      keyboardType: c == port || c == baud
          ? TextInputType.number
          : TextInputType.text,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        prefixIcon: Icon(icon, size: 18),
        suffixIcon: suffix,
      ),
    ),
  );
  Future<void> ports() async {
    try {
      final list = await systemPorts();
      if (!mounted) return;
      if (list.isEmpty) throw StateError('未发现可用串口，请检查设备和权限');
      final selected = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: const Text('系统串口'),
          children: [
            for (final p in list)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, p),
                child: Text(p),
              ),
          ],
        ),
      );
      if (selected != null && mounted) host.text = selected;
    } catch (e) {
      if (mounted) setState(() => error = safeError(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ssh = wire == Wire.ssh;
    return DeskDialog(
      title: widget.initial == null ? '新建连接' : '编辑连接',
      subtitle: '密码和私钥口令仅在连接时询问',
      icon: Icons.dns_outlined,
      width: 560,
      height: 660,
      child: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                SegmentedButton<Wire>(
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(value: Wire.ssh, label: Text('SSH')),
                    ButtonSegment(value: Wire.telnet, label: Text('Telnet')),
                    if (!mobileDocuments)
                      ButtonSegment(value: Wire.serial, label: Text('串口')),
                  ],
                  selected: {wire},
                  onSelectionChanged: (s) => setState(() {
                    if (wire == Wire.serial || s.single == Wire.serial) {
                      host.clear();
                    }
                    wire = s.single;
                    port.text = wire == Wire.telnet ? '23' : '22';
                    error = '';
                  }),
                ),
                const SizedBox(height: 18),
                if (wire == Wire.telnet)
                  const InlineAlert('Telnet 明文传输，仅在可信网络使用。'),
                if (wire == Wire.serial)
                  const InlineAlert('串口采用 8N1，无流控。请先在系统中授权访问设备。'),
                field(
                  label,
                  '显示名称',
                  Icons.bookmark_border_rounded,
                  hint: '可选，默认显示主机名',
                ),
                if (wire == Wire.serial) ...[
                  field(
                    host,
                    '串口设备',
                    Icons.usb_rounded,
                    suffix: IconButton(
                      tooltip: '选择串口',
                      onPressed: ports,
                      icon: const Icon(Icons.refresh),
                    ),
                  ),
                  field(baud, '波特率', Icons.speed_rounded),
                ] else
                  Row(
                    children: [
                      Expanded(
                        child: field(
                          host,
                          '主机名或 IP',
                          Icons.computer_rounded,
                          key: 'direct-address',
                        ),
                      ),
                      const SizedBox(width: 9),
                      SizedBox(
                        width: 125,
                        child: field(port, '端口', Icons.tag, key: 'direct-port'),
                      ),
                    ],
                  ),
                if (ssh) ...[
                  field(
                    user,
                    '用户名',
                    Icons.person_outline_rounded,
                    key: 'direct-user',
                  ),
                  SegmentedButton<Login>(
                    showSelectedIcon: false,
                    segments: [
                      ButtonSegment(value: Login.password, label: Text('密码')),
                      ButtonSegment(value: Login.key, label: Text('私钥')),
                      if (canUseAgent)
                        ButtonSegment(value: Login.agent, label: Text('Agent')),
                    ],
                    selected: {login},
                    onSelectionChanged: (s) => setState(() => login = s.single),
                  ),
                  const SizedBox(height: 15),
                  if (login == Login.key && mobileDocuments)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.file_open_outlined),
                        label: const Text('从系统文件导入私钥'),
                        onPressed: () async {
                          try {
                            final key = await pickIdentity(widget.book);
                            if (mounted && key != null) {
                              setState(() {
                                keyFile.text = key;
                                error = '';
                              });
                            }
                          } catch (e) {
                            if (mounted) setState(() => error = safeError(e));
                          }
                        },
                      ),
                    ),
                  if (login == Login.key)
                    field(
                      keyFile,
                      '私钥路径',
                      Icons.key_rounded,
                      hint: '~/.ssh/id_ed25519',
                      suffix: widget.book.keyFiles.isEmpty
                          ? null
                          : PopupMenuButton<String>(
                              tooltip: '选择已登记的私钥',
                              onSelected: (v) => keyFile.text = v,
                              itemBuilder: (_) => [
                                for (final e in widget.book.keyFiles.entries)
                                  PopupMenuItem(
                                    value: e.value,
                                    child: Text(e.key),
                                  ),
                              ],
                            ),
                    ),
                  if (login == Login.agent)
                    InlineAlert(
                      Platform.environment['SSH_AUTH_SOCK'] == null
                          ? '当前进程没有找到 SSH_AUTH_SOCK'
                          : '由本机 Agent 签名，不向远端转发 Agent。',
                    ),
                ],
                field(group, '分组', Icons.folder_outlined),
                ExpansionTile(
                  initiallyExpanded:
                      advanced ||
                      jumps.text.isNotEmpty ||
                      proxy.text.isNotEmpty,
                  tilePadding: EdgeInsets.zero,
                  title: Text(
                    ssh ? '跳板、代理和标签' : '标签与备注',
                    style: context.text.titleMedium,
                  ),
                  onExpansionChanged: (v) => advanced = v,
                  children: [
                    if (ssh) ...[
                      field(
                        jumps,
                        '跳板路径',
                        Icons.alt_route_rounded,
                        hint: 'user@jump1:22,user@jump2:22',
                      ),
                      field(
                        proxy,
                        'HTTP CONNECT 或 SOCKS5 代理',
                        Icons.route_outlined,
                        hint: 'socks5://127.0.0.1:1080',
                      ),
                      const InlineAlert(
                        '按填写顺序穿过跳板。用户名、地址和端口匹配已保存的主机时使用其认证方式，其余逐台询问密码。',
                      ),
                    ],
                    field(tags, '标签', Icons.sell_outlined),
                    field(note, '备注', Icons.note_alt_outlined),
                  ],
                ),
              ],
            ),
          ),
          if (error.isNotEmpty) InlineAlert(error),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
            child: Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: [
                OutlinedButton(
                  onPressed: () => save(false),
                  child: const Text('仅保存'),
                ),
                FilledButton.icon(
                  key: const ValueKey('direct-connect'),
                  onPressed: () => save(true),
                  icon: const Icon(Icons.arrow_forward_rounded, size: 17),
                  label: const Text('保存并连接'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
