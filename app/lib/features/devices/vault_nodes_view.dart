import 'package:flutter/cupertino.dart' show CupertinoIcons, CupertinoTextField;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../data/mesh_repository.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/motion.dart';
import '../../design/widgets/link_line.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/mesh_orbit.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/tokens.dart';
import '../../design/widgets/context_menu.dart';
import '../../design/widgets/device_visuals.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/segmented.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';
import '../compute/capsule_dialog.dart';
import '../compute/create_pod_sheet.dart';
import '../overview/mesh_topology_page.dart';
import '../pairing/add_device_dialog.dart';
import '../pairing/join_with_code_dialog.dart';
import '../session/remote_session_page.dart';
import 'device_detail.dart';

enum VaultNodeFilter { all, online, relayed, offline }

enum VaultLayoutMode { grid, list, topology }

/// 首页和设备管理页共用搜索、筛选、多选和节点操作。
class VaultNodesView extends StatefulWidget {
  const VaultNodesView({
    super.key,
    this.initialSelectedId,
    this.showTopologyToggle = false,
    this.initialMode = VaultLayoutMode.grid,
    this.onModeChanged,
    this.filter,
    this.onFilterChanged,
  });

  final String? initialSelectedId;
  final bool showTopologyToggle;
  final VaultLayoutMode initialMode;
  final ValueChanged<VaultLayoutMode>? onModeChanged;
  final VaultNodeFilter? filter;
  final ValueChanged<VaultNodeFilter>? onFilterChanged;

  @override
  State<VaultNodesView> createState() => _VaultNodesViewState();
}

class _VaultNodesViewState extends State<VaultNodesView> {
  final TextEditingController _search = TextEditingController();
  final ScrollController _scroll = ScrollController();

  VaultNodeFilter _localFilter = VaultNodeFilter.all;
  VaultNodeFilter get _filter => widget.filter ?? _localFilter;
  void _setFilter(VaultNodeFilter f) {
    if (widget.onFilterChanged != null) {
      widget.onFilterChanged!(f);
    } else {
      setState(() => _localFilter = f);
    }
  }

  late VaultLayoutMode _layout = widget.initialMode;
  void _changeLayout(VaultLayoutMode value) {
    setState(() {
      _layout = value;
      if (value == VaultLayoutMode.topology) {
        _multiSelect = false;
        _checked.clear();
        _inspectedId = null;
      }
    });
    widget.onModeChanged?.call(value);
  }

  bool _multiSelect = false;
  final Set<String> _checked = <String>{};
  String? _inspectedId;

  @override
  void initState() {
    super.initState();
    _inspectedId = widget.initialSelectedId;
  }

  @override
  void didUpdateWidget(covariant VaultNodesView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialSelectedId != oldWidget.initialSelectedId &&
        widget.initialSelectedId != null) {
      _inspectedId = widget.initialSelectedId;
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool _matchesFilter(MeshNode node) => switch (_filter) {
    VaultNodeFilter.all => true,
    VaultNodeFilter.online => node.online,
    VaultNodeFilter.relayed => node.online && node.path.kind.isRelayed,
    VaultNodeFilter.offline => !node.online,
  };

  bool _matchesQuery(MeshNode node, String q) {
    if (q.isEmpty) return true;
    final hay =
        '${node.name} ${node.id} ${osText(node.os, node.osVersion)} ${node.hardware}'
            .toLowerCase();
    return hay.contains(q);
  }

  void _quickConnect(
    MeshRepository repo,
    List<MeshNode> visible,
    bool canInspect,
  ) {
    final raw = _search.text.trim();
    final shortCode = RegExp(r'^[A-Za-z0-9]{4}-[A-Za-z0-9]{4}$');
    if (shortCode.hasMatch(raw)) {
      showJoinWithCodeDialog(context, initialCode: raw);
      return;
    }
    final target =
        visible
            .where((n) => n.online && repo.canUseTerminal(n.id))
            .firstOrNull ??
        visible.where((n) => n.online).firstOrNull ??
        visible.firstOrNull;
    if (target == null) {
      if (raw.isEmpty) {
        showAddDeviceDialog(context);
      }
      return;
    }
    if (target.online && repo.canUseTerminal(target.id)) {
      context.nav.go(Dest.terminal, nodeId: target.id);
    } else {
      _handleNodeTap(target, canInspect);
    }
  }

  void _openCapsuleOrPods(MeshRepository repo) {
    if (!repo.coreInfo.isLive) {
      showCreatePodSheet(context, ephemeral: true);
    } else if (repo.live != null &&
        repo.nodes.any((node) => repo.manages(node.id))) {
      showCapsuleDialog(context);
    } else {
      context.nav.go(Dest.compute, computeTab: 0);
    }
  }

  void _openFullTopology({String? selectedId}) {
    final nav = context.nav;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MeshTopologyPage(
          nav: nav,
          onlineOnly: _filter == VaultNodeFilter.online,
          selectedId: selectedId,
        ),
      ),
    );
  }

  Future<void> _showNodeMenu(
    BuildContext context,
    MeshRepository repo,
    MeshNode node,
    Offset at,
  ) async {
    final canTerminal = node.online && repo.canUseTerminal(node.id);
    final caps = repo.capabilitiesFor(node.id);
    final canScreen =
        node.online &&
        !node.isSelf &&
        (repo.live == null ||
            (repo.live!.accessFor(node.id).allows('screen') &&
                caps.screenCapture));
    final choice = await showCetContextMenu(
      context,
      at,
      [
        const CetMenuItem(
          id: 'detail',
          label: '查看完整详情',
          icon: Icons.info_outline_rounded,
        ),
        CetMenuItem(
          id: 'terminal',
          label: '打开终端',
          icon: Icons.terminal_rounded,
          tone: CetMenuTone.brand,
          enabled: canTerminal,
        ),
        CetMenuItem(
          id: 'screen',
          label: node.canBeControlled ? '远程桌面' : '查看屏幕',
          icon: Icons.desktop_windows_rounded,
          enabled: canScreen,
        ),
        CetMenuItem(
          id: 'pods',
          label: '查看共享 Pod',
          icon: CupertinoIcons.cube_box,
          enabled: node.pods.isNotEmpty || node.online,
        ),
        CetMenuItem(
          id: 'cluster',
          label: '加入算力集群',
          icon: Icons.hub_outlined,
          enabled: node.online,
        ),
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
      subtitle:
          '${osText(node.os, node.osVersion)} · ${node.online ? '在线' : '离线'}',
    );
    if (choice == null || !context.mounted) return;
    switch (choice) {
      case 'detail':
        context.nav.selectNode(node.id);
      case 'terminal':
        context.nav.go(Dest.terminal, nodeId: node.id);
      case 'screen':
        final canControl =
            node.canBeControlled && (repo.live == null || caps.inputInjection);
        Navigator.of(context, rootNavigator: true).push(
          MaterialPageRoute<void>(
            fullscreenDialog: true,
            builder: (_) => RemoteSessionPage(
              nodeId: node.id,
              mode: canControl ? SessionMode.control : SessionMode.view,
            ),
          ),
        );
      case 'pods':
        context.nav.push(
          '/shares/pods?node=${Uri.encodeQueryComponent(node.id)}',
        );
      case 'cluster':
        context.nav.push(
          '/shares/cluster?device=${Uri.encodeQueryComponent(node.id)}',
        );
      case 'copy-name':
        await Clipboard.setData(ClipboardData(text: node.name));
      case 'copy-id':
        await Clipboard.setData(ClipboardData(text: node.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return MeshBuilder(
      builder: (context, repo) {
        final query = _search.text.trim().toLowerCase();
        final filtered = [
          for (final n in repo.nodes)
            if (_matchesFilter(n) && _matchesQuery(n, query)) n,
        ];
        final inspected = _inspectedId == null
            ? null
            : repo.nodeById(_inspectedId!);
        final validChecked = {
          for (final n in filtered)
            if (_checked.contains(n.id)) n.id,
        };
        final cluster = [
          for (final n in filtered)
            if (n.online && validChecked.contains(n.id)) n.id,
        ];
        final terminals = [
          for (final id in cluster)
            if (repo.canUseTerminal(id) &&
                (repo.live != null || repo.nodeById(id)!.canBeControlled))
              id,
        ];
        void expand() => _openFullTopology(selectedId: inspected?.id);
        void add() => showAddDeviceDialog(context);
        void terminal() => context.nav.go(Dest.terminal);
        void toggleMulti() {
          if (_layout == VaultLayoutMode.topology) {
            _changeLayout(VaultLayoutMode.list);
          }
          setState(() {
            _multiSelect = !_multiSelect;
            _checked.clear();
          });
        }

        return LayoutBuilder(
          builder: (context, bounds) {
            final canInspect = bounds.maxWidth >= 1000;
            final showDrawer = !_multiSelect && inspected != null && canInspect;
            final phone = bounds.maxWidth < 600;
            final inset = showDrawer ? 24.0 : context.workspaceInset;
            final home = !widget.showTopologyToggle;
            void select(MeshNode node) => _handleNodeTap(node, canInspect);
            Widget contents(BuildContext context, BoxConstraints gridBox) {
              final width = gridBox.maxWidth;
              final scaledWidth =
                  width /
                  (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
                    1.0,
                    2.0,
                  );
              final narrow = scaledWidth < 730;
              final list = _layout == VaultLayoutMode.list;
              final columns = list ? 1 : _columnsFor(width);
              final addButton = _BarButton(
                key: const ValueKey('vault-add-device'),
                label: '添加设备',
                icon: CupertinoIcons.add,
                primary: true,
                onTap: add,
              );
              final quickActions = [
                if (!narrow) addButton,
                if (!phone && scaledWidth >= 640) ...[
                  _BarButton(
                    key: const ValueKey('vault-open-terminal'),
                    label: '终端',
                    icon: Icons.terminal_rounded,
                    onTap: terminal,
                  ),
                  _BarButton(
                    key: const ValueKey('vault-open-capsule'),
                    label: '分享舱',
                    icon: CupertinoIcons.cube_box,
                    onTap: () => _openCapsuleOrPods(repo),
                  ),
                ],
              ];
              final switcher = !home
                  ? CetSegmented<VaultLayoutMode>(
                      selected: _layout,
                      semanticLabel: '视图',
                      options: const [
                        SegOption(VaultLayoutMode.list, '列表'),
                        SegOption(VaultLayoutMode.grid, '网格'),
                        SegOption(VaultLayoutMode.topology, '拓扑'),
                      ],
                      onChanged: _changeLayout,
                    )
                  : null;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (home)
                    _MeshStage(
                      repo: repo,
                      compact: narrow,
                      availableHeight: bounds.maxHeight,
                      selectedId: showDrawer ? inspected.id : null,
                      onSelect: select,
                      onExpand: expand,
                      actions: quickActions,
                    )
                  else ...[
                    SizedBox(height: phone ? 8 : 22),
                    PageHeader(
                      title: '设备节点',
                      subtitle: phone
                          ? null
                          : '共 ${repo.nodes.length} 台设备，${repo.nodes.where((n) => n.online).length} 台在线',
                      actions: [
                        if (!phone)
                          _BarButton(
                            label: '拓扑全景',
                            icon: Icons.fullscreen_rounded,
                            onTap: expand,
                          ),
                        ...quickActions,
                      ],
                    ),
                  ],
                  _FleetToolbar(
                    nodes: repo.nodes,
                    filter: _filter,
                    onFilter: _setFilter,
                    switcher: switcher,
                    multiSelect: _multiSelect,
                    onToggleMulti: toggleMulti,
                    layout: _layout,
                    onLayout: _changeLayout,
                    add: narrow ? addButton : null,
                    controller: _search,
                    onChanged: (_) => setState(() {}),
                    onConnect: () => _quickConnect(repo, filtered, canInspect),
                    narrow: narrow,
                  ),
                  if (_multiSelect) ...[
                    const SizedBox(height: 10),
                    _BatchBar(
                      selectedIds: validChecked,
                      onSelectAll: () => setState(() {
                        _checked
                          ..clear()
                          ..addAll(filtered.map((n) => n.id));
                      }),
                      onClear: () => setState(() => _checked.clear()),
                      onClose: toggleMulti,
                      clusterCount: cluster.length,
                      terminalCount: terminals.length,
                      onCluster: () => context.nav.push(
                        Uri(
                          path: '/shares/cluster',
                          queryParameters: {'device': cluster},
                        ).toString(),
                      ),
                      onTerminal: () => context.nav.openTerminals(terminals),
                    ),
                  ],
                  if (phone && home) ...[
                    const SizedBox(height: 12),
                    _MobileQuickRow(
                      onTerminal: terminal,
                      onOverview: () => context.nav.go(Dest.overview),
                    ),
                  ],
                  SizedBox(height: phone ? 12 : 18),
                  if (_layout == VaultLayoutMode.topology)
                    TermPanel(
                      title: 'TOPOLOGY',
                      zh: '网络拓扑',
                      trailing: const TopologyLegend(),
                      child: MeshTopology(
                        nodes: filtered,
                        height: (bounds.maxHeight - (phone ? 292 : 245)).clamp(
                          340.0,
                          640.0,
                        ),
                        selectedId: showDrawer ? inspected.id : null,
                        onSelect: (node) => context.nav.selectNode(node.id),
                      ),
                    )
                  else if (filtered.isEmpty)
                    _EmptyVaultState(
                      hasQuery:
                          query.isNotEmpty || _filter != VaultNodeFilter.all,
                      onReset: () {
                        setState(() => _search.clear());
                        _setFilter(VaultNodeFilter.all);
                      },
                      onAdd: add,
                    )
                  else
                    _NodeGrid(
                      nodes: filtered,
                      columns: columns,
                      listMode: list,
                      multiSelect: _multiSelect,
                      checked: validChecked,
                      selectedId: showDrawer ? inspected.id : null,
                      repo: repo,
                      showInviteCard:
                          repo.nodes.length == 1 &&
                          query.isEmpty &&
                          _filter == VaultNodeFilter.all &&
                          !_multiSelect,
                      onInviteTap: add,
                      onTap: select,
                      onDoubleTap: (n) => _handleNodeDoubleTap(repo, n),
                      onMenu: (n, at) => _showNodeMenu(context, repo, n, at),
                      onQuickTerminal: (n) =>
                          context.nav.go(Dest.terminal, nodeId: n.id),
                      onQuickDetail: (n) => context.nav.selectNode(n.id),
                    ),
                ],
              );
            }

            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Scrollbar(
                    controller: _scroll,
                    child: SingleChildScrollView(
                      controller: _scroll,
                      padding: EdgeInsets.fromLTRB(inset, 0, inset, 24),
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 1520),
                          child: LayoutBuilder(builder: contents),
                        ),
                      ),
                    ),
                  ),
                ),
                if (showDrawer)
                  Container(
                    margin: const EdgeInsets.fromLTRB(0, 10, 18, 8),
                    width: 322,
                    decoration: BoxDecoration(
                      color: c.surfaceSunken,
                      border: Border.all(color: c.borderSubtle),
                      borderRadius: BorderRadius.circular(
                        context.metrics.radiusXl,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: _InspectorDrawer(
                      node: inspected,
                      onClose: () => setState(() => _inspectedId = null),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  int _columnsFor(double width) {
    if (width >= 1400) return 4;
    if (width >= 910) return 3;
    if (width >= 570) return 2;
    return 1;
  }

  void _handleNodeTap(MeshNode node, bool canShowDrawer) {
    if (_multiSelect) {
      setState(() {
        if (!_checked.remove(node.id)) _checked.add(node.id);
      });
      return;
    }
    if (!canShowDrawer) {
      context.nav.selectNode(node.id);
      return;
    }
    setState(() {
      _inspectedId = _inspectedId == node.id ? null : node.id;
    });
  }

  void _handleNodeDoubleTap(MeshRepository repo, MeshNode node) {
    if (_multiSelect) return;
    if (node.online && repo.canUseTerminal(node.id)) {
      context.nav.go(Dest.terminal, nodeId: node.id);
    } else {
      context.nav.selectNode(node.id);
    }
  }
}

// ============================================================ 顶部命令与操作栏

class _MeshStage extends StatelessWidget {
  const _MeshStage({
    required this.repo,
    required this.compact,
    required this.availableHeight,
    required this.selectedId,
    required this.onSelect,
    required this.onExpand,
    required this.actions,
  });
  final MeshRepository repo;
  final bool compact;
  final double availableHeight;
  final String? selectedId;
  final ValueChanged<MeshNode> onSelect;
  final VoidCallback onExpand;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final count = repo.approvals.length;
    final online = repo.nodes.where((n) => n.online).length;
    final running = repo.jobs.where((j) => j.state == JobState.running).length;
    final map = MeshOrbit(
      nodes: repo.nodes,
      onSelect: onSelect,
      onExpand: onExpand,
      selectedId: selectedId,
    );
    final approval = PressFeedback(
      onTap: () => context.nav.go(Dest.activity),
      builder: (context, s) => Container(
        decoration: BoxDecoration(
          color: c.warning.withValues(alpha: s.hovered ? .18 : .10),
          border: Border.all(
            color: s.focused ? c.warning : c.warning.withValues(alpha: .22),
          ),
          borderRadius: BorderRadius.circular(30),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(CupertinoIcons.bell_fill, size: 13, color: c.warning),
            const SizedBox(width: 6),
            Text(
              '$count 项待审批',
              style: context.text.labelMedium?.copyWith(color: c.warning),
            ),
          ],
        ),
      ),
    );
    final heading = Semantics(
      header: true,
      child: Text(
        '我的网格',
        style: context.text.displayLarge?.copyWith(fontSize: compact ? 27 : 42),
      ),
    );
    final status = _StageReading(
      icon: Icons.sensors_rounded,
      color: online > 0 ? c.good : c.textMuted,
      label: '$online / ${repo.nodes.length} 台在线',
    );
    if (compact) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  heading,
                  const SizedBox(height: 10),
                  status,
                  if (count > 0 && !context.windowClass.isCompact) ...[
                    const SizedBox(height: 8),
                    approval,
                  ],
                  if (actions.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Wrap(spacing: 6, runSpacing: 6, children: actions),
                  ],
                ],
              ),
            ),
            SizedBox(
              width: (MediaQuery.sizeOf(context).width * .44).clamp(
                110.0,
                310.0,
              ),
              height: context.windowClass.isCompact ? 116 : 155,
              child: map,
            ),
          ],
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final height = (availableHeight * .43).clamp(212.0, 325.0);
        return Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Row(
            children: [
              SizedBox(
                width: (box.maxWidth * .38).clamp(354.0, 535.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 18,
                      runSpacing: 10,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [heading, if (count > 0) approval],
                    ),
                    const SizedBox(height: 18),
                    Wrap(
                      spacing: 20,
                      runSpacing: 8,
                      children: [
                        status,
                        _StageReading(
                          icon: CupertinoIcons.cube_box,
                          color: c.brand,
                          label: '${repo.allPods.length} 个 Pod',
                        ),
                        _StageReading(
                          icon: CupertinoIcons.waveform_path_ecg,
                          color: c.series[1],
                          label: '$running 个任务运行中',
                        ),
                      ],
                    ),
                    const SizedBox(height: 28),
                    Wrap(spacing: 10, runSpacing: 8, children: actions),
                  ],
                ),
              ),
              Expanded(
                child: SizedBox(
                  height: height,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      map,
                      Positioned(
                        right: 0,
                        bottom: 4,
                        child: _TopologyLaunchButton(onTap: onExpand),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _StageReading extends StatelessWidget {
  const _StageReading({
    required this.icon,
    required this.color,
    required this.label,
  });
  final IconData icon;
  final Color color;
  final String label;
  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            style: context.text.bodyLarge?.copyWith(
              color: context.cet.textSecondary,
            ),
          ),
        ),
      ],
    );
  }
}

class _FleetToolbar extends StatelessWidget {
  const _FleetToolbar({
    required this.nodes,
    required this.filter,
    required this.onFilter,
    required this.switcher,
    required this.multiSelect,
    required this.onToggleMulti,
    required this.layout,
    required this.onLayout,
    required this.add,
    required this.controller,
    required this.onChanged,
    required this.onConnect,
    required this.narrow,
  });
  final List<MeshNode> nodes;
  final VaultNodeFilter filter;
  final ValueChanged<VaultNodeFilter> onFilter;
  final Widget? switcher;
  final bool multiSelect;
  final VoidCallback onToggleMulti;
  final VaultLayoutMode layout;
  final ValueChanged<VaultLayoutMode> onLayout;
  final Widget? add;
  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final VoidCallback onConnect;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final online = nodes.where((node) => node.online).length;
    final relayed = nodes
        .where((node) => node.online && node.path.kind.isRelayed)
        .length;
    final filters = [
      (VaultNodeFilter.all, '全部', nodes.length),
      (VaultNodeFilter.online, '在线', online),
      (VaultNodeFilter.relayed, '走中继', relayed),
      (VaultNodeFilter.offline, '离线', nodes.length - online),
    ];
    final chips = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final (mode, label, count) in filters) ...[
            if (mode != VaultNodeFilter.all) const SizedBox(width: 6),
            TermChip(
              label,
              count: count,
              selected: filter == mode,
              onTap: () => onFilter(mode),
            ),
          ],
        ],
      ),
    );
    final heading = Text(
      switch (filter) {
        VaultNodeFilter.all => '全部设备节点',
        VaultNodeFilter.online => '在线设备',
        VaultNodeFilter.relayed => '中继设备',
        VaultNodeFilter.offline => '离线设备',
      },
      key: const ValueKey('hero-count'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: context.text.titleLarge?.copyWith(fontSize: narrow ? 15 : 18),
    );
    final search = _VaultSearchField(
      controller: controller,
      onChanged: onChanged,
      onSubmitted: (_) => onConnect(),
      hintText: narrow ? '设备或短码' : '搜索设备或输入短码',
    );
    final controls = Container(
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
      ),
      padding: const EdgeInsets.all(3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (switcher == null) ...[
            _SegIconBtn(
              tooltip: '网格视图',
              icon: CupertinoIcons.square_grid_2x2,
              active: layout == VaultLayoutMode.grid,
              onTap: () => onLayout(VaultLayoutMode.grid),
            ),
            _SegIconBtn(
              tooltip: '列表视图',
              icon: CupertinoIcons.list_bullet,
              active: layout == VaultLayoutMode.list,
              onTap: () => onLayout(VaultLayoutMode.list),
            ),
            Container(
              width: 1,
              height: 16,
              color: c.borderStrong,
              margin: const EdgeInsets.symmetric(horizontal: 4),
            ),
          ],
          _SegIconBtn(
            key: const ValueKey('vault-multi-toggle'),
            tooltip: multiSelect ? '退出多选' : '多选',
            icon: CupertinoIcons.checkmark_square,
            active: multiSelect,
            onTap: onToggleMulti,
          ),
        ],
      ),
    );
    return LayoutBuilder(
      builder: (context, box) {
        final scale = (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
          1.0,
          2.0,
        );
        final wide = box.maxWidth / scale >= 945;
        if (narrow) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: search),
                  const SizedBox(width: 8),
                  ?add,
                ],
              ),
              const SizedBox(height: 12),
              if (switcher != null)
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [switcher!, controls],
                )
              else
                Row(
                  children: [
                    Expanded(child: heading),
                    const SizedBox(width: 6),
                    controls,
                  ],
                ),
              const SizedBox(height: 10),
              chips,
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (switcher == null) ...[
                  heading,
                  const SizedBox(width: 20),
                ] else ...[
                  switcher!,
                  const SizedBox(width: 12),
                ],
                if (wide) ...[chips, const SizedBox(width: 18)],
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 340),
                      child: search,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                controls,
              ],
            ),
            if (!wide) ...[const SizedBox(height: 12), chips],
          ],
        );
      },
    );
  }
}

/// 大仓顶部的拓扑入口。按钮里保留一个小的「全屏」徽标，用户能一眼看出
/// 这会打开完整画布，快捷测试和无障碍名称也不会依赖隐藏提示。
class _TopologyLaunchButton extends StatelessWidget {
  const _TopologyLaunchButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Semantics(
      button: true,
      label: '网格全景，全屏',
      onTap: onTap,
      child: ExcludeSemantics(
        child: Tooltip(
          message: '打开全屏网格拓扑',
          child: PressFeedback(
            key: const ValueKey('vault-topology-fullscreen'),
            onTap: onTap,
            pressedScale: 0.98,
            builder: (context, s) => AnimatedContainer(
              duration: CetMotion.of(context, CetMotion.fast),
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: s.hovered ? c.brandSoft : c.surfaceRaised,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: s.hovered || s.focused ? c.brand : c.borderSubtle,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.hub_outlined, size: 15, color: c.brand),
                  const SizedBox(width: 6),
                  Text(
                    '网格全景',
                    style: context.text.labelLarge?.copyWith(
                      color: c.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: c.brand.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      '全屏',
                      style: context.text.labelSmall?.copyWith(
                        color: c.brand,
                        fontWeight: FontWeight.w700,
                        height: 1.1,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 搜索和短码输入共用编辑焦点，保留系统的光标、选择和粘贴操作。
class _VaultSearchField extends StatefulWidget {
  const _VaultSearchField({
    required this.controller,
    required this.onChanged,
    required this.onSubmitted,
    required this.hintText,
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmitted;
  final String hintText;

  @override
  State<_VaultSearchField> createState() => _VaultSearchFieldState();
}

class _VaultSearchFieldState extends State<_VaultSearchField> {
  late final FocusNode _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final compact = context.windowClass.isCompact;
    return ListenableBuilder(
      listenable: _focus,
      builder: (context, _) => Container(
        height: compact ? 44 : 40,
        decoration: BoxDecoration(
          color: c.surfaceRaised,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: _focus.hasFocus ? c.brand : c.borderSubtle),
        ),
        padding: const EdgeInsets.only(left: 11, right: 4),
        child: Row(
          children: [
            Icon(CupertinoIcons.search, size: 16, color: c.textMuted),
            const SizedBox(width: 8),
            Expanded(
              child: CupertinoTextField.borderless(
                key: const ValueKey('vault-search'),
                controller: widget.controller,
                focusNode: _focus,
                placeholder: widget.hintText,
                padding: EdgeInsets.zero,
                placeholderStyle: context.text.bodyMedium!.copyWith(
                  color: c.textMuted,
                ),
                style: context.text.bodyMedium!.copyWith(color: c.textPrimary),
                cursorColor: c.brand,
                textInputAction: TextInputAction.search,
                enableSuggestions: false,
                autocorrect: false,
                onChanged: widget.onChanged,
                onSubmitted: widget.onSubmitted,
              ),
            ),
            if (widget.controller.text.isNotEmpty)
              _SegIconBtn(
                tooltip: '清除搜索',
                icon: Icons.close_rounded,
                active: false,
                onTap: () {
                  widget.controller.clear();
                  widget.onChanged('');
                  _focus.requestFocus();
                },
              ),
            if (!compact || widget.controller.text.isNotEmpty)
              _SegIconBtn(
                tooltip: '连接',
                icon: CupertinoIcons.arrow_right_circle_fill,
                active: false,
                onTap: () => widget.onSubmitted(widget.controller.text),
              ),
          ],
        ),
      ),
    );
  }
}

class _SegIconBtn extends StatelessWidget {
  const _SegIconBtn({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Tooltip(
      message: tooltip,
      child: PressFeedback(
        onTap: onTap,
        pressedScale: 0.96,
        builder: (context, s) => Container(
          width: 31,
          height: 31,
          decoration: BoxDecoration(
            color: active
                ? c.brandSoft
                : (s.hovered || s.focused
                      ? c.textPrimary.withValues(alpha: 0.06)
                      : Colors.transparent),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, size: 16, color: active ? c.brand : c.textMuted),
        ),
      ),
    );
  }
}

class _BarButton extends StatelessWidget {
  const _BarButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.primary = false,
  });

  final String label;
  final IconData? icon;
  final bool primary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return PressFeedback(
      onTap: onTap,
      pressedScale: 0.98,
      builder: (context, s) => AnimatedContainer(
        duration: CetMotion.of(context, CetMotion.fast),
        constraints: BoxConstraints(
          minHeight: context.windowClass.isCompact ? 44 : 41,
        ),
        padding: EdgeInsets.symmetric(
          horizontal: context.windowClass.isCompact ? 11 : 16,
        ),
        decoration: BoxDecoration(
          color: primary
              ? (s.hovered ? c.brandPressed : c.brand)
              : (s.hovered
                    ? c.textPrimary.withValues(alpha: 0.06)
                    : c.surfaceRaised),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: s.focused
                ? c.textPrimary
                : primary
                ? (s.hovered ? c.brandPressed : c.brand)
                : (s.hovered ? c.borderStrong : c.borderSubtle),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 15,
                color: primary ? c.onBrand : c.textSecondary,
              ),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: context.text.labelLarge?.copyWith(
                fontSize: 13.5,
                fontWeight: primary ? FontWeight.w700 : FontWeight.w500,
                color: primary ? c.onBrand : c.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================ 多选批量栏

class _BatchBar extends StatelessWidget {
  const _BatchBar({
    required this.selectedIds,
    required this.terminalCount,
    required this.clusterCount,
    required this.onSelectAll,
    required this.onClear,
    required this.onClose,
    required this.onCluster,
    required this.onTerminal,
  });

  final Set<String> selectedIds;
  final int terminalCount, clusterCount;
  final VoidCallback onSelectAll;
  final VoidCallback onClear;
  final VoidCallback onClose;
  final VoidCallback onCluster;
  final VoidCallback onTerminal;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final count = selectedIds.length;
    return Container(
      key: const ValueKey('vault-batch-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: c.surfaceSunken,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Text(
            '已选择 $count 个设备节点',
            style: context.text.bodySmall?.copyWith(color: c.textSecondary),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _MiniBatchBtn(label: '全选', onTap: onSelectAll),
              _MiniBatchBtn(label: '取消全选', onTap: onClear),
              _MiniBatchBtn(
                label: '组成集群 ($clusterCount)',
                accent: c.brand,
                enabled: clusterCount > 0,
                onTap: onCluster,
              ),
              _MiniBatchBtn(
                label: '打开终端 ($terminalCount)',
                enabled: terminalCount > 0,
                onTap: onTerminal,
              ),
              InkWell(
                onTap: onClose,
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: c.textMuted,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _MiniBatchBtn extends StatelessWidget {
  const _MiniBatchBtn({
    required this.label,
    required this.onTap,
    this.accent,
    this.enabled = true,
  });

  final String label;
  final VoidCallback onTap;
  final Color? accent;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return PressFeedback(
      onTap: enabled ? onTap : null,
      pressedScale: 0.98,
      builder: (context, s) => Container(
        constraints: const BoxConstraints(minHeight: 30),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: !enabled
              ? c.surfaceSunken
              : accent != null
              ? accent!.withValues(alpha: s.hovered ? 0.16 : 0.10)
              : (s.hovered ? c.borderSubtle : c.surfaceRaised),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: enabled && accent != null
                ? accent!.withValues(alpha: 0.4)
                : c.borderSubtle,
          ),
        ),
        child: Text(
          label,
          style: context.text.labelSmall?.copyWith(
            color: !enabled ? c.disabledText : accent ?? c.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

// ============================================================ 设备卡片网格

class _NodeGrid extends StatelessWidget {
  const _NodeGrid({
    required this.nodes,
    required this.columns,
    required this.listMode,
    required this.multiSelect,
    required this.checked,
    required this.selectedId,
    required this.repo,
    required this.onTap,
    required this.onDoubleTap,
    required this.onMenu,
    required this.onQuickTerminal,
    required this.onQuickDetail,
    this.showInviteCard = false,
    this.onInviteTap,
  });

  final List<MeshNode> nodes;
  final int columns;
  final bool listMode;
  final bool multiSelect;
  final Set<String> checked;
  final String? selectedId;
  final MeshRepository repo;
  final ValueChanged<MeshNode> onTap;
  final ValueChanged<MeshNode> onDoubleTap;
  final void Function(MeshNode, Offset) onMenu;
  final ValueChanged<MeshNode> onQuickTerminal;
  final ValueChanged<MeshNode> onQuickDetail;
  final bool showInviteCard;
  final VoidCallback? onInviteTap;

  @override
  Widget build(BuildContext context) {
    final items = <Widget>[
      for (final node in nodes)
        _VaultNodeCard(
          key: ValueKey('vault-node-${node.id}'),
          node: node,
          listMode: listMode,
          multiSelect: multiSelect,
          checked: checked.contains(node.id),
          selected: selectedId == node.id,
          canTerminal: node.online && repo.canUseTerminal(node.id),
          onTap: () => onTap(node),
          onDoubleTap: () => onDoubleTap(node),
          onMenu: (at) => onMenu(node, at),
          onQuickTerminal: () => onQuickTerminal(node),
          onQuickDetail: () => onQuickDetail(node),
        ),
      if (showInviteCard && onInviteTap != null)
        _InviteNodeCard(
          key: const ValueKey('vault-invite-card'),
          onTap: onInviteTap!,
        ),
    ];

    if (items.length == 2 && columns > 1) {
      return EqualHeightColumns(
        primary: items.first,
        secondary: items.last,
        primaryFlex: 1,
        secondaryFlex: 1,
        spacing: 16,
      );
    }
    if (columns <= 1) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            items[i],
          ],
        ],
      );
    }

    final rows = <Widget>[];
    for (var i = 0; i < items.length; i += columns) {
      final slice = items.skip(i).take(columns).toList();
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var col = 0; col < columns; col++) ...[
              if (col > 0) const SizedBox(width: 16),
              Expanded(
                child: col < slice.length
                    ? slice[col]
                    : const SizedBox.shrink(),
              ),
            ],
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const SizedBox(height: 16),
          rows[i],
        ],
      ],
    );
  }
}

class _VaultNodeCard extends StatelessWidget {
  const _VaultNodeCard({
    super.key,
    required this.node,
    required this.listMode,
    required this.multiSelect,
    required this.checked,
    required this.selected,
    required this.canTerminal,
    required this.onTap,
    required this.onDoubleTap,
    required this.onMenu,
    required this.onQuickTerminal,
    required this.onQuickDetail,
  });
  final MeshNode node;
  final bool listMode;
  final bool multiSelect;
  final bool checked;
  final bool selected;
  final bool canTerminal;
  final VoidCallback onTap;
  final VoidCallback onDoubleTap;
  final ValueChanged<Offset> onMenu;
  final VoidCallback onQuickTerminal;
  final VoidCallback onQuickDetail;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final n = node;
    final selectedHere = selected || checked;
    final os = osText(n.os, n.osVersion);
    final path = !n.online
        ? '离线'
        : n.isSelf
        ? '本机'
        : n.path.kind.label;
    final rtt = n.online && !n.isSelf && n.rttMs != null
        ? '${n.rttMs} ms'
        : null;
    final tint = !n.online
        ? c.textMuted
        : n.path.kind.isRelayed
        ? c.warning
        : c.good;
    final title = Text(
      n.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: context.text.titleMedium?.copyWith(
        fontSize: listMode ? 15 : 16,
        fontWeight: FontWeight.w600,
      ),
    );
    Text description({required bool wide}) => Text(
      // Wide list rows have a dedicated metadata column. Keep the name block
      // to the system there so a path is never repeated beside the status.
      wide || n.isSelf || !n.online ? os : '$os  ·  $path',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: context.text.bodySmall,
    );
    final subtitle = Text(
      n.lastSeen == null ? '设备当前离线' : '上次在线 ${fmtAgoDuration(n.lastSeen!)}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: context.text.bodySmall,
    );
    final status = Container(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: .07),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            !n.online
                ? CupertinoIcons.wifi_slash
                : n.isSelf
                ? CupertinoIcons.location_fill
                : n.path.kind.isRelayed
                ? Icons.alt_route_rounded
                : Icons.signal_cellular_alt_rounded,
            size: 14,
            color: tint,
          ),
          const SizedBox(width: 4),
          Text(
            rtt ?? (n.online && !n.isSelf ? '在线' : path),
            style: context.text.labelMedium?.copyWith(
              color: tint,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
    final tools = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (canTerminal) ...[
          _CardActionIcon(
            tooltip: '打开终端',
            icon: Icons.terminal_rounded,
            onTap: onQuickTerminal,
          ),
          const SizedBox(width: 6),
        ],
        _CardActionIcon(
          tooltip: '完整详情',
          icon: CupertinoIcons.arrow_up_right,
          onTap: onQuickDetail,
        ),
      ],
    );
    return Semantics(
      button: true,
      container: true,
      checked: multiSelect ? checked : null,
      selected: multiSelect ? null : selected,
      onTap: onTap,
      child: PressFeedback(
        onTap: onTap,
        onDoubleTap: multiSelect ? null : onDoubleTap,
        onSecondaryTapDown: (d) => onMenu(d.globalPosition),
        pressedScale: .988,
        builder: (context, s) {
          final hover = s.hovered || s.focused;
          final accent = selectedHere
              ? c.brand
              : hover
              ? c.borderStrong
              : c.borderSubtle;
          return LayoutBuilder(
            builder: (context, box) {
              final wide =
                  listMode &&
                  box.maxWidth >= 740 &&
                  MediaQuery.textScalerOf(context).scale(14) < 19;
              final compact = box.maxWidth < 350;
              final dense = listMode && !wide;
              final wideMeta = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    n.hardware,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall,
                  ),
                  if (!n.isSelf && n.online) ...[
                    const SizedBox(height: 4),
                    Text(
                      n.path.via == null
                          ? n.path.kind.label
                          : '${n.path.kind.label} · ${n.path.via}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodySmall?.copyWith(
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ],
              );
              final info = Row(
                children: [
                  if (multiSelect) ...[
                    Icon(
                      checked
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      size: 19,
                      color: checked ? c.brand : c.textMuted,
                    ),
                    const SizedBox(width: 8),
                  ],
                  if (box.maxWidth >= 240) ...[
                    DevicePortrait(
                      node: n,
                      size: dense
                          ? 39
                          : wide
                          ? 48
                          : compact
                          ? 49
                          : 56,
                    ),
                    SizedBox(width: compact ? 10 : 14),
                  ],
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        title,
                        const SizedBox(height: 4),
                        description(wide: wide),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if ((hover || selected) && !multiSelect && !wide)
                    tools
                  else
                    status,
                ],
              );
              final usage = n.online
                  ? Row(
                      children: [
                        Expanded(
                          child: _Utilization(
                            label: 'CPU',
                            value: n.cpu,
                            color: c.brand,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: _Utilization(
                            label: '内存',
                            value: n.mem,
                            color: c.series[1],
                          ),
                        ),
                        if (box.maxWidth >= 290) ...[
                          const SizedBox(width: 18),
                          _PodCount(n.pods.length),
                        ],
                      ],
                    )
                  : Row(
                      children: [
                        Icon(
                          CupertinoIcons.clock,
                          size: 15,
                          color: c.textMuted,
                        ),
                        const SizedBox(width: 6),
                        Expanded(child: subtitle),
                        _PodCount(n.pods.length),
                      ],
                    );
              return AnimatedContainer(
                duration: CetMotion.of(context, CetMotion.fast),
                decoration: BoxDecoration(
                  color: selectedHere
                      ? c.brandSoft
                      : Color.alphaBlend(
                          c.brand.withValues(alpha: hover ? .065 : 0),
                          n.online ? c.surfaceRaised : c.surfaceSunken,
                        ),
                  border: Border.all(color: s.focused ? c.brand : accent),
                  borderRadius: BorderRadius.circular(listMode ? 14 : 16),
                ),
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 14 : 20,
                  vertical: listMode
                      ? 12
                      : compact
                      ? 14
                      : 18,
                ),
                child: wide
                    ? Row(
                        children: [
                          Expanded(flex: 5, child: info),
                          const SizedBox(width: 26),
                          if (wide) ...[
                            Expanded(flex: 3, child: wideMeta),
                            const SizedBox(width: 22),
                          ],
                          Expanded(flex: 5, child: usage),
                          // Keep a stable trailing column in wide rows. The card
                          // state can change while the pointer moves, but names
                          // and metrics must not shift beneath it.
                          if (!multiSelect) ...[
                            const SizedBox(width: 20),
                            SizedBox(
                              width: 62,
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: tools,
                              ),
                            ),
                          ],
                        ],
                      )
                    : dense
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          info,
                          const SizedBox(height: 6),
                          if (n.online)
                            Wrap(
                              spacing: 14,
                              runSpacing: 3,
                              children: [
                                Text(
                                  'CPU ${n.cpu.round()}%',
                                  style: context.text.labelMedium?.copyWith(
                                    color: c.brand,
                                  ),
                                ),
                                Text(
                                  '内存 ${n.mem.round()}%',
                                  style: context.text.labelMedium?.copyWith(
                                    color: c.series[1],
                                  ),
                                ),
                                Text(
                                  '${n.pods.length} Pod',
                                  style: context.text.labelMedium?.copyWith(
                                    color: c.textSecondary,
                                  ),
                                ),
                              ],
                            )
                          else
                            subtitle,
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          info,
                          SizedBox(height: compact ? 12 : 17),
                          ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 31),
                            child: usage,
                          ),
                        ],
                      ),
              );
            },
          );
        },
      ),
    );
  }
}

class _PodCount extends StatelessWidget {
  const _PodCount(this.count);
  final int count;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Tooltip(
      message: '共享 Pod 数量',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          color: c.textPrimary.withValues(alpha: .05),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(CupertinoIcons.cube_box, size: 13, color: c.textMuted),
            const SizedBox(width: 5),
            Text(
              '$count Pod',
              style: context.text.labelMedium?.copyWith(color: c.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _Utilization extends StatelessWidget {
  const _Utilization({
    required this.label,
    required this.value,
    required this.color,
  });
  final String label;
  final double value;
  final Color color;
  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ${value.round()}%',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.text.labelMedium?.copyWith(color: c.textSecondary),
        ),
        const SizedBox(height: 7),
        TweenAnimationBuilder<double>(
          tween: Tween(end: (value / 100).clamp(0, 1)),
          duration: CetMotion.of(context, CetMotion.base),
          builder: (context, fraction, _) => LinearProgressIndicator(
            value: fraction,
            minHeight: 4,
            borderRadius: BorderRadius.circular(5),
            color: meterColor(c, value, base: color),
            backgroundColor: c.borderSubtle,
          ),
        ),
      ],
    );
  }
}

class _CardActionIcon extends StatelessWidget {
  const _CardActionIcon({
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Tooltip(
      message: tooltip,
      child: PressFeedback(
        onTap: onTap,
        pressedScale: 0.94,
        builder: (context, s) => Container(
          width: 26,
          height: 26,
          decoration: BoxDecoration(
            color: s.hovered ? c.brand : c.surfaceSunken,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: s.hovered || s.focused ? c.brand : c.borderStrong,
            ),
          ),
          child: Icon(
            icon,
            size: 13.5,
            color: s.hovered ? c.onBrand : c.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _InviteNodeCard extends StatelessWidget {
  const _InviteNodeCard({super.key, required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return PressFeedback(
      onTap: onTap,
      pressedScale: 0.99,
      builder: (context, s) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
        decoration: BoxDecoration(
          color: s.hovered
              ? c.brandSoft.withValues(alpha: 0.5)
              : c.surfaceRaised.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(17),
          border: Border.all(
            color: s.hovered || s.focused ? c.brand : c.borderStrong,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: c.brandSoft,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(CupertinoIcons.add, size: 18, color: c.brand),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '配对下一台设备',
                    style: context.text.titleSmall?.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '用一次性短码或邀请文件加入个人算力网格',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall?.copyWith(color: c.textMuted),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyVaultState extends StatelessWidget {
  const _EmptyVaultState({
    required this.hasQuery,
    required this.onReset,
    required this.onAdd,
  });

  final bool hasQuery;
  final VoidCallback onReset;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 44),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(CupertinoIcons.desktopcomputer, size: 32, color: c.textMuted),
          const SizedBox(height: 10),
          Text(
            hasQuery ? '没有匹配的设备节点' : '大仓里还没有设备节点',
            style: context.text.titleSmall,
          ),
          const SizedBox(height: 6),
          Text(
            hasQuery ? '换个关键词或重置筛选条件试试' : '添加你的第一台设备以开启直连与算力共享',
            style: context.text.bodySmall?.copyWith(color: c.textMuted),
          ),
          const SizedBox(height: 14),
          TermAction(
            hasQuery ? '重置筛选' : '添加设备',
            tone: ActionTone.primary,
            onTap: hasQuery ? onReset : onAdd,
          ),
        ],
      ),
    );
  }
}

// ============================================================ 右侧节点快速详情抽屉

class _InspectorDrawer extends StatelessWidget {
  const _InspectorDrawer({required this.node, required this.onClose});

  final MeshNode node;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return SingleChildScrollView(
      key: const ValueKey('vault-inspector'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              DevicePortrait(node: node, size: 52),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      node.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      osText(node.os, node.osVersion),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodySmall?.copyWith(
                        color: c.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '关闭详情',
                icon: Icon(Icons.close_rounded, size: 17, color: c.textMuted),
                onPressed: onClose,
              ),
            ],
          ),
          const SizedBox(height: 14),
          _DrawerBox(
            children: [
              _KvRow(
                '连接方式',
                !node.online
                    ? '离线'
                    : node.isSelf
                    ? '本机节点'
                    : node.path.kind.label,
              ),
              if (node.online && !node.isSelf)
                _KvRow(
                  '往返延迟',
                  node.path.rttMs != null ? '${node.path.rttMs} ms' : '未测量',
                ),
              _KvRow('共享空间', '${node.pods.length} 个 Pod'),
              _KvRow('硬件', node.hardware),
            ],
          ),
          if (node.online) ...[
            const SizedBox(height: 12),
            _DrawerBox(
              children: [
                MeterRow(label: 'CPU', value: node.cpu, color: c.brand),
                const SizedBox(height: 8),
                MeterRow(label: '内存', value: node.mem, color: c.series[1]),
                if (node.hasGpu) ...[
                  const SizedBox(height: 8),
                  MeterRow(label: 'GPU', value: node.gpu!, color: c.series[2]),
                ],
              ],
            ),
          ],
          const SizedBox(height: 14),
          if (node.online) ...[
            DeviceActions(node: node, compact: true),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              Expanded(
                child: _DrawerActionBtn(
                  label: '浏览 Pod',
                  icon: CupertinoIcons.cube_box,
                  onTap: () => context.nav.push(
                    '/shares/pods?node=${Uri.encodeQueryComponent(node.id)}',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _DrawerActionBtn(
                  label: '加入集群',
                  icon: Icons.hub_outlined,
                  enabled: node.online,
                  onTap: () => context.nav.push(
                    '/shares/cluster?device=${Uri.encodeQueryComponent(node.id)}',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _DrawerActionBtn(
            label: '打开完整节点详情',
            icon: CupertinoIcons.arrow_up_right,
            onTap: () => context.nav.selectNode(node.id),
          ),
        ],
      ),
    );
  }
}

class _DrawerBox extends StatelessWidget {
  const _DrawerBox({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class _KvRow extends StatelessWidget {
  const _KvRow(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Text(
            label,
            style: context.text.bodySmall?.copyWith(color: c.textMuted),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.labelMedium?.copyWith(
                color: c.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DrawerActionBtn extends StatelessWidget {
  const _DrawerActionBtn({
    required this.label,
    required this.icon,
    required this.onTap,
    this.enabled = true,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return PressFeedback(
      onTap: enabled ? onTap : null,
      pressedScale: 0.985,
      builder: (context, s) => Container(
        height: context.windowClass.isCompact ? 42 : 34,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: !enabled
              ? c.surfaceSunken
              : s.hovered
              ? c.borderSubtle
              : c.surfaceRaised,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: s.focused ? c.brand : c.borderStrong),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 14.5,
              color: enabled ? c.textSecondary : c.disabledText,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.text.labelMedium?.copyWith(
                  color: enabled ? c.textPrimary : c.disabledText,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileQuickRow extends StatelessWidget {
  const _MobileQuickRow({required this.onTerminal, required this.onOverview});
  final VoidCallback onTerminal;
  final VoidCallback onOverview;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Semantics(
            key: const ValueKey('menu-terminal'),
            label: '终端，进入设备的 shell',
            button: true,
            onTap: onTerminal,
            child: ExcludeSemantics(
              child: _DrawerActionBtn(
                label: '终端',
                icon: Icons.terminal_rounded,
                onTap: onTerminal,
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Semantics(
            key: const ValueKey('menu-overview'),
            label: '网络拓扑，指标、拓扑与日志',
            button: true,
            onTap: onOverview,
            child: ExcludeSemantics(
              child: _DrawerActionBtn(
                label: '网络拓扑',
                icon: CupertinoIcons.globe,
                onTap: onOverview,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
