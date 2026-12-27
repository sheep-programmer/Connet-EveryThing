import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import '../../ai/ai_client.dart';
import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../data/mesh_repository.dart';
import '../../data/models.dart';
import '../../design/format.dart' show osText;
import '../../design/motion.dart';
import '../../design/shortcuts.dart';
import '../../design/tokens.dart';
import '../../design/widgets/approval_card.dart';
import '../../design/widgets/context_menu.dart';
import '../../design/widgets/device_visuals.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/resizable_split.dart';
import '../../design/widgets/term.dart';
import '../../shell/emergency.dart';
import '../../shell/hotkeys.dart';
import '../../shell/nav.dart';
import '../compute/copy_pod_file.dart';
import '../compute/download_panel.dart';
import 'ai_panel.dart';
import 'ai_conversation.dart';
import 'extra_keys.dart';
import 'direct/desk_stub.dart' if (dart.library.io) 'direct/desk.dart';
import 'terminal_files.dart';
import 'terminal_caret.dart';
import 'terminal_overview.dart';
import 'terminal_search.dart';
import 'terminal_search_bar.dart';
import 'terminal_session.dart';
import 'terminal_media.dart';
import 'terminal_pack.dart';
import 'terminal_shortcuts.dart';
import 'terminal_workspace.dart';

/// A device and whether a terminal can be opened on it right now.
class TerminalEntry {
  const TerminalEntry(this.node, this.blockedReason);
  final MeshNode node;

  /// Null when a terminal can be opened.
  final String? blockedReason;

  bool get available => blockedReason == null;
  TerminalTarget get target =>
      TerminalTarget(id: node.id, name: node.name, os: node.os);
}

/// Devices in the order a person looks for them: this machine first, online
/// before offline, then by name. Unavailable ones stay in the list with the
/// reason, so "why can't I open a terminal on my phone" has an answer on screen.
List<TerminalEntry> terminalEntries(MeshRepository repo, bool demo) {
  String? blocked(MeshNode node) {
    if (!node.online) return '离线';
    if (demo) {
      if (!node.canBeControlled) return '该设备不可被控制';
      return null;
    }
    final access = repo.live?.accessFor(node.id);
    if (access == null || !access.allows('terminal')) {
      return '没有终端权限';
    }
    if (!repo.capabilitiesFor(node.id).pty) {
      return switch (node.os) {
        OsKind.windows => '这台 Windows 设备的核心版本不含终端，请更新',
        OsKind.android || OsKind.ios || OsKind.ipados => '手机和平板不提供终端',
        _ => '该设备不支持终端',
      };
    }
    return null;
  }

  final list = [
    for (final node in repo.nodes) TerminalEntry(node, blocked(node)),
  ];
  list.sort((a, b) {
    int rank(TerminalEntry e) =>
        (e.node.isSelf ? 0 : 2) + (e.available ? 0 : 1);
    final byRank = rank(a).compareTo(rank(b));
    return byRank != 0 ? byRank : a.node.name.compareTo(b.node.name);
  });
  return list;
}

class TerminalPage extends StatefulWidget {
  const TerminalPage({
    super.key,
    this.openNode,
    this.openNodes = const [],
    this.downloadSink,
    this.downloadTarget,
  });

  /// Open a terminal on this node as soon as the page appears (from the terminal buttons
  /// buttons elsewhere in the app).
  final String? openNode;
  final List<String> openNodes;

  /// 测试注入：文件面板「下载到本机」使用的接收端与默认目标路径。
  final Future<DownloadSink> Function(String target, Map<String, Object?> meta)?
  downloadSink;
  final String Function(String name)? downloadTarget;

  @override
  State<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends State<TerminalPage> {
  final _search = TextEditingController();

  /// Null until the user toggles it: then the window size decides.
  bool? _vaultOpen;

  /// AI 助手面板是否打开（宽屏是右侧一栏，窄屏是底部弹层）。
  bool _aiOpen = false;
  final _standaloneStore = TerminalAiStore();

  /// 远端文件面板是否打开；和 AI 助手一样占右侧一栏，两者不同时开。
  bool _filesOpen = false;
  bool _opened = false;

  /// 右侧栏（AI 助手 / 文件面板）的宽度。可以拖左边那条分隔线调整，
  /// 双击恢复默认；离开终端页后不保留。
  static const _sideDefault = 320.0;
  // AI 助手要放得下对话和审批卡片，默认比文件面板宽一截。
  static const _aiDefault = 440.0;
  static const _sideMin = 260.0;
  double _sideWidth = _sideDefault;

  /// 用户是否拖过分隔线；拖过就不再用面板的默认宽度覆盖。
  bool _sideUserSized = false;

  @override
  void dispose() {
    _standaloneStore.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.repo.coreInfo.isLive) loadTerminalPack();
    final wanted = {...widget.openNodes, ?widget.openNode};
    if (wanted.isEmpty || _opened) return;
    _opened = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final entries = {
        for (final entry in terminalEntries(context.repo, _ws.backend.isDemo))
          entry.node.id: entry,
      };
      for (final id in wanted) {
        if (!mounted) return;
        final entry = entries[id];
        if (entry == null || !entry.available) continue;
        final reason = _ws.blockedReason;
        if (reason != null) {
          _say(reason);
          break;
        }
        await _open(entry.target);
      }
      if (mounted && wanted.length > 1 && _ws.sessionCount > 1) {
        _ws.setOverview(true);
      }
    });
  }

  TerminalWorkspace get _ws => context.terminals;

  /// Open a shell. On a node you own, the click is the approval — after a
  /// one-time confirmation per node per run, because a terminal is the whole
  /// account, not a sandbox.
  Future<void> _open(TerminalTarget target, {ShellChoice? shell}) async {
    final ws = _ws;
    final blocked = ws.blockedReason;
    if (blocked != null) return _say(blocked);
    final owner = ws.backend.canSelfApprove(target.id);
    if (owner && !ws.backend.isDemo && !ws.isConfirmed(target.id)) {
      final ok = await confirmWithBiometrics(
        context,
        reason: '在「${target.name}」上打开终端。终端拥有这台设备上此账户的全部权限，不受沙箱限制。',
      );
      if (!ok || !mounted) return;
      ws.confirm(target.id);
    }
    ws.setOverview(false);
    ws.openTab(target, shell: shell, selfApprove: owner);
    if (mounted && _narrow(context)) setState(() => _vaultOpen = false);
  }

  void _say(String text) => ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  static bool _narrow(BuildContext context) =>
      MediaQuery.sizeOf(context).width < 760;

  /// Run a keyboard action on behalf of the focused pane.
  void _act(TerminalAction action, int? index) {
    final ws = _ws;
    final session = ws.activeSession;
    switch (action) {
      case TerminalAction.newTab:
        if (directSession(session)) {
          if (ws.blockedReason != null) return _say(ws.blockedReason!);
          ws.openTab(
            TerminalTarget(
              id: session!.nodeId,
              name: session.nodeName,
              transport: session.backend,
              protocol: session.shell.label,
            ),
          );
          return;
        }
        final entries = terminalEntries(context.repo, ws.backend.isDemo);
        final same = entries.where(
          (e) => e.available && e.node.id == session?.nodeId,
        );
        final pick = same.isNotEmpty
            ? same.first
            : entries.where((e) => e.available).firstOrNull;
        if (pick != null) unawaited(_open(pick.target));
      case TerminalAction.closePane:
        if (session != null) unawaited(ws.closeSession(session));
      case TerminalAction.closeTab:
        final tab = ws.activeTab;
        if (tab != null) unawaited(ws.closeTab(tab));
      case TerminalAction.splitRight:
        if (session != null) {
          ws.split(
            session,
            Axis.horizontal,
            selfApprove: ws.backend.canSelfApprove(session.nodeId),
          );
        }
      case TerminalAction.splitDown:
        if (session != null) {
          ws.split(
            session,
            Axis.vertical,
            selfApprove: ws.backend.canSelfApprove(session.nodeId),
          );
        }
      case TerminalAction.nextTab:
        ws.next();
      case TerminalAction.previousTab:
        ws.previous();
      case TerminalAction.selectTab:
        if (index != null) ws.activate(index);
      case TerminalAction.overview:
        ws.setOverview(!ws.overview);
    }
  }

  /// 文件面板的内容：当前终端那台机器上的 Pod 文件。
  Widget? _filesPanel(BuildContext context, {VoidCallback? onClose}) {
    final session = _ws.activeSession;
    final live = context.repo.live;
    if (session == null || live == null) return null;
    final node = context.repo.nodeById(session.nodeId);
    return TerminalFilesPanel(
      nodeId: session.nodeId,
      nodeName: node?.name ?? session.nodeName,
      operations: live,
      pods: [
        for (final pod in context.repo.allPods)
          if (pod.nodeId == session.nodeId) pod,
      ],
      remoteTargets: [
        for (final node in context.repo.nodes)
          for (final pod in node.pods)
            if (live.accessFor(node.id).canUsePod(pod.id))
              RemotePodTarget(
                nodeId: node.id,
                nodeName: node.name,
                podId: pod.id,
                podName: pod.name,
              ),
      ],
      onClose: onClose,
      openSink: widget.downloadSink,
      defaultTarget: widget.downloadTarget,
    );
  }

  void _toggleFiles(BuildContext context, {required bool narrow}) {
    final current = _ws.activeSession;
    if (directSession(current)) {
      if (directFiles(current)) unawaited(browseDirect(context, current!));
      return;
    }
    final panel = _filesPanel(
      context,
      onClose: narrow ? null : () => setState(() => _filesOpen = false),
    );
    if (panel == null) {
      _say('这台设备没有可访问的 Pod 文件。');
      return;
    }
    if (narrow) {
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (sheetContext) => SizedBox(
          height: MediaQuery.sizeOf(sheetContext).height * 0.8,
          child: _filesPanel(
            sheetContext,
            onClose: () => Navigator.pop(sheetContext),
          ),
        ),
      );
      return;
    }
    setState(() {
      _filesOpen = !_filesOpen;
      if (_filesOpen) _aiOpen = false;
    });
  }

  /// AI 助手：工作在当前终端所在的设备上，读的是当前终端的屏幕。
  Widget _aiPanel(BuildContext context, {required VoidCallback onClose}) {
    final session = _ws.activeSession;
    final nodeId = session?.nodeId;
    final isLocal =
        nodeId != null && (context.repo.nodeById(nodeId)?.isSelf ?? false);
    final settings = context.settings;
    return TerminalAiPanel(
      key: ValueKey('assistant-${session?.localId}'),
      store: session?.aiStore ?? _standaloneStore,
      selectedText: () => session?.selectedOutput,
      nodeId: nodeId,
      nodeName: session?.nodeName ?? '',
      isLocal: isLocal,
      terminalScreen: (id) =>
          session?.nodeId == id ? terminalScreenText(session) : null,
      onClose: onClose,
      apiService: AiServiceChoice(
        endpoint: settings.aiEndpoint,
        model: settings.aiModel,
        protocol: settings.aiProtocol,
        apiKey: settings.aiApiKey.isEmpty ? null : settings.aiApiKey,
        bearerAuth: settings.aiBearerAuth,
      ),
      onSaveApi: settings.setAiService,
    );
  }

  void _closeAssistant() {
    final session = _ws.activeSession;
    setState(() => _aiOpen = false);
    session?.restoreInputFocus?.call();
  }

  void _showAssistant({bool requireSelection = false}) {
    final current = _ws.activeSession;
    final selected = current?.selectedOutput;
    if (requireSelection && selected == null) return;
    if (current != null && selected != null) {
      final chat = current.aiStore.conversationFor(current.nodeId);
      if (requireSelection || (chat.includeOutput && chat.attachment == null)) {
        chat.attach(
          prepareTerminalExcerpt(selected, selection: true),
          selection: true,
        );
      }
    }
    if (_narrow(context)) return _openAiSheet(context);
    setState(() {
      _aiOpen = true;
      _filesOpen = false;
      if (!_sideUserSized) _sideWidth = _aiDefault;
    });
  }

  /// 窄屏：AI 助手以底部弹层打开。
  void _openAiSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
        ),
        child: FractionallySizedBox(
          heightFactor: .91,
          child: ListenableBuilder(
            listenable: _ws,
            builder: (_, _) =>
                _aiPanel(context, onClose: () => Navigator.pop(sheetContext)),
          ),
        ),
      ),
    );
  }

  /// 设备清单会随网格快照变化，但只有列表本身需要跟着重建。把监听收窄到
  /// 这几块，避免每秒一次的节点/指标刷新把整个终端树（含每个 xterm）
  /// 重新构建一遍。
  Widget _withEntries(Widget Function(List<TerminalEntry> entries) builder) {
    final repo = context.repo;
    return ListenableBuilder(
      listenable: repo,
      builder: (context, _) => ListenableBuilder(
        listenable: _search,
        builder: (context, _) =>
            builder(terminalEntries(repo, _ws.backend.isDemo)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ws = _ws;
    final repo = context.repo;
    return ListenableBuilder(
      listenable: ws,
      builder: (context, _) {
        final c = context.cet;
        final demo = ws.backend.isDemo;
        final narrow = _narrow(context);
        // Wide: the device list is a side panel. Narrow: it replaces the
        // workspace while open, so a phone-sized window is never cramped.
        final wantsVault = _vaultOpen ?? !narrow;
        final fitBoth = MediaQuery.sizeOf(context).width >= 1070;
        final vaultOpen =
            wantsVault && (narrow || fitBoth || !(_aiOpen || _filesOpen));
        final vault = _withEntries(
          (entries) => _Vault(
            entries: entries,
            query: _search,
            demo: demo,
            onOpen: _open,
            // 窄屏上设备列表会整屏替换掉工作区，连顶栏也一起没了。
            // 不给一个明确的出口，用户就只能靠系统返回键猜着退出来。
            onClose: narrow ? () => setState(() => _vaultOpen = false) : null,
          ),
        );
        final direct = directSession(ws.activeSession);
        final canBrowse =
            !direct && ws.activeSession != null && repo.live != null;
        final overview = ws.overview && !ws.isEmpty;
        final main = Column(
          children: [
            _withEntries(
              (entries) => _TabStrip(
                entries: entries,
                vaultOpen: vaultOpen,
                onToggleVault: () => setState(() {
                  if (!narrow && !vaultOpen && !fitBoth) {
                    _aiOpen = false;
                    _filesOpen = false;
                  }
                  _vaultOpen = !vaultOpen;
                }),
                aiOpen: _aiOpen,
                onToggleAi: () {
                  if (narrow || !_aiOpen) {
                    _showAssistant();
                    return;
                  }
                  _closeAssistant();
                },
                filesOpen: !direct && _filesOpen,
                filesAvailable: canBrowse || directFiles(ws.activeSession),
                onToggleFiles: () => _toggleFiles(context, narrow: narrow),
                overviewOpen: overview,
                onToggleOverview: () {
                  if (ws.isEmpty) return;
                  ws.setOverview(!ws.overview);
                },
                onOpen: _open,
                onAction: _act,
              ),
            ),
            Expanded(
              child: overview
                  ? TerminalOverview(
                      workspace: ws,
                      onClose: () => ws.setOverview(false),
                    )
                  : ws.isEmpty
                  ? _withEntries(
                      (entries) =>
                          _Hub(entries: entries, demo: demo, onOpen: _open),
                    )
                  : _Workspace(
                      onAction: _act,
                      onFiles: () => _toggleFiles(context, narrow: narrow),
                    ),
            ),
            // 手机上补一排 Esc / Tab / Ctrl / 方向键：系统软键盘上没有这几个键，
            // 没有它们连中断一条命令、翻一条历史都做不到。
            if (narrow && ws.activeSession != null)
              TerminalExtraKeys(session: ws.activeSession!),
            const _StatusLine(),
          ],
        );
        return ColoredBox(
          color: c.surfaceBase,
          child: narrow
              ? (vaultOpen ? vault : main)
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final sideOpen = _aiOpen || (_filesOpen && canBrowse);
                    final railWidth = (constraints.maxWidth * .185).clamp(
                      226.0,
                      268.0,
                    );
                    final room =
                        constraints.maxWidth -
                        (vaultOpen ? railWidth : 0) -
                        468;
                    final maxSide = math.max(_sideMin, math.min(560.0, room));
                    final width = _sideWidth.clamp(_sideMin, maxSide);
                    return Row(
                      children: [
                        if (vaultOpen) SizedBox(width: railWidth, child: vault),
                        Expanded(
                          key: const ValueKey('terminal-stage'),
                          child: main,
                        ),
                        if (sideOpen) ...[
                          _SideResizeHandle(
                            onDrag: (dx) => setState(() {
                              _sideUserSized = true;
                              _sideWidth = (_sideWidth - dx).clamp(
                                _sideMin,
                                maxSide,
                              );
                            }),
                            onReset: () => setState(() {
                              _sideUserSized = false;
                              _sideWidth = _aiOpen ? _aiDefault : _sideDefault;
                            }),
                          ),
                          SizedBox(
                            width: width,
                            child: _aiOpen
                                ? _aiPanel(context, onClose: _closeAssistant)
                                : _filesPanel(
                                    context,
                                    onClose: () =>
                                        setState(() => _filesOpen = false),
                                  )!,
                          ),
                        ],
                      ],
                    );
                  },
                ),
        );
      },
    );
  }
}

/// 终端最近的屏幕文字（最多 200 行，去掉末尾的空行），给 AI 读。没有会话时为 null。
String? terminalScreenText(TerminalSession? session) {
  if (session == null) return null;
  final lines = session.terminal.buffer.lines;
  final start = lines.length > 200 ? lines.length - 200 : 0;
  final text = [for (var i = start; i < lines.length; i++) lines[i].getText()];
  while (text.isNotEmpty && text.last.trim().isEmpty) {
    text.removeLast();
  }
  return text.join('\n');
}

// ============================================================ device list

class _Vault extends StatelessWidget {
  const _Vault({
    required this.entries,
    required this.query,
    required this.demo,
    required this.onOpen,
    this.onClose,
  });

  final List<TerminalEntry> entries;
  final TextEditingController query;
  final bool demo;
  final Future<void> Function(TerminalTarget, {ShellChoice? shell}) onOpen;

  /// 窄屏上这份列表是整屏的，需要自己带一个返回按钮；桌面上它是侧栏，
  /// 由工具栏的开关负责收起，所以这里是 null。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final q = query.text.trim().toLowerCase();
    final shown = [
      for (final e in entries)
        if (q.isEmpty ||
            e.node.name.toLowerCase().contains(q) ||
            e.node.osVersion.toLowerCase().contains(q) ||
            e.node.os.name.contains(q))
          e,
    ];
    final m = context.metrics;
    final field = OutlineInputBorder(
      borderRadius: BorderRadius.circular(m.radiusSm),
      borderSide: BorderSide(color: c.borderSubtle),
    );
    final panel = Container(
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        border: Border(right: BorderSide(color: c.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(onClose == null ? 16 : 8, 15, 14, 9),
            child: Row(
              children: [
                if (onClose != null) ...[
                  _IconAction(
                    key: const ValueKey('terminal-vault-back'),
                    icon: Icons.arrow_back_rounded,
                    tooltip: '返回终端',
                    onTap: onClose,
                  ),
                  const SizedBox(width: 2),
                ],
                Text(
                  '终端设备',
                  style: context.text.titleSmall?.copyWith(
                    color: c.textPrimary,
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(width: 7),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: c.surfaceRaised,
                    borderRadius: BorderRadius.circular(99),
                    border: Border.all(color: c.borderSubtle),
                  ),
                  child: Text(
                    '${shown.length} 台',
                    style: context.text.labelSmall?.copyWith(
                      color: c.textMuted,
                      height: 1.4,
                      fontSize: 10,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 9),
            child: TextField(
              key: const ValueKey('terminal-vault-search'),
              controller: query,
              style: context.text.bodyMedium?.copyWith(color: c.textPrimary),
              cursorColor: c.brand,
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: c.surfaceRaised,
                hintText: '按名称或系统搜索',
                prefixIcon: Icon(
                  Icons.search_rounded,
                  size: 15,
                  color: c.textMuted,
                ),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 34,
                  minHeight: 30,
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                border: field,
                enabledBorder: field,
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(m.radiusSm),
                  borderSide: BorderSide(color: c.brand, width: 1.5),
                ),
              ),
            ),
          ),
          Expanded(
            child: shown.isEmpty
                ? Center(
                    child: Text(
                      entries.isEmpty ? '还没有设备' : '没有匹配的设备',
                      style: context.text.bodySmall,
                    ),
                  )
                : ListView(
                    padding: const EdgeInsets.only(bottom: 8),
                    children: [
                      for (final e in shown)
                        _VaultRow(entry: e, onOpen: onOpen),
                    ],
                  ),
          ),
          if (demo)
            Container(
              margin: const EdgeInsets.all(12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.warning.withValues(alpha: .08),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                '演示终端只显示模拟输出，不执行真实命令。',
                key: const ValueKey('terminal-demo-note'),
                style: context.text.bodySmall?.copyWith(color: c.warning),
              ),
            ),
        ],
      ),
    );
    return panel;
  }
}

class _VaultRow extends StatefulWidget {
  const _VaultRow({required this.entry, required this.onOpen});
  final TerminalEntry entry;
  final Future<void> Function(TerminalTarget, {ShellChoice? shell}) onOpen;

  @override
  State<_VaultRow> createState() => _VaultRowState();
}

class _VaultRowState extends State<_VaultRow> {
  bool _hover = false;

  Future<void> _menu(BuildContext context, Offset at) async {
    final entry = widget.entry;
    final node = entry.node;
    final shells = entry.target.shells;
    final choice = await showCetContextMenu(
      context,
      at,
      [
        CetMenuItem(
          id: 'open',
          label: '打开终端',
          icon: Icons.terminal_rounded,
          tone: CetMenuTone.brand,
          enabled: entry.available,
          hint: shells.isEmpty ? null : shells.first.label,
        ),
        if (shells.length > 1) ...[
          const CetMenuItem.separator(),
          for (var i = 0; i < shells.length; i++)
            CetMenuItem(
              id: 'shell-$i',
              label: '用 ${shells[i].label} 打开',
              icon: Icons.code_rounded,
              enabled: entry.available,
            ),
        ],
        const CetMenuItem.separator(),
        const CetMenuItem(
          id: 'copy-name',
          label: '复制设备名称',
          icon: Icons.content_copy_rounded,
        ),
        const CetMenuItem(
          id: 'copy-id',
          label: '复制设备 ID',
          icon: Icons.fingerprint_rounded,
        ),
      ],
      title: node.name,
      subtitle: entry.blockedReason ?? osText(node.os, node.osVersion),
    );
    if (choice == null || !context.mounted) return;
    switch (choice) {
      case 'open':
        await widget.onOpen(entry.target);
      case 'copy-name':
        await Clipboard.setData(ClipboardData(text: node.name));
      case 'copy-id':
        await Clipboard.setData(ClipboardData(text: node.id));
      default:
        final index = int.tryParse(choice.replaceFirst('shell-', ''));
        if (index != null && index >= 0 && index < shells.length) {
          await widget.onOpen(entry.target, shell: shells[index]);
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    final entry = widget.entry;
    final node = entry.node;
    final dim = !entry.available;
    final selected = context.terminals.activeSession?.nodeId == node.id;
    final radius = BorderRadius.circular(m.radiusSm);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        cursor: dim ? MouseCursor.defer : SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          // 二次点击也注册 TapRecognizer；其空的主点击动作不能暴露给无障碍。
          excludeFromSemantics: true,
          onSecondaryTapDown: (details) =>
              _menu(context, details.globalPosition),
          child: AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            curve: CetMotion.standard,
            decoration: BoxDecoration(
              color: selected
                  ? c.brandSoft
                  : _hover && !dim
                  ? c.surfaceRaised
                  : Colors.transparent,
              borderRadius: radius,
            ),
            child: InkWell(
              key: ValueKey('terminal-node-${node.id}'),
              borderRadius: radius,
              onTap: dim ? null : () => widget.onOpen(entry.target),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 9, 4, 9),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 31,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Center(
                            child: Icon(
                              switch (node.os.name.toLowerCase()) {
                                'android' || 'ios' => Icons.smartphone_rounded,
                                'linux' => Icons.dns_outlined,
                                _ => Icons.computer_rounded,
                              },
                              size: 20,
                              color: selected ? c.brand : c.textSecondary,
                            ),
                          ),
                          Positioned(
                            right: 0,
                            bottom: 2,
                            child: Container(
                              width: 9,
                              height: 9,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: selected
                                      ? c.brandSoft
                                      : c.surfaceSunken,
                                  width: 1.4,
                                ),
                                color: !node.online
                                    ? c.linkOff
                                    : node.path.kind.isRelayed
                                    ? c.warning
                                    : c.good,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  node.name,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.text.titleSmall?.copyWith(
                                    fontSize: 12.5,
                                    color: dim ? c.textMuted : c.textPrimary,
                                  ),
                                ),
                              ),
                              if (node.isSelf) ...[
                                const SizedBox(width: 6),
                                const Tag('本机'),
                              ],
                            ],
                          ),
                          const SizedBox(height: 1),
                          Text(
                            entry.blockedReason ??
                                osText(node.os, node.osVersion),
                            key: ValueKey('terminal-node-note-${node.id}'),
                            style: context.text.labelSmall?.copyWith(
                              fontSize: 11,
                              color: dim ? c.textMuted : c.textSecondary,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    if (!dim)
                      AnimatedOpacity(
                        duration: CetMotion.of(context, CetMotion.fast),
                        opacity: _hover ? 1 : 0.82,
                        child: PopupMenuButton<ShellChoice>(
                          tooltip: '选择 ${node.name} 的 shell',
                          padding: EdgeInsets.zero,
                          iconSize: 18,
                          splashRadius: 14,
                          icon: Icon(
                            Icons.more_horiz_rounded,
                            size: 18,
                            color: c.textMuted,
                          ),
                          onSelected: (shell) =>
                              widget.onOpen(entry.target, shell: shell),
                          itemBuilder: (_) => [
                            for (final shell in entry.target.shells)
                              PopupMenuItem(
                                value: shell,
                                child: Text('用 ${shell.label} 打开'),
                              ),
                          ],
                        ),
                      )
                    else
                      const SizedBox(width: 4),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ============================================================ empty state

class _Hub extends StatelessWidget {
  const _Hub({required this.entries, required this.demo, required this.onOpen});
  final List<TerminalEntry> entries;
  final bool demo;
  final Future<void> Function(TerminalTarget, {ShellChoice? shell}) onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    final usable = entries.where((entry) => entry.available).toList();
    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < 520;
        return Align(
          alignment: compact ? Alignment.topCenter : Alignment.center,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 850),
            child: SingleChildScrollView(
              padding: EdgeInsets.all(compact ? 16 : 32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: EdgeInsets.all(compact ? 8 : 10),
                        decoration: BoxDecoration(
                          color: palette.brandSoft,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.terminal_rounded,
                          size: compact ? 22 : 26,
                          color: palette.brand,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '打开一个终端',
                              style: compact
                                  ? context.text.headlineMedium
                                  : context.text.headlineLarge,
                            ),
                            const SizedBox(height: 3),
                            Text(
                              usable.isEmpty
                                  ? '当前没有可用设备'
                                  : '${usable.length} 台设备可用 · 点击后启动默认 Shell',
                              style: context.text.bodySmall?.copyWith(
                                color: palette.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (!kIsWeb) ...[
                    SizedBox(height: compact ? 10 : 16),
                    Material(
                      color: palette.surfaceRaised,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(color: palette.borderStrong),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const ValueKey('direct-hub'),
                        onTap: () => openDesk(context),
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: compact ? 12 : 16,
                          ),
                          child: Row(
                            children: [
                              Icon(Icons.dns_outlined, color: palette.brand),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'SSH 主机与工具',
                                      style: context.text.titleMedium?.copyWith(
                                        color: palette.brand,
                                      ),
                                    ),
                                    if (!compact)
                                      Text(
                                        'SSH / SFTP · Telnet · 串口 · 转发 · 命令片段',
                                        style: context.text.bodySmall,
                                      ),
                                  ],
                                ),
                              ),
                              Icon(
                                Icons.arrow_forward_rounded,
                                color: palette.brand,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                  SizedBox(height: compact ? 10 : 24),
                  if (usable.isEmpty)
                    _NoDevices(entries: entries, demo: demo)
                  else
                    LayoutBuilder(
                      builder: (context, area) {
                        final halves =
                            area.maxWidth >= 630 && usable.length > 1;
                        return Wrap(
                          spacing: 14,
                          runSpacing: compact ? 8 : 14,
                          children: [
                            for (final entry in usable)
                              SizedBox(
                                width: halves
                                    ? (area.maxWidth - 14) / 2
                                    : area.maxWidth,
                                child: _TargetRow(
                                  key: ValueKey(
                                    'terminal-card-${entry.node.id}',
                                  ),
                                  node: entry.node,
                                  spacious: halves,
                                  onOpen: () => onOpen(entry.target),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  if (demo && compact) ...[
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Icon(
                          Icons.info_outline_rounded,
                          size: 16,
                          color: palette.warning,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '演示模式下，终端不会执行真实命令。',
                            style: context.text.bodySmall?.copyWith(
                              color: palette.warning,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _TargetRow extends StatelessWidget {
  const _TargetRow({
    super.key,
    required this.node,
    required this.onOpen,
    required this.spacious,
  });
  final bool spacious;
  final MeshNode node;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    return Semantics(
      button: true,
      onTap: onOpen,
      label: '在${node.name}打开终端',
      child: ExcludeSemantics(
        child: PressFeedback(
          onTap: onOpen,
          hoveredLift: 0.025,
          builder: (context, state) {
            final active = state.hovered || state.focused;
            return AnimatedContainer(
              padding: EdgeInsets.symmetric(
                horizontal: spacious ? 19 : 13,
                vertical: spacious ? 24 : 10,
              ),
              duration: CetMotion.of(context, CetMotion.fast),
              decoration: BoxDecoration(
                color: palette.surfaceRaised,
                borderRadius: BorderRadius.circular(context.metrics.radiusMd),
                border: Border.all(
                  color: active ? palette.brand : palette.borderSubtle,
                ),
              ),
              child: Row(
                children: [
                  DevicePortrait(node: node, size: spacious ? 54 : 40),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          node.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: spacious
                              ? context.text.titleLarge
                              : context.text.titleSmall,
                        ),
                        if (spacious) const SizedBox(height: 3),
                        Text(
                          osText(node.os, node.osVersion),
                          overflow: TextOverflow.ellipsis,
                          style: context.text.bodySmall,
                        ),
                        if (spacious) ...[
                          const SizedBox(height: 2),
                          Text(
                            '默认 ${ShellChoice.forOs(node.os).first.label}',
                            overflow: TextOverflow.ellipsis,
                            style: context.text.labelSmall?.copyWith(
                              color: palette.textMuted,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (node.isSelf)
                    const Tag('本机')
                  else if (node.path.rttMs != null)
                    Tag(
                      '${node.path.rttMs} ms',
                      color: node.path.kind.isRelayed
                          ? palette.warning
                          : palette.good,
                    ),
                  const SizedBox(width: 12),
                  Icon(
                    Icons.arrow_forward_rounded,
                    size: 16,
                    color: active ? palette.brand : palette.textMuted,
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _NoDevices extends StatelessWidget {
  const _NoDevices({required this.entries, required this.demo});
  final List<TerminalEntry> entries;
  final bool demo;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        border: Border.all(color: c.borderSubtle),
        borderRadius: BorderRadius.circular(context.metrics.radiusMd),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final e in entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Text(
                '${e.node.name}：${e.blockedReason}',
                style: context.text.bodyMedium,
              ),
            ),
          if (entries.isEmpty)
            Text(
              demo ? '演示数据里没有设备。' : '还没有任何设备。先启动节点，或用短码加入一个网格。',
              style: context.text.bodyMedium,
            ),
        ],
      ),
    );
  }
}

// ============================================================ tabs

class _TabStrip extends StatelessWidget {
  const _TabStrip({
    required this.entries,
    required this.vaultOpen,
    required this.onToggleVault,
    required this.aiOpen,
    required this.onToggleAi,
    required this.filesOpen,
    required this.filesAvailable,
    required this.onToggleFiles,
    required this.overviewOpen,
    required this.onToggleOverview,
    required this.onOpen,
    required this.onAction,
  });

  final List<TerminalEntry> entries;
  final bool vaultOpen;
  final VoidCallback onToggleVault;
  final bool aiOpen;
  final VoidCallback onToggleAi;
  final bool filesOpen, filesAvailable, overviewOpen;
  final VoidCallback onToggleFiles, onToggleOverview;
  final Future<void> Function(TerminalTarget, {ShellChoice? shell}) onOpen;
  final void Function(TerminalAction, int?) onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final ws = context.terminals;
    final usable = entries.where((e) => e.available).toList();
    return LayoutBuilder(
      builder: (context, bounds) {
        // 手机上终端是全屏工作区，底边栏不在。这里的第一个按钮就是唯一的出口，
        // 所以画成返回箭头而不是宫格；同时收起分屏这类窄屏上没有意义的按钮，
        // 把宽度留给标签。
        final compact = bounds.maxWidth < 495;
        return Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: c.surfaceBase,
            border: Border(bottom: BorderSide(color: c.borderSubtle)),
          ),
          child: Row(
            children: [
              _IconAction(
                key: const ValueKey('terminal-back-menu'),
                icon: compact ? Icons.arrow_back_rounded : Icons.apps_rounded,
                tooltip: '主菜单',
                onTap: () => NavScope.of(context).push('/'),
              ),
              _IconAction(
                key: const ValueKey('terminal-toggle-files'),
                icon: filesOpen
                    ? Icons.folder_open_rounded
                    : Icons.folder_outlined,
                tooltip: filesOpen ? '收起文件面板' : '远端文件',
                selected: filesOpen,
                onTap: filesAvailable ? onToggleFiles : null,
              ),
              if (!kIsWeb && !compact)
                _IconAction(
                  key: const ValueKey('terminal-direct'),
                  icon: ws.activeSession?.recording == true
                      ? Icons.fiber_manual_record_rounded
                      : Icons.dns_outlined,
                  tooltip: 'SSH 主机与工具',
                  selected: directSession(ws.activeSession),
                  onTap: () => openDesk(context),
                ),
              _IconAction(
                key: const ValueKey('terminal-toggle-vault'),
                icon: vaultOpen
                    ? Icons.view_sidebar_rounded
                    : Icons.view_sidebar_outlined,
                tooltip: vaultOpen ? '收起设备列表' : '展开设备列表',
                onTap: onToggleVault,
              ),
              _ToolbarDivider(color: c.borderSubtle),
              Expanded(
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  children: [
                    for (var i = 0; i < ws.tabs.length; i++)
                      _TabChip(
                        key: ValueKey('terminal-tab-$i'),
                        tab: ws.tabs[i],
                        active: i == ws.activeIndex,
                        onTap: () => ws.activate(i),
                        onClose: () => ws.closeTab(ws.tabs[i]),
                        onMenu: (position) =>
                            _showTabMenu(context, ws, ws.tabs[i], position),
                      ),
                  ],
                ),
              ),
              _ToolbarDivider(color: c.borderSubtle),
              PopupMenuButton<TerminalEntry>(
                key: const ValueKey('terminal-new-tab'),
                tooltip: '新建终端',
                enabled: usable.isNotEmpty || (compact && !kIsWeb),
                padding: EdgeInsets.zero,
                icon: Icon(Icons.add_rounded, size: 20, color: c.textSecondary),
                onSelected: (entry) => onOpen(entry.target),
                itemBuilder: (_) => [
                  if (compact && !kIsWeb)
                    PopupMenuItem<TerminalEntry>(
                      key: const ValueKey('terminal-direct'),
                      onTap: () => openDesk(context),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.dns_outlined, size: 18),
                          SizedBox(width: 8),
                          Text('SSH 主机与工具'),
                        ],
                      ),
                    ),
                  for (final e in usable)
                    PopupMenuItem(value: e, child: Text(e.node.name)),
                ],
              ),
              // 手机上 11 个图标就占满了 390 宽，标签区被压成零。分屏及其同步输入
              // 在窄屏上没有意义，所以只在桌面保留，把宽度留给当前标签。
              if (!compact) ...[
                _IconAction(
                  key: const ValueKey('terminal-split-right'),
                  icon: Icons.vertical_split_rounded,
                  tooltip: '左右分屏',
                  onTap: ws.activeSession == null
                      ? null
                      : () => onAction(TerminalAction.splitRight, null),
                ),
                _IconAction(
                  key: const ValueKey('terminal-split-down'),
                  icon: Icons.horizontal_split_rounded,
                  tooltip: '上下分屏',
                  onTap: ws.activeSession == null
                      ? null
                      : () => onAction(TerminalAction.splitDown, null),
                ),
                _IconAction(
                  key: const ValueKey('terminal-toggle-sync-input'),
                  icon: Icons.keyboard_alt_rounded,
                  tooltip: ws.syncInput ? '关闭同步输入' : '同步输入（本标签所有窗格）',
                  selected: ws.syncInput,
                  onTap:
                      (ws.activeTab?.sessions.length ?? 0) < 2 && !ws.syncInput
                      ? null
                      : () => ws.setSyncInput(!ws.syncInput),
                ),
              ],
              _IconAction(
                key: const ValueKey('terminal-toggle-overview'),
                icon: overviewOpen
                    ? Icons.view_agenda_rounded
                    : Icons.grid_view_rounded,
                tooltip: overviewOpen ? '退出主终端' : '主终端（同时查看多个终端）',
                onTap: ws.isEmpty ? null : onToggleOverview,
              ),
              if (bounds.maxWidth >= 540 && !ws.isEmpty)
                _IconAction(
                  key: const ValueKey('terminal-cursor-options'),
                  icon: Icons.text_fields_rounded,
                  tooltip: '终端光标',
                  onTap: () => showCursorOptions(context),
                ),
              _ToolbarDivider(color: c.borderStrong.withValues(alpha: 0.5)),
              if (bounds.maxWidth >= 610)
                Tooltip(
                  message: aiOpen ? '收起 AI 助手' : 'AI 助手',
                  child: Material(
                    color: aiOpen ? c.brandSoft : c.surfaceRaised,
                    borderRadius: BorderRadius.circular(9),
                    child: InkWell(
                      key: const ValueKey('terminal-toggle-ai'),
                      borderRadius: BorderRadius.circular(9),
                      onTap: onToggleAi,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 7,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.auto_awesome_rounded,
                              size: 16,
                              color: c.brand,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'AI',
                              style: context.text.titleSmall?.copyWith(
                                color: c.brand,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                )
              else
                _IconAction(
                  key: const ValueKey('terminal-toggle-ai'),
                  icon: Icons.auto_awesome_rounded,
                  tooltip: aiOpen ? '收起 AI 助手' : 'AI 助手',
                  selected: aiOpen,
                  onTap: onToggleAi,
                ),
              const SizedBox(width: 4),
            ],
          ),
        );
      },
    );
  }
}

/// 工具栏里两组图标之间的细分隔线。
class _ToolbarDivider extends StatelessWidget {
  const _ToolbarDivider({required this.color});
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 1,
    height: 18,
    margin: const EdgeInsets.symmetric(horizontal: 3),
    color: color,
  );
}

extension on _TabStrip {
  Future<void> _showTabMenu(
    BuildContext context,
    TerminalWorkspace ws,
    TerminalTab tab,
    Offset position,
  ) async {
    final index = ws.tabs.indexOf(tab);
    final session = tab.active;
    final ended =
        session.phase == SessionPhase.ended ||
        session.phase == SessionPhase.failed;
    final choice = await showCetContextMenu(
      context,
      position,
      [
        const CetMenuItem(
          id: 'copyTitle',
          label: '复制标题',
          icon: Icons.content_copy_rounded,
        ),
        const CetMenuItem(
          id: 'copyScreen',
          label: '复制终端内容',
          icon: Icons.article_rounded,
        ),
        if (ended)
          const CetMenuItem(
            id: 'reconnect',
            label: '重新连接',
            icon: Icons.refresh_rounded,
            tone: CetMenuTone.brand,
          ),
        const CetMenuItem.separator(),
        const CetMenuItem(
          id: 'splitRight',
          label: '左右分屏',
          icon: Icons.vertical_split_rounded,
        ),
        const CetMenuItem(
          id: 'splitDown',
          label: '上下分屏',
          icon: Icons.horizontal_split_rounded,
        ),
        const CetMenuItem.separator(),
        CetMenuItem(
          id: 'close',
          label: '关闭标签',
          icon: Icons.close_rounded,
          tone: CetMenuTone.danger,
        ),
        CetMenuItem(
          id: 'closeOthers',
          label: '关闭其他标签',
          icon: Icons.tab_unselected_rounded,
          enabled: ws.tabs.length > 1,
        ),
        CetMenuItem(
          id: 'closeRight',
          label: '关闭右侧标签',
          icon: Icons.keyboard_tab_rounded,
          enabled: index >= 0 && index < ws.tabs.length - 1,
        ),
        const CetMenuItem(
          id: 'closeAll',
          label: '关闭所有标签',
          icon: Icons.layers_clear_rounded,
          tone: CetMenuTone.danger,
        ),
      ],
      title: tab.title,
      subtitle: session.nodeName,
    );
    if (choice == null || !context.mounted) return;
    switch (choice) {
      case 'copyTitle':
        await Clipboard.setData(ClipboardData(text: tab.title));
      case 'copyScreen':
        // The whole buffer, scrollback included: what the user sees is only part of it.
        await Clipboard.setData(
          ClipboardData(text: session.terminal.buffer.getText()),
        );
      case 'reconnect':
        await session.restart();
      case 'splitRight':
        ws.activate(index);
        onAction(TerminalAction.splitRight, null);
      case 'splitDown':
        ws.activate(index);
        onAction(TerminalAction.splitDown, null);
      case 'close':
        await ws.closeTab(tab);
      case 'closeOthers':
        await ws.closeOtherTabs(tab);
      case 'closeRight':
        await ws.closeTabsToRight(tab);
      case 'closeAll':
        for (final each in ws.tabs.toList()) {
          await ws.closeTab(each);
        }
    }
  }
}

class _IconAction extends StatefulWidget {
  const _IconAction({
    super.key,
    required this.icon,
    required this.tooltip,
    this.onTap,
    this.selected = false,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final bool selected;

  @override
  State<_IconAction> createState() => _IconActionState();
}

class _IconActionState extends State<_IconAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    final enabled = widget.onTap != null;
    final hovered = _hovered && enabled;
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.tooltip,
      onTap: widget.onTap,
      child: ExcludeSemantics(
        child: Tooltip(
          message: widget.tooltip,
          child: MouseRegion(
            cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: enabled ? (_) => setState(() => _hovered = true) : null,
            onExit: enabled ? (_) => setState(() => _hovered = false) : null,
            child: AnimatedContainer(
              duration: CetMotion.of(context, CetMotion.fast),
              width: 30,
              height: 30,
              margin: const EdgeInsets.symmetric(horizontal: 1),
              decoration: BoxDecoration(
                color: widget.selected
                    ? c.brandSoft
                    : hovered
                    ? c.textPrimary.withValues(alpha: 0.08)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(m.radiusSm),
                border: Border.all(
                  color: hovered ? c.borderSubtle : Colors.transparent,
                ),
              ),
              child: InkWell(
                onTap: widget.onTap,
                radius: 18,
                hoverColor: Colors.transparent,
                splashColor: c.brand.withValues(alpha: 0.18),
                highlightColor: c.brand.withValues(alpha: 0.12),
                // 保留 InkWell，便于测试和主题统一判断按钮是否可用。
                child: Icon(
                  widget.icon,
                  size: 17,
                  color: !enabled
                      ? c.disabledText
                      : widget.selected
                      ? c.brand
                      : hovered
                      ? c.textPrimary
                      : c.textSecondary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TabChip extends StatefulWidget {
  const _TabChip({
    super.key,
    required this.tab,
    required this.active,
    required this.onTap,
    required this.onClose,
    required this.onMenu,
  });
  final TerminalTab tab;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback onClose;
  final ValueChanged<Offset> onMenu;

  @override
  State<_TabChip> createState() => _TabChipState();
}

class _TabChipState extends State<_TabChip> {
  @override
  void initState() {
    super.initState();
    _revealActive();
  }

  @override
  void didUpdateWidget(covariant _TabChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) _revealActive();
  }

  void _revealActive() {
    if (!widget.active) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.active) return;
      Scrollable.ensureVisible(context, alignment: 0.5);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return ListenableBuilder(
      listenable: widget.tab.active,
      builder: (context, _) {
        final session = widget.tab.active;
        final (color, ring) = switch (session.phase) {
          SessionPhase.running => (c.good, false),
          SessionPhase.opening ||
          SessionPhase.awaitingApproval => (c.warning, true),
          SessionPhase.ended => (c.textMuted, true),
          SessionPhase.failed => (c.critical, false),
        };
        final radius = BorderRadius.circular(context.metrics.radiusSm + 2);
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Material(
            color: widget.active ? c.surfaceRaised : Colors.transparent,
            borderRadius: radius,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              excludeFromSemantics: true,
              onSecondaryTapUp: (details) =>
                  widget.onMenu(details.globalPosition),
              child: Semantics(
                button: true,
                selected: widget.active,
                child: InkWell(
                  borderRadius: radius,
                  hoverColor: c.textPrimary.withValues(alpha: 0.05),
                  onTap: widget.onTap,
                  child: Container(
                    height: 30,
                    constraints: const BoxConstraints(
                      maxWidth: 220,
                      minWidth: 110,
                    ),
                    padding: const EdgeInsets.only(left: 10, right: 3),
                    decoration: BoxDecoration(
                      borderRadius: radius,
                      border: Border.all(
                        color: widget.active
                            ? c.borderStrong
                            : Colors.transparent,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        StatusDot(color: color, ring: ring, size: 7),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            widget.tab.title,
                            overflow: TextOverflow.ellipsis,
                            style: context.text.labelLarge?.copyWith(
                              color: widget.active
                                  ? c.textPrimary
                                  : c.textSecondary,
                              fontWeight: widget.active
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        Tooltip(
                          message: '关闭标签',
                          child: InkResponse(
                            key: ValueKey(
                              'terminal-tab-close-${widget.tab.id}',
                            ),
                            onTap: widget.onClose,
                            radius: 12,
                            child: SizedBox(
                              width: 24,
                              height: 24,
                              child: Icon(
                                Icons.close_rounded,
                                size: 14,
                                color: c.textMuted,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// ============================================================ status line

class _StatusLine extends StatelessWidget {
  const _StatusLine();

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final ws = context.terminals;
    return ListenableBuilder(
      listenable: ws.activeSession ?? ws,
      builder: (context, _) {
        final s = ws.activeSession;
        final text = s == null
            ? '没有打开的终端'
            : '${switch (s.phase) {
                    SessionPhase.running => '运行中',
                    SessionPhase.opening => '正在打开',
                    SessionPhase.awaitingApproval => '等待批准',
                    SessionPhase.ended => '已结束',
                    SessionPhase.failed => '失败',
                  }} · ${s.nodeName} · ${s.shell.label} · ${s.cols}×${s.rows}'
                  '${ws.syncInput ? ' · 同步输入' : ''}';
        final (dot, ring) = switch (s?.phase) {
          SessionPhase.running => (c.good, false),
          SessionPhase.opening ||
          SessionPhase.awaitingApproval => (c.warning, true),
          SessionPhase.ended => (c.textMuted, true),
          SessionPhase.failed => (c.critical, false),
          null => (c.textMuted, true),
        };
        return Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: c.surfaceBase,
            border: Border(top: BorderSide(color: c.borderSubtle)),
          ),
          child: Row(
            children: [
              StatusDot(color: dot, ring: ring, size: 5),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  key: const ValueKey('terminal-status'),
                  overflow: TextOverflow.ellipsis,
                  style: context.text.labelSmall?.copyWith(
                    fontSize: 11.5,
                    color: c.textMuted,
                  ),
                ),
              ),
              if (s?.recording == true)
                Text(
                  '● 录制中  ',
                  style: context.text.labelSmall?.copyWith(color: c.critical),
                ),
              if (s?.backend.isDemo ?? ws.backend.isDemo)
                Text(
                  '演示终端',
                  style: context.text.labelSmall?.copyWith(
                    fontSize: 11,
                    color: c.warning,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================ panes

class _Workspace extends StatelessWidget {
  const _Workspace({required this.onAction, required this.onFiles});
  final void Function(TerminalAction, int?) onAction;
  final VoidCallback onFiles;

  @override
  Widget build(BuildContext context) {
    final ws = context.terminals;
    final tab = ws.activeTab;
    if (tab == null) return const SizedBox.shrink();
    final multi = tab.sessions.length > 1;
    Widget build(PaneNode node) => switch (node) {
      PaneLeaf(:final session) => _Pane(
        key: GlobalObjectKey(session),
        session: session,
        active: tab.active == session,
        showHeader: multi,
        onAction: onAction,
        onFiles: onFiles,
      ),
      PaneSplit() => ResizableSplit(
        axis: node.axis,
        ratio: node.ratio,
        gripKey: const ValueKey('terminal-divider'),
        first: build(node.first),
        second: build(node.second),
        onRatio: (ratio) => ws.resizeSplit(node, ratio),
      ),
    };
    return build(tab.root);
  }
}

class _Pane extends StatefulWidget {
  const _Pane({
    super.key,
    required this.session,
    required this.active,
    required this.showHeader,
    required this.onAction,
    required this.onFiles,
  });
  final TerminalSession session;
  final bool active;
  final bool showHeader;
  final void Function(TerminalAction, int?) onAction;
  final VoidCallback onFiles;

  @override
  State<_Pane> createState() => _PaneState();
}

class _PaneState extends State<_Pane> {
  final _focus = FocusNode(debugLabel: 'terminal-pane');
  final _terminalKey = GlobalKey<TerminalViewState>();
  TerminalController get _controller => widget.session.viewController;
  final _scroll = ScrollController();
  final _searchBarKey = GlobalKey();

  /// 搜索框和它的节点活得和窗格一样久：关掉搜索条时只是不再显示，
  /// 免得反复开关时焦点节点在树里被销毁重建。
  final _searchText = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'terminal-search');

  /// Null 表示搜索条关着。
  TerminalSearch? _search;

  @override
  void initState() {
    super.initState();
    widget.session.restoreInputFocus = _grabFocus;
    terminalPack.addListener(_packChanged);
    if (widget.active) _grabFocus();
  }

  @override
  void didUpdateWidget(_Pane old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      if (old.session.restoreInputFocus == _grabFocus) {
        old.session.restoreInputFocus = null;
      }
      widget.session.restoreInputFocus = _grabFocus;
    }
    if (widget.active && !old.active) _grabFocus();
  }

  void _packChanged() {
    if (mounted) setState(() {});
  }

  void _grabFocus() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && widget.active && widget.session.isRunning) {
      _focus.requestFocus();
    }
  });

  @override
  void dispose() {
    if (widget.session.restoreInputFocus == _grabFocus) {
      widget.session.restoreInputFocus = null;
    }
    _focus.dispose();
    terminalPack.removeListener(_packChanged);
    _scroll.dispose();
    _searchText.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    // The one chord the terminal must never swallow: pull the plug.
    if (isEmergencyChord(event)) {
      emergencyRecall(context);
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    final mac = CetShortcut.isMac(context.platform);
    if (event.logicalKey == LogicalKeyboardKey.keyI &&
        keys.isShiftPressed &&
        !keys.isAltPressed &&
        (mac
            ? keys.isMetaPressed && !keys.isControlPressed
            : keys.isControlPressed && !keys.isMetaPressed)) {
      final page = context.findAncestorStateOfType<_TerminalPageState>();
      if (page != null) {
        if (page._aiOpen) {
          page._closeAssistant();
        } else {
          page._showAssistant();
        }
        return KeyEventResult.handled;
      }
    }
    if (isTerminalSearchShortcut(
      event.logicalKey,
      mac: mac,
      meta: keys.isMetaPressed,
      control: keys.isControlPressed,
      shift: keys.isShiftPressed,
      alt: keys.isAltPressed,
    )) {
      _openSearch();
      return KeyEventResult.handled;
    }
    if (_search != null && event.logicalKey == LogicalKeyboardKey.escape) {
      _closeSearch();
      return KeyEventResult.handled;
    }
    final match = matchTerminalShortcut(
      event.logicalKey,
      mac: mac,
      meta: keys.isMetaPressed,
      control: keys.isControlPressed,
      shift: keys.isShiftPressed,
      alt: keys.isAltPressed,
    );
    if (match == null) return KeyEventResult.ignored;
    widget.onAction(match.action, match.index);
    return KeyEventResult.handled;
  }

  // ── 回滚缓冲搜索

  void _openSearch() {
    if (_search != null) {
      _searchFocus.requestFocus();
      return;
    }
    setState(() {
      _search = TerminalSearch();
      _searchText.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _closeSearch() {
    if (_search == null) return;
    setState(() => _search = null);
    _controller.clearSelection();
    if (widget.session.isRunning) _focus.requestFocus();
  }

  void _runSearch(String text) {
    final search = _search;
    if (search == null) return;
    final buffer = widget.session.terminal.buffer.lines;
    final lines = [for (var i = 0; i < buffer.length; i++) buffer[i].getText()];
    setState(() => search.search(lines, text));
    _selectCurrentHit();
  }

  void _stepSearch({required bool forward}) {
    final search = _search;
    if (search == null) return;
    setState(() => forward ? search.next() : search.previous());
    _selectCurrentHit();
  }

  /// 选中当前命中并把它滚到视口中间附近。
  void _selectCurrentHit() {
    final hit = _search?.hit;
    final buffer = widget.session.terminal.buffer;
    if (hit == null || hit.line >= buffer.lines.length) {
      _controller.clearSelection();
      return;
    }
    final line = buffer.lines[hit.line];
    _controller.setSelection(
      line.createAnchor(terminalSearchCellOffset(line, hit.column)),
      line.createAnchor(terminalSearchCellOffset(line, hit.end)),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _scrollToLine(hit.line);
    });
  }

  void _scrollToLine(int line) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    final totalLines = widget.session.terminal.buffer.lines.length;
    final max = position.maxScrollExtent;
    // 滚动范围正好是「内容高度 - 视口高度」，由此反推行高，不用去猜字体度量。
    final lineHeight = max <= 0
        ? 0.0
        : (max + position.viewportDimension) / totalLines;
    final offset = terminalSearchScrollOffset(
      line: line,
      totalLines: totalLines,
      lineHeight: lineHeight,
      viewportHeight: position.viewportDimension,
    );
    _scroll.jumpTo(offset.clamp(position.minScrollExtent, max));
  }

  /// 点在搜索条上时不要抢走它的键盘焦点。
  bool _insideSearchBar(Offset global) {
    final box = _searchBarKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    final local = box.globalToLocal(global);
    return (Offset.zero & box.size).contains(local);
  }

  Future<void> _menu(Offset at) async {
    final session = widget.session;
    final ws = context.terminals;
    final copyable = _controller.selection != null;
    final choice = await showCetContextMenu(
      context,
      at,
      [
        CetMenuItem(
          id: 'copy',
          label: '复制',
          icon: Icons.content_copy_rounded,
          enabled: copyable,
        ),
        if (copyable)
          const CetMenuItem(
            id: 'explain',
            label: '用 AI 解释选区',
            icon: Icons.auto_awesome_rounded,
          ),
        const CetMenuItem(
          id: 'paste',
          label: '粘贴',
          icon: Icons.content_paste_rounded,
        ),
        const CetMenuItem(
          id: 'saveScreen',
          label: '保存当前屏幕',
          icon: Icons.save_alt_rounded,
        ),
        const CetMenuItem(
          id: 'selectAll',
          label: '全选屏幕内容',
          icon: Icons.select_all_rounded,
        ),
        CetMenuItem(
          id: 'search',
          label: '搜索…',
          icon: Icons.search_rounded,
          hint: CetShortcut.isMac(context.platform) ? '⌘F' : 'Ctrl+Shift+F',
        ),
        const CetMenuItem(
          id: 'clear',
          label: '清屏',
          icon: Icons.cleaning_services_rounded,
        ),
        const CetMenuItem(
          id: 'clearScrollback',
          label: '清空回滚缓冲',
          icon: Icons.vertical_align_center_rounded,
        ),
        const CetMenuItem.separator(),
        const CetMenuItem(
          id: 'files',
          label: '远端文件…',
          icon: Icons.folder_open_rounded,
          tone: CetMenuTone.brand,
        ),
        if (ws.syncInput) ...[
          const CetMenuItem.separator(),
          const CetMenuItem(
            id: 'syncOff',
            label: '关闭同步输入',
            icon: Icons.keyboard_alt_rounded,
          ),
        ],
        const CetMenuItem.separator(),
        const CetMenuItem(
          id: 'cursor',
          label: '终端光标',
          icon: Icons.text_fields_rounded,
        ),
        CetMenuItem(
          id: 'fontBigger',
          label: '放大字体',
          icon: Icons.text_increase_rounded,
          hint: '${ws.fontSize.round()} px',
          enabled: ws.fontSize < TerminalWorkspace.maxFontSize,
        ),
        CetMenuItem(
          id: 'fontSmaller',
          label: '缩小字体',
          icon: Icons.text_decrease_rounded,
          hint: '${ws.fontSize.round()} px',
          enabled: ws.fontSize > TerminalWorkspace.minFontSize,
        ),
        const CetMenuItem(
          id: 'fontReset',
          label: '恢复默认字号',
          icon: Icons.text_fields_rounded,
        ),
        const CetMenuItem.separator(),
        const CetMenuItem(
          id: 'right',
          label: '向右分屏',
          icon: Icons.vertical_split_rounded,
        ),
        const CetMenuItem(
          id: 'down',
          label: '向下分屏',
          icon: Icons.horizontal_split_rounded,
        ),
        const CetMenuItem(
          id: 'close',
          label: '关闭此窗格',
          icon: Icons.close_rounded,
          tone: CetMenuTone.danger,
        ),
      ],
      title: session.nodeName,
      subtitle: session.shell.label,
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case 'copy':
        final range = _controller.selection;
        if (range != null) {
          await Clipboard.setData(
            ClipboardData(text: session.terminal.buffer.getText(range)),
          );
          _controller.clearSelection();
        }
      case 'explain':
        if (ws.activeSession == session) {
          context.findAncestorStateOfType<_TerminalPageState>()?._showAssistant(
            requireSelection: true,
          );
        }
      case 'paste':
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        final text = data?.text;
        if (text != null && text.isNotEmpty) session.terminal.paste(text);
      case 'saveScreen':
        await saveScreen(context, visibleScreen(session.terminal, _scroll));
      case 'selectAll':
        await Clipboard.setData(
          ClipboardData(text: session.terminal.buffer.getText()),
        );
      case 'search':
        _openSearch();
      case 'clear':
        session.send('\x0c');
      case 'clearScrollback':
        session.clearScrollback();
      case 'files':
        widget.onFiles();
      case 'syncOff':
        ws.setSyncInput(false);
      case 'cursor':
        await showCursorOptions(context);
      case 'fontBigger':
        ws.setFontSize(ws.fontSize + 1);
      case 'fontSmaller':
        ws.setFontSize(ws.fontSize - 1);
      case 'fontReset':
        ws.setFontSize(13);
      case 'right':
        widget.onAction(TerminalAction.splitRight, null);
      case 'down':
        widget.onAction(TerminalAction.splitDown, null);
      case 'close':
        widget.onAction(TerminalAction.closePane, null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final ws = context.terminals;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final theme = terminalThemeFor(c, dark: dark, customCursor: true);
    final session = widget.session;
    return ListenableBuilder(
      listenable: session,
      builder: (context, _) {
        final running =
            session.isRunning || session.phase == SessionPhase.ended;
        return Listener(
          // Any click in a pane gives it the keyboard.
          onPointerDown: (event) {
            ws.focus(session);
            if (!session.isRunning) return;
            if (_search != null && _insideSearchBar(event.position)) return;
            _focus.requestFocus();
          },
          child: Padding(
            padding: widget.showHeader
                ? const EdgeInsets.all(4)
                : EdgeInsets.zero,
            child: Container(
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: theme.background,
                borderRadius: BorderRadius.circular(widget.showHeader ? 10 : 0),
                border: widget.showHeader
                    ? Border.all(
                        color: widget.active
                            ? c.brand.withValues(alpha: .72)
                            : c.borderSubtle,
                      )
                    : null,
              ),
              child: Column(
                children: [
                  if (widget.showHeader)
                    _PaneHeader(
                      session: session,
                      active: widget.active,
                      onAction: widget.onAction,
                    ),
                  Expanded(
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: KeyCaptureScope(
                            child: TerminalSurface(
                              key: ValueKey('terminal-view-${session.localId}'),
                              viewKey: _terminalKey,
                              active: widget.active,
                              running: session.isRunning && !session.recovering,
                              view: TerminalView(
                                session.terminal,
                                key: _terminalKey,
                                backgroundOpacity: 0,
                                controller: _controller,
                                scrollController: _scroll,
                                focusNode: _focus,
                                theme: theme,
                                textStyle: terminalStyle(size: ws.fontSize),
                                padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
                                autofocus: widget.active,
                                hardwareKeyboardOnly: false,
                                onKeyEvent: _onKey,
                                onTapUp: (details, cell) {
                                  final keys = HardwareKeyboard.instance;
                                  if (!session.isRunning ||
                                      (!keys.isControlPressed &&
                                          !keys.isMetaPressed)) {
                                    return;
                                  }
                                  final buffer = session.terminal.buffer;
                                  if (cell.y < 0 ||
                                      cell.y >= buffer.lines.length) {
                                    return;
                                  }
                                  final line = buffer.lines[cell.y];
                                  final command = archiveCommand(
                                    line.getText(),
                                    line
                                        .getText(
                                          0,
                                          cell.x.clamp(0, line.length),
                                        )
                                        .length,
                                    session.media.parser.cwd,
                                  );
                                  if (command != null) {
                                    session.send(command);
                                  }
                                },
                                onSecondaryTapDown: (details, _) =>
                                    _menu(details.globalPosition),
                              ),
                            ),
                          ),
                        ),
                        Positioned.fill(
                          child: MediaLayer(
                            session.media,
                            session.terminal,
                            _scroll,
                          ),
                        ),
                        if (terminalPack.value case final pack?)
                          Positioned.fill(
                            child: KeywordLayer(
                              session.terminal,
                              _scroll,
                              pack,
                            ),
                          ),
                        if (_search != null)
                          Positioned(
                            top: 8,
                            right: 8,
                            child: TerminalSearchBar(
                              key: _searchBarKey,
                              controller: _searchText,
                              focusNode: _searchFocus,
                              summary: _search!.summary,
                              onChanged: _runSearch,
                              onPrevious: () => _stepSearch(forward: false),
                              onNext: () => _stepSearch(forward: true),
                              onClose: _closeSearch,
                            ),
                          ),
                        if (!running) _Overlay(session: session, theme: theme),
                        if (session.recovering)
                          Positioned(
                            top: 8,
                            left: 10,
                            right: 10,
                            child: Material(
                              color: c.surfaceRaised,
                              borderRadius: BorderRadius.circular(12),
                              child: ListTile(
                                dense: true,
                                leading: Icon(
                                  Icons.wifi_off_rounded,
                                  color: c.warning,
                                ),
                                title: const Text('正在恢复原会话'),
                                subtitle: const Text('输入已暂停，未发送的按键不会重放'),
                                trailing: IconButton(
                                  tooltip: '立即重试',
                                  onPressed: session.wake,
                                  icon: const Icon(Icons.refresh_rounded),
                                ),
                              ),
                            ),
                          ),
                        if (session.phase == SessionPhase.ended)
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: _EndedBar(session: session),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PaneHeader extends StatelessWidget {
  const _PaneHeader({
    required this.session,
    required this.active,
    required this.onAction,
  });
  final TerminalSession session;
  final bool active;
  final void Function(TerminalAction, int?) onAction;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final (dot, ring) = switch (session.phase) {
      SessionPhase.running => (c.good, false),
      SessionPhase.opening ||
      SessionPhase.awaitingApproval => (c.warning, true),
      SessionPhase.ended => (c.textMuted, true),
      SessionPhase.failed => (c.critical, false),
    };
    return Container(
      height: 27,
      padding: const EdgeInsets.only(left: 9),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        border: Border(
          left: BorderSide(
            width: 2,
            color: active ? c.brand : Colors.transparent,
          ),
          bottom: BorderSide(color: c.borderSubtle),
        ),
      ),
      child: Row(
        children: [
          StatusDot(color: dot, ring: ring, size: 6),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              session.label,
              overflow: TextOverflow.ellipsis,
              style: context.text.labelMedium?.copyWith(
                color: active ? c.textPrimary : c.textMuted,
              ),
            ),
          ),
          InkResponse(
            key: ValueKey('terminal-pane-close-${session.localId}'),
            onTap: () => onAction(TerminalAction.closePane, null),
            radius: 12,
            child: SizedBox(
              width: 24,
              height: 24,
              child: Icon(Icons.close_rounded, size: 13, color: c.textMuted),
            ),
          ),
        ],
      ),
    );
  }
}

/// Covers the pane while there is no shell to show: connecting, waiting for
/// the host owner, or a failure.
class _Overlay extends StatelessWidget {
  const _Overlay({required this.session, required this.theme});
  final TerminalSession session;
  final TerminalTheme theme;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final ws = context.terminals;
    final body = switch (session.phase) {
      SessionPhase.opening => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(height: 12),
          Text(
            '正在打开 ${session.nodeName} 的终端…',
            style: context.text.bodyLarge?.copyWith(color: theme.foreground),
          ),
        ],
      ),
      SessionPhase.awaitingApproval => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '等待宿主所有者批准',
            style: context.text.titleLarge?.copyWith(color: theme.foreground),
          ),
          const SizedBox(height: 8),
          SelectableText(
            '审批 ID：${session.approvalId}\n请在 ${session.nodeName} 上批准（活动页，或 cet approve <审批 ID>）。批准后终端会自动出现。',
            textAlign: TextAlign.center,
            style: context.text.bodyMedium?.copyWith(color: theme.foreground),
          ),
          const SizedBox(height: 12),
          TermAction('取消', onTap: () => ws.closeSession(session)),
        ],
      ),
      SessionPhase.failed => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '没能打开终端',
            style: context.text.titleLarge?.copyWith(color: c.critical),
          ),
          const SizedBox(height: 8),
          SelectableText(
            session.message ?? '未知错误',
            key: const ValueKey('terminal-failure'),
            textAlign: TextAlign.center,
            style: context.text.bodyMedium?.copyWith(color: theme.foreground),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            children: [
              TermAction(
                '重试',
                key: const ValueKey('terminal-retry'),
                tone: ActionTone.primary,
                onTap: () => session.restart(
                  selfApprove: ws.backend.canSelfApprove(session.nodeId),
                ),
              ),
              for (final shell in session.shellOptions)
                if (shell.program != session.shell.program)
                  TermAction(
                    '改用 ${shell.label}',
                    onTap: () {
                      session.shell = shell;
                      session.restart(
                        selfApprove: ws.backend.canSelfApprove(session.nodeId),
                      );
                    },
                  ),
              TermAction('关闭', onTap: () => ws.closeSession(session)),
            ],
          ),
        ],
      ),
      _ => const SizedBox.shrink(),
    };
    return Positioned.fill(
      child: ColoredBox(
        color: theme.background.withValues(alpha: 0.94),
        child: Center(
          child: Padding(padding: const EdgeInsets.all(24), child: body),
        ),
      ),
    );
  }
}

class _EndedBar extends StatelessWidget {
  const _EndedBar({required this.session});
  final TerminalSession session;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final ws = context.terminals;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: c.surfaceRaised,
      child: Row(
        children: [
          Expanded(
            child: Text(
              session.message ?? '会话已结束',
              style: context.text.bodySmall,
            ),
          ),
          TermAction(
            '重新打开',
            key: const ValueKey('terminal-reopen'),
            tone: ActionTone.primary,
            onTap: () => session.restart(
              selfApprove: ws.backend.canSelfApprove(session.nodeId),
            ),
          ),
          const SizedBox(width: 8),
          TermAction('关闭', onTap: () => ws.closeSession(session)),
        ],
      ),
    );
  }
}

/// 右侧栏左边的拖拽把手：拖动改宽度，双击恢复默认。
/// 平时只是一条 1px 分隔线，指针移上去变宽、变亮，告诉用户这里可以拖。
class _SideResizeHandle extends StatefulWidget {
  const _SideResizeHandle({required this.onDrag, required this.onReset});

  /// 水平拖动量（向右为正）。右栏在右边，所以实际宽度要反着算。
  final ValueChanged<double> onDrag;
  final VoidCallback onReset;

  @override
  State<_SideResizeHandle> createState() => _SideResizeHandleState();
}

class _SideResizeHandleState extends State<_SideResizeHandle> {
  bool _hover = false;
  bool _dragging = false;

  void _setDragging(bool value) {
    if (_dragging != value) setState(() => _dragging = value);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final active = _hover || _dragging;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => _setDragging(true),
        onHorizontalDragEnd: (_) => _setDragging(false),
        onHorizontalDragCancel: () => _setDragging(false),
        onHorizontalDragUpdate: (details) => widget.onDrag(details.delta.dx),
        onDoubleTap: widget.onReset,
        child: Semantics(
          label: '拖动调整右侧栏宽度，双击恢复默认',
          child: SizedBox(
            width: 12,
            child: Center(
              child: AnimatedContainer(
                duration: CetMotion.of(context, CetMotion.fast),
                curve: CetMotion.standard,
                width: active ? 2 : 1,
                decoration: BoxDecoration(
                  color: active ? c.brand : c.borderSubtle,
                  boxShadow: active
                      ? [
                          BoxShadow(
                            color: c.brand.withValues(alpha: 0.32),
                            blurRadius: 6,
                          ),
                        ]
                      : null,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
