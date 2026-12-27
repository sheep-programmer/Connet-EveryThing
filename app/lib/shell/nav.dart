import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';

/// 一级路由（docs/13 0.2）。顺序与快捷键 1–6 一致，设置永远在最后。
enum Dest {
  overview(
    '总览',
    '/overview',
    CupertinoIcons.chart_pie,
    CupertinoIcons.chart_pie_fill,
  ),
  devices(
    '设备',
    '/nodes',
    CupertinoIcons.desktopcomputer,
    CupertinoIcons.desktopcomputer,
  ),
  terminal('终端', '/terminal', Icons.terminal_rounded, Icons.terminal_rounded),
  compute(
    '共享算力',
    '/shares',
    CupertinoIcons.cube_box,
    CupertinoIcons.cube_box_fill,
  ),
  activity('审计', '/audit', CupertinoIcons.tray, CupertinoIcons.tray_fill),
  settings(
    '设置',
    '/settings',
    CupertinoIcons.gear_alt,
    CupertinoIcons.gear_alt_fill,
  );

  const Dest(this.label, this.path, this.icon, this.selectedIcon);
  final String label;
  final String path;
  final IconData icon;
  final IconData selectedIcon;

  /// 手机底部放不下六项，终端在手机上也不是主要入口（仍可从设备页、搜索进入）。
  bool get inBottomBar => this != Dest.terminal;
}

/// 把开发预览参数（`?path=` 或旧的 page / node / pod / tab）翻译成路由路径。
String pathFromQuery(Map<String, String> q) {
  final direct = q['path'];
  if (direct != null && direct.isNotEmpty) {
    final nav = NavController(initial: direct);
    final path = nav.path;
    nav.dispose();
    return path;
  }
  final page = Dest.values.where((d) => d.name == q['page']).firstOrNull;
  // No page asked for: the same first screen the app shows, the main menu.
  if (page == null) return '/';
  final nav = NavController();
  nav.go(
    page,
    nodeId: q['node'],
    podId: q['pod'],
    computeTab: int.tryParse(q['tab'] ?? ''),
  );
  final p = nav.path;
  nav.dispose();
  return p;
}

/// 共享算力下的二级路由
enum SharesTab {
  pods('pods', 'Pod'),
  jobs('jobs', '任务'),
  inference('inference', '推理'),
  cluster('cluster', '集群'),
  grants('grants', '授权');

  const SharesTab(this.segment, this.label);
  final String segment;
  final String label;
}

/// 基于路径的路由控制器：有历史栈（后退 / 前进）、面包屑，以及兼容旧 API 的 `go`。
///
/// 路由表：
/// ```
/// /                              总览
/// /nodes                         设备列表
/// /nodes/:node                   设备详情
/// /shares[/pods]                 全部共享的 Pod（支持 ?node=&state=&tier=）
/// /shares/pods/:node/:pod        Pod 详情
/// /shares/jobs                   全部任务
/// /shares/inference              推理端点
/// /shares/cluster[?device=]      集群（?device= 预选该主机上的设备）
/// /shares/cluster/:run           集群运行（Task 13）
/// /shares/grants                 全部授权
/// /audit                         审计与审批
/// /settings                      设置
/// /terminal[?open=:node]         终端工作区（?open= 直接在该设备上开一个终端）
/// ```
/// 一个打开的标签。[id] 在一次运行里唯一；分屏和拖拽都靠它认标签。
class NavTab {
  NavTab(this.id, this.path, {this.title});

  final int id;

  /// 这个标签当前所在的路径（页面内的跳转会更新它）。
  String path;

  /// 用户起的名字；为空时显示所在一级页面的名字。
  String? title;

  /// 最近一次成为焦点的顺序号；标签数量超限时据此淘汰最久未用的。
  int touched = 0;
}

/// 分屏布局：叶子是一个标签的页面，分支是切开的两块（水平切是左右两栏，竖直切是上下两行）。
sealed class ShellPane {
  const ShellPane();

  /// 这一块里所有叶子的标签 id。
  Iterable<int> get tabIds;

  /// 第一个叶子的标签 id。
  int get firstTabId;
}

class ShellPaneLeaf extends ShellPane {
  const ShellPaneLeaf(this.tabId);

  final int tabId;

  @override
  Iterable<int> get tabIds => [tabId];

  @override
  int get firstTabId => tabId;
}

class ShellPaneSplit extends ShellPane {
  ShellPaneSplit(this.axis, this.first, this.second, {this.ratio = 0.5});

  double ratio;

  final Axis axis;
  final ShellPane first;
  final ShellPane second;

  @override
  Iterable<int> get tabIds => [...first.tabIds, ...second.tabIds];

  @override
  int get firstTabId => first.firstTabId;
}

/// 拖到一栏上的哪一边：左右 / 上下切成两栏，中间是替换这一栏的内容。
enum DropEdge { left, right, top, bottom, center }

/// 去掉叶子 [tabId]；兄弟节点顶上来。整棵树只剩它自己时返回 null。
ShellPane? _removePane(ShellPane node, int tabId) {
  if (node is ShellPaneLeaf) return node.tabId == tabId ? null : node;
  final split = node as ShellPaneSplit;
  final a = _removePane(split.first, tabId);
  final b = _removePane(split.second, tabId);
  if (a == null) return b;
  if (b == null) return a;
  return ShellPaneSplit(split.axis, a, b, ratio: split.ratio);
}

/// 把叶子 [targetId] 切成两块，新标签 [newId] 放在 [edge] 那一侧。
ShellPane _splitPane(ShellPane node, int targetId, int newId, DropEdge edge) {
  if (node is ShellPaneLeaf) {
    if (node.tabId != targetId) return node;
    final axis = edge == DropEdge.left || edge == DropEdge.right
        ? Axis.horizontal
        : Axis.vertical;
    final dropped = ShellPaneLeaf(newId);
    final target = ShellPaneLeaf(targetId);
    final droppedFirst = edge == DropEdge.left || edge == DropEdge.top;
    return droppedFirst
        ? ShellPaneSplit(axis, dropped, target)
        : ShellPaneSplit(axis, target, dropped);
  }
  final split = node as ShellPaneSplit;
  return ShellPaneSplit(
    split.axis,
    _splitPane(split.first, targetId, newId, edge),
    _splitPane(split.second, targetId, newId, edge),
    ratio: split.ratio,
  );
}

/// 把叶子 [targetId] 的内容换成标签 [newId]。
ShellPane _replacePane(ShellPane node, int targetId, int newId) {
  if (node is ShellPaneLeaf) {
    return node.tabId == targetId ? ShellPaneLeaf(newId) : node;
  }
  final split = node as ShellPaneSplit;
  return ShellPaneSplit(
    split.axis,
    _replacePane(split.first, targetId, newId),
    _replacePane(split.second, targetId, newId),
    ratio: split.ratio,
  );
}

/// 基于路径的路由控制器：有历史栈（后退 / 前进）、面包屑，以及兼容旧 API 的 `go`。
///
/// 路由表：
/// ```
/// /                              总览
/// /nodes                         设备列表
/// /nodes/:node                   设备详情
/// /shares[/pods]                 全部共享的 Pod（支持 ?node=&state=&tier=）
/// /shares/pods/:node/:pod        Pod 详情
/// /shares/jobs                   全部任务
/// /shares/inference              推理端点
/// /shares/cluster[?device=]      集群（?device= 预选该主机上的设备）
/// /shares/cluster/:run           集群运行（Task 13）
/// /shares/grants                 全部授权
/// /audit                         审计与审批
/// /settings                      设置
/// /terminal[?open=:node]         终端工作区（?open= 直接在该设备上开一个终端）
/// ```
///
/// 标签规则：
/// - `go` 是「打开」：同一个路径已经有标签就切过去，否则新开一个标签。
/// - `push` 是「在当前标签里跳转」：只改当前标签的路径（例如设备列表点进某台设备）。
/// - 标签一直保留，直到用户关掉它。
/// - 分屏：把标签拖到内容区的某一边就切成两栏或两行，布局是一棵 [ShellPane] 树。
class NavController extends ChangeNotifier {
  NavController({String initial = '/', this.workspace})
    : _history = [_normalize(initial)] {
    _sync(path, newTab: false);
  }

  final List<String> _history;
  int _cursor = 0;

  // 分屏的各栏里不是当前焦点的页面，各用一个 NavController；它们的「打开」交给 [workspace]，
  // 这样页面里的跳转依然会开新标签，而不是只在本栏里变化。
  final NavController? workspace;

  // 打开的标签（按打开顺序）。`_active` 是当前标签的下标，为 -1 时显示的是主菜单。
  final List<NavTab> _tabs = [];
  int _active = -1;
  int _nextTabId = 1;
  int _focusTick = 0;

  /// 历史与标签的硬上限：长期使用不会把每个访问过的路径都留在内存里。
  static const _maxHistory = 100;
  static const _maxTabs = 24;

  // 分屏布局；null 表示只显示当前标签。
  ShellPane? _panes;

  List<NavTab> get tabs => List.unmodifiable(_tabs);
  List<String> get tabPaths => [for (final t in _tabs) t.path];
  int get activeTab => _active;
  bool get hasTabs => _tabs.isNotEmpty;
  NavTab? get activeNavTab => _active < 0 ? null : _tabs[_active];
  ShellPane? get panes => _panes;

  /// 标签栏里显示的名字：用户起的名字优先，否则是所在一级页面的名字。
  String tabTitle(NavTab tab) =>
      tab.title ?? _destFor(_segmentsOf(tab.path)).label;

  /// 标签对应的一级页面（标签栏里显示的图标）。
  Dest destOf(String tabPath) => _destFor(_segmentsOf(tabPath));

  static List<String> _segmentsOf(String p) => [
    for (final s in Uri.parse(p).pathSegments)
      if (s.isNotEmpty) s,
  ];

  static String _normalize(String raw) {
    var p = raw.trim();
    if (p.isEmpty) p = '/';
    if (!p.startsWith('/')) p = '/$p';
    // Uri.parse intentionally preserves malformed percent escapes. Reject
    // them here so a web preview query cannot create an unusable route.
    if (RegExp(r'%(?![0-9a-fA-F]{2})').hasMatch(p)) return '/';
    late final Uri u;
    try {
      u = Uri.parse(p);
    } on FormatException {
      return '/';
    }
    final segs = [
      for (final s in u.pathSegments)
        if (s.isNotEmpty) s,
    ];
    final path = '/${segs.join('/')}';
    return u.hasQuery ? '$path?${u.query}' : path;
  }

  Uri get uri => Uri.parse(path);
  String get path => _history[_cursor];
  List<String> get segments =>
      uri.pathSegments.where((s) => s.isNotEmpty).toList();
  Map<String, String> get query => uri.queryParameters;

  bool get canBack => _cursor > 0;
  bool get canForward => _cursor < _history.length - 1;

  /// 大仓首页独立于会话标签，回到这里保留打开的标签。
  bool get isMenu => segments.isEmpty;

  Dest get dest => _destFor(segments);

  static Dest _destFor(List<String> s) {
    if (s.isEmpty) return Dest.overview;
    return switch (s.first) {
      'overview' => Dest.overview,
      'nodes' => Dest.devices,
      'shares' => Dest.compute,
      'audit' => Dest.activity,
      'settings' => Dest.settings,
      'terminal' => Dest.terminal,
      _ => Dest.overview,
    };
  }

  String? get selectedNodeId {
    final s = segments;
    return dest == Dest.devices && s.length >= 2 ? s[1] : null;
  }

  /// Pod 的 id 形如 `desk/ml`
  String? get selectedPodId {
    final s = segments;
    if (dest == Dest.compute && s.length >= 4 && s[1] == 'pods') {
      return '${s[2]}/${s[3]}';
    }
    return null;
  }

  /// `/shares/cluster/:run`
  String? get selectedClusterRunId {
    final s = segments;
    if (dest == Dest.compute && s.length >= 3 && s[1] == 'cluster') {
      return s[2];
    }
    return null;
  }

  SharesTab get sharesTab {
    final s = segments;
    if (dest != Dest.compute || s.length < 2) return SharesTab.pods;
    return SharesTab.values.where((t) => t.segment == s[1]).firstOrNull ??
        SharesTab.pods;
  }

  int get computeTab => sharesTab.index;

  /// 面包屑：['home-mesh', 'shares', 'pods', 'desk', 'ml']
  List<String> get crumbs => ['home-mesh', ...segments];

  /// 在当前标签里跳转（页面内的链接、返回按钮、标签切换之外的一切「换页」）。
  void push(String target) => _navigate(target, newTab: false);

  /// 打开一个页面：已经打开的就切过去，否则新开一个标签。
  /// 这是主菜单、总览、指令面板这些入口用的。
  void go(Dest d, {String? nodeId, String? podId, int? computeTab}) {
    final String target;
    switch (d) {
      case Dest.overview:
        target = '/overview';
      case Dest.devices:
        target = nodeId == null ? '/nodes' : '/nodes/$nodeId';
      case Dest.compute:
        if (podId != null) {
          target = '/shares/pods/$podId';
        } else {
          final tab = SharesTab
              .values[(computeTab ?? 0).clamp(0, SharesTab.values.length - 1)];
          target =
              '/shares/${tab.segment}${nodeId != null ? '?node=$nodeId' : ''}';
        }
      case Dest.activity:
        target = '/audit';
      case Dest.settings:
        target = '/settings';
      case Dest.terminal:
        // nodeId opens a shell on that node straight away.
        target = nodeId == null
            ? '/terminal'
            : '/terminal?open=${Uri.encodeQueryComponent(nodeId)}';
    }
    (workspace ?? this)._navigate(target, newTab: true);
  }

  void openTerminals(Iterable<String> ids) {
    final targets = ids.where((id) => id.isNotEmpty).toSet().toList();
    if (targets.isEmpty) return;
    final target = Uri(path: '/terminal', queryParameters: {'open': targets});
    (workspace ?? this)._navigate(target.toString(), newTab: true);
  }

  void replace(String target) {
    final p = _normalize(target);
    if (p == path) return;
    _history[_cursor] = p;
    _sync(p, newTab: false);
    notifyListeners();
  }

  /// 上一层：子页面回到它的父路径，顶层页面回到主菜单；主菜单本身没有上一层。
  String? get parentPath {
    final s = segments;
    if (s.isEmpty) return null;
    if (s.length == 1) return '/';
    return '/${s.sublist(0, s.length - 1).join('/')}';
  }

  /// 回到上一层（页面左上角的返回按钮）。
  void up() {
    final p = parentPath;
    if (p != null) push(p);
  }

  void back() {
    if (!canBack) return;
    _cursor--;
    _sync(path, newTab: false);
    notifyListeners();
  }

  void forward() {
    if (!canForward) return;
    _cursor++;
    _sync(path, newTab: false);
    notifyListeners();
  }

  /// 跳到面包屑的第 [index] 段（0 是网格根 `/`）
  void goCrumb(int index) {
    final s = segments;
    if (index <= 0) return push('/');
    push('/${s.take(index).join('/')}');
  }

  void selectNode(String? id) => push(id == null ? '/nodes' : '/nodes/$id');
  void selectPod(String? id) =>
      push(id == null ? '/shares/pods' : '/shares/pods/$id');
  void setComputeTab(int i) => go(Dest.compute, computeTab: i);
  void setSharesTab(SharesTab t) => push('/shares/${t.segment}');

  // ------------------------------------------------------------ 标签

  void _navigate(String target, {required bool newTab}) {
    final p = _normalize(target);
    final changed = p != path;
    if (!changed && !newTab) return;
    if (changed) {
      _history.removeRange(_cursor + 1, _history.length);
      _history.add(p);
      _cursor++;
      _trimHistory();
    }
    _sync(p, newTab: newTab);
    notifyListeners();
  }

  /// 只保留最近 [_maxHistory] 条历史；回退/前进的语义保持不变。
  void _trimHistory() {
    final extra = _history.length - _maxHistory;
    if (extra <= 0) return;
    _history.removeRange(0, extra);
    _cursor = (_cursor - extra).clamp(0, _history.length - 1);
  }

  /// 让标签状态跟上路径 [p]。
  void _sync(String p, {required bool newTab}) {
    if (_segmentsOf(p).isEmpty) {
      _active = -1;
      return;
    }
    final current = activeNavTab;
    if (current != null && current.path == p) return;
    final exact = _tabs.indexWhere((t) => t.path == p);
    if (exact >= 0) {
      _focus(exact);
      return;
    }
    if (newTab || current == null) {
      _tabs.add(NavTab(_nextTabId++, p));
      _focus(_tabs.length - 1);
      _evictTabs();
      return;
    }
    current.path = p;
  }

  /// 标签超过上限时淘汰最久没用、且不在分屏里的标签。用户主动打开的
  /// 当前标签和分屏里的标签不会被关掉。
  void _evictTabs() {
    while (_tabs.length > _maxTabs) {
      final panes = _panes;
      final activeId = activeNavTab?.id;
      var victim = -1;
      for (var i = 0; i < _tabs.length; i++) {
        final tab = _tabs[i];
        if (tab.id == activeId) continue;
        if (panes != null && panes.tabIds.contains(tab.id)) continue;
        if (victim < 0 || tab.touched < _tabs[victim].touched) victim = i;
      }
      if (victim < 0) return;
      _tabs.removeAt(victim);
      if (victim < _active) _active--;
    }
  }

  /// 切到第 [index] 个标签：记入历史，分屏时由它顶替当前焦点栏的内容。
  void _focus(int index) {
    final tab = _tabs[index];
    tab.touched = ++_focusTick;
    if (tab.path != path) {
      _history.removeRange(_cursor + 1, _history.length);
      _history.add(tab.path);
      _cursor++;
      _trimHistory();
    }
    final prev = activeNavTab?.id;
    _active = index;
    final panes = _panes;
    if (panes != null && !panes.tabIds.contains(tab.id)) {
      _panes = _replacePane(panes, prev ?? panes.firstTabId, tab.id);
    }
  }

  int _indexOfTab(int tabId) => _tabs.indexWhere((t) => t.id == tabId);

  /// 只剩一栏时不算分屏。
  static ShellPane? _single(ShellPane? node) =>
      node is ShellPaneLeaf ? null : node;

  /// 切换到第 [i] 个标签（点标签栏）。
  void activateTab(int i) {
    if (i < 0 || i >= _tabs.length) return;
    _focus(i);
    notifyListeners();
  }

  /// 关闭第 [i] 个标签。关掉当前标签时显示它旁边的标签；全部关掉后回到主菜单。
  void closeTab(int i) {
    if (i < 0 || i >= _tabs.length) return;
    final id = _tabs[i].id;
    final remaining = _panes == null ? null : _removePane(_panes!, id);
    final wasActive = i == _active;
    _tabs.removeAt(i);
    if (wasActive) _active = -1;
    _panes = _single(remaining);
    if (_tabs.isEmpty) {
      _active = -1;
      _panes = null;
      if (path != '/') {
        _navigate('/', newTab: false);
      } else {
        notifyListeners();
      }
      return;
    }
    if (!wasActive) {
      if (i < _active) _active--;
      notifyListeners();
      return;
    }
    // 关掉的是当前标签：分屏里改看还在的那一栏，单屏就看旁边的标签。
    final next = remaining == null
        ? i.clamp(0, _tabs.length - 1)
        : _indexOfTab(remaining.firstTabId);
    _focus(next);
    notifyListeners();
  }

  /// 复制第 [i] 个标签：路径、名字都一样，新标签紧挨着它打开并切过去。
  void duplicateTab(int i) {
    if (i < 0 || i >= _tabs.length) return;
    final src = _tabs[i];
    if (i < _active) _active++;
    _tabs.insert(i + 1, NavTab(_nextTabId++, src.path, title: src.title));
    _focus(i + 1);
    _evictTabs();
    notifyListeners();
  }

  /// 重命名第 [i] 个标签；名字为空就恢复成默认名。
  void renameTab(int i, String? title) {
    if (i < 0 || i >= _tabs.length) return;
    final t = title?.trim();
    _tabs[i].title = t == null || t.isEmpty ? null : t;
    notifyListeners();
  }

  /// 只保留第 [i] 个标签，其余全部关掉。
  void closeOtherTabs(int i) {
    if (i < 0 || i >= _tabs.length) return;
    final keep = _tabs[i];
    _tabs.retainWhere((t) => t.id == keep.id);
    _panes = null;
    _active = -1;
    _focus(0);
    notifyListeners();
  }

  /// 分屏路径跟随页面内的跳转：分屏里不是焦点的栏，页面变化后要回写到标签。
  void updateTabPath(int tabId, String p) {
    final i = _indexOfTab(tabId);
    if (i < 0) return;
    final normalized = _normalize(p);
    if (_tabs[i].path == normalized) return;
    _tabs[i].path = normalized;
    notifyListeners();
  }

  void resizeSplit(ShellPaneSplit split, double ratio) {
    if (!ratio.isFinite || ratio == split.ratio) return;
    split.ratio = ratio.clamp(0.15, 0.85);
    notifyListeners();
  }

  /// 把标签 [tabId] 拖到标签 [targetId] 所在栏的 [edge] 一侧。
  /// 没有分屏时 [targetId] 就是当前标签。被拖的标签若已在分屏里，先从原来的位置拿走。
  void dropTab(int tabId, int targetId, DropEdge edge) {
    final from = _indexOfTab(tabId);
    if (from < 0 || _indexOfTab(targetId) < 0 || tabId == targetId) return;
    final layout = _panes ?? ShellPaneLeaf(targetId);
    if (!layout.tabIds.contains(targetId)) return;
    ShellPane next;
    if (edge == DropEdge.center) {
      final without = _removePane(layout, tabId);
      if (without == null) return;
      next = _replacePane(without, targetId, tabId);
    } else {
      final without = _removePane(layout, tabId);
      if (without == null) return;
      next = _splitPane(without, targetId, tabId, edge);
    }
    _panes = _single(next);
    _focus(from);
    notifyListeners();
  }
}

class NavScope extends InheritedNotifier<NavController> {
  const NavScope({
    super.key,
    required NavController controller,
    required super.child,
  }) : super(notifier: controller);

  static NavController of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NavScope>()!.notifier!;

  static NavController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NavScope>()?.notifier;
}

extension NavContext on BuildContext {
  NavController get nav => NavScope.of(this);
}
