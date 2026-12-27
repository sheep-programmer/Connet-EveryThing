import 'package:flutter/widgets.dart';

import '../../data/models.dart';
import 'terminal_backend.dart';
import 'terminal_session.dart';

/// A device a terminal can be opened on.
class TerminalTarget {
  const TerminalTarget({
    required this.id,
    required this.name,
    this.os,
    this.transport,
    this.protocol,
  });
  final TerminalBackend? transport;
  final String? protocol;
  final String id, name;
  final OsKind? os;

  /// The shells of this node's system: zsh/bash/sh on macOS and Linux,
  /// PowerShell/cmd on Windows.
  List<ShellChoice> get shells => protocol == null
      ? ShellChoice.forOs(os)
      : [ShellChoice(protocol!, protocol!)];

  /// What to start when the user just clicks "open": the usual shell of that
  /// system (zsh on macOS, bash on Linux, PowerShell on Windows). The user can
  /// switch, and the host still validates the program.
  ShellChoice get defaultShell => shells.first;
}

/// A pane layout: leaves are sessions, splits divide the space between two
/// children. The shape is immutable; the workspace swaps nodes to change it.
sealed class PaneNode {
  const PaneNode();

  Iterable<TerminalSession> get sessions;
}

class PaneLeaf extends PaneNode {
  const PaneLeaf(this.session);
  final TerminalSession session;

  @override
  Iterable<TerminalSession> get sessions => [session];
}

class PaneSplit extends PaneNode {
  const PaneSplit({
    required this.axis,
    required this.first,
    required this.second,
    this.ratio = 0.5,
  });

  /// [Axis.horizontal] puts the panes side by side, [Axis.vertical] stacks them.
  final Axis axis;
  final PaneNode first, second;
  final double ratio;

  PaneSplit copyWith({PaneNode? first, PaneNode? second, double? ratio}) =>
      PaneSplit(
        axis: axis,
        first: first ?? this.first,
        second: second ?? this.second,
        ratio: ratio ?? this.ratio,
      );

  @override
  Iterable<TerminalSession> get sessions => [
    ...first.sessions,
    ...second.sessions,
  ];
}

class TerminalTab {
  TerminalTab({required this.id, required this.root, required this.active});
  final String id;
  PaneNode root;

  /// The pane that has the keyboard.
  TerminalSession active;

  List<TerminalSession> get sessions => root.sessions.toList();

  /// Named after the node, with a number when there are several panes.
  String get title {
    final count = sessions.length;
    final base = active.nodeName;
    return count > 1 ? '$base · $count' : base;
  }
}

/// Everything open in the terminal page. It lives above the page, so switching
/// to another tab of the app and back finds the same shells still running.
class TerminalWorkspace extends ChangeNotifier {
  TerminalWorkspace({
    required this.backend,
    this.maxSessions = 16,
    double initialFontSize = 13,
    this.onFontSizeChanged,
  }) : _fontSize = initialFontSize.clamp(minFontSize, maxFontSize).toDouble();

  final TerminalBackend backend;
  final int maxSessions;

  /// 字号变化时通知外层持久化；会话本身不需要知道存储。
  final ValueChanged<double>? onFontSizeChanged;

  final List<TerminalTab> _tabs = [];
  int _active = -1;
  var _tabCounter = 0;
  final _confirmed = <String>{};
  bool _disposed = false;
  bool _overview = false;
  bool _paused = false;
  bool _syncInput = false;
  double _fontSize;

  static const minFontSize = 10.0, maxFontSize = 20.0;

  List<TerminalTab> get tabs => List.unmodifiable(_tabs);
  int get activeIndex => _active;
  TerminalTab? get activeTab =>
      _active >= 0 && _active < _tabs.length ? _tabs[_active] : null;
  TerminalSession? get activeSession => activeTab?.active;

  /// 某台设备当前开着的终端。AI 的对话绑定设备：用户切到别的标签后，
  /// 读屏幕和放进命令仍要落到原来那台设备上，不能跟着焦点走。
  TerminalSession? sessionForNode(String nodeId) {
    final active = activeSession;
    if (active != null && active.nodeId == nodeId) return active;
    for (final session in _allSessions) {
      if (session.nodeId == nodeId) return session;
    }
    return null;
  }

  int get sessionCount => _tabs.fold(0, (n, t) => n + t.sessions.length);
  bool get isEmpty => _tabs.isEmpty;

  /// 主终端（总览）开着：所有会话都算可见，后台标签也按正常节奏取输出。
  bool get overview => _overview;

  /// 同步输入：在活动标签的任意一个窗格里打字，其余窗格收到同样的字节。
  bool get syncInput => _syncInput;

  /// 终端字号，所有窗格共用。调大调小只影响绘制，不会改变远端的列数计算之外的行为。
  double get fontSize => _fontSize;

  /// 应用进入后台时暂停读取；窗口恢复时立刻继续。
  bool get paused => _paused;

  void setOverview(bool on) {
    if (_overview == on) return;
    _overview = on;
    _syncVisibility();
    notifyListeners();
  }

  void setSyncInput(bool on) {
    if (_syncInput == on) return;
    _syncInput = on;
    notifyListeners();
  }

  void setFontSize(double value) {
    final next = value.clamp(minFontSize, maxFontSize).toDouble();
    if (next == _fontSize) return;
    _fontSize = next;
    notifyListeners();
    onFontSizeChanged?.call(next);
  }

  void setPaused(bool value) {
    if (_paused == value) return;
    _paused = value;
    for (final session in _allSessions) {
      session.paused = value;
      session.wake();
    }
    notifyListeners();
  }

  /// The user already said "yes, open shells on this node" during this run.
  bool isConfirmed(String nodeId) => _confirmed.contains(nodeId);
  void confirm(String nodeId) => _confirmed.add(nodeId);

  /// Why a new session cannot be opened right now, or null.
  String? get blockedReason =>
      sessionCount >= maxSessions ? '已打开 $maxSessions 个终端，请先关闭一些' : null;

  Iterable<TerminalSession> get _allSessions sync* {
    for (final tab in _tabs) {
      yield* tab.sessions;
    }
  }

  TerminalSession _create(TerminalTarget node, ShellChoice? shell) {
    late final TerminalSession session;
    session = TerminalSession(
      nodeId: node.id,
      nodeName: node.name,
      backend: node.transport ?? backend,
      shell: shell ?? node.defaultShell,
      shellOptions: node.shells,
      onLocalInput: (data) => _relayInput(session, data),
    );
    session.paused = _paused;
    return session;
  }

  /// 同步输入只作用于同一个标签里的窗格：跨标签同时打字太容易误伤。
  void _relayInput(TerminalSession from, String data) {
    if (!_syncInput || data.isEmpty) return;
    final tab = _tabOf(from);
    if (tab == null) return;
    for (final session in tab.sessions) {
      if (session != from && session.isRunning) session.send(data);
    }
  }

  /// Open a new tab with one shell on [node].
  TerminalSession? openTab(
    TerminalTarget node, {
    ShellChoice? shell,
    bool selfApprove = false,
  }) {
    if (blockedReason != null) return null;
    final session = _create(node, shell);
    final tab = TerminalTab(
      id: 'tab-${_tabCounter++}',
      root: PaneLeaf(session),
      active: session,
    );
    _tabs.add(tab);
    _active = _tabs.length - 1;
    _syncVisibility();
    notifyListeners();
    session.addListener(notifyListeners);
    session.start(selfApprove: selfApprove);
    return session;
  }

  /// Split the pane holding [of]; the new shell runs on the same node.
  TerminalSession? split(
    TerminalSession of,
    Axis axis, {
    bool selfApprove = false,
  }) {
    final tab = _tabOf(of);
    if (tab == null || blockedReason != null) return null;
    late final TerminalSession session;
    session = TerminalSession(
      nodeId: of.nodeId,
      nodeName: of.nodeName,
      backend: of.backend,
      shell: of.shell,
      shellOptions: of.shellOptions,
      cwd: of.cwd,
      onLocalInput: (data) => _relayInput(session, data),
    )..paused = _paused;
    tab.root = _replace(
      tab.root,
      of,
      (leaf) => PaneSplit(axis: axis, first: leaf, second: PaneLeaf(session)),
    );
    tab.active = session;
    session.addListener(notifyListeners);
    notifyListeners();
    session.start(selfApprove: selfApprove);
    return session;
  }

  /// Close one pane. The last pane of a tab takes the tab with it.
  Future<void> closeSession(TerminalSession session) async {
    final tab = _tabOf(session);
    if (tab == null) return;
    final remaining = tab.sessions.where((s) => s != session).toList();
    if (remaining.isEmpty) {
      _removeTab(tab);
    } else {
      tab.root = _remove(tab.root, session)!;
      if (tab.active == session) tab.active = remaining.first;
    }
    _syncVisibility();
    notifyListeners();
    session.removeListener(notifyListeners);
    await session.close();
  }

  Future<void> closeTab(TerminalTab tab) async {
    if (!_tabs.contains(tab)) return;
    final sessions = tab.sessions;
    _removeTab(tab);
    _syncVisibility();
    notifyListeners();
    for (final session in sessions) {
      session.removeListener(notifyListeners);
      await session.close();
    }
  }

  /// Closes every tab except [keep]. Shells in the closed tabs are stopped.
  Future<void> closeOtherTabs(TerminalTab keep) async {
    for (final tab in _tabs.toList()) {
      if (tab != keep) await closeTab(tab);
    }
  }

  /// Closes the tabs after [tab]; [tab] itself and everything before it stay open.
  Future<void> closeTabsToRight(TerminalTab tab) async {
    final index = _tabs.indexOf(tab);
    if (index < 0) return;
    for (final later in _tabs.sublist(index + 1).toList()) {
      await closeTab(later);
    }
  }

  void activate(int index) {
    if (index < 0 || index >= _tabs.length || index == _active) return;
    _active = index;
    _syncVisibility();
    notifyListeners();
  }

  void focus(TerminalSession session) {
    final tab = _tabOf(session);
    if (tab == null) return;
    final index = _tabs.indexOf(tab);
    if (tab.active == session && _active == index) return;
    tab.active = session;
    _active = index;
    _syncVisibility();
    notifyListeners();
  }

  /// Move the divider of the split whose first child holds [anchor].
  void resizeSplit(PaneSplit split, double ratio) {
    final tab = _tabs.where((t) => _contains(t.root, split)).firstOrNull;
    if (tab == null) return;
    final clamped = ratio.clamp(0.15, 0.85);
    tab.root = _swap(tab.root, split, split.copyWith(ratio: clamped));
    notifyListeners();
  }

  /// Cycle to the next tab (wraps).
  void next() {
    if (_tabs.length > 1) activate((_active + 1) % _tabs.length);
  }

  void previous() {
    if (_tabs.length > 1) activate((_active - 1 + _tabs.length) % _tabs.length);
  }

  // ---- tree plumbing -----------------------------------------------------

  TerminalTab? _tabOf(TerminalSession session) =>
      _tabs.where((t) => t.sessions.contains(session)).firstOrNull;

  void _removeTab(TerminalTab tab) {
    final index = _tabs.indexOf(tab);
    _tabs.remove(tab);
    if (_tabs.isEmpty) {
      _active = -1;
    } else if (_active >= index) {
      _active = (_active - 1).clamp(0, _tabs.length - 1);
    }
  }

  void _syncVisibility() {
    for (var i = 0; i < _tabs.length; i++) {
      for (final session in _tabs[i].sessions) {
        final visible = _overview || i == _active;
        if (visible && !session.visible) {
          // Coming back to a tab should show the newest output at once, not
          // after the hidden tab's long poll interval.
          session.wake();
        }
        session.visible = visible;
      }
    }
  }

  static bool _contains(PaneNode node, PaneNode target) => switch (node) {
    _ when identical(node, target) => true,
    PaneLeaf() => false,
    PaneSplit(:final first, :final second) =>
      _contains(first, target) || _contains(second, target),
  };

  static PaneNode _swap(PaneNode node, PaneNode from, PaneNode to) =>
      switch (node) {
        _ when identical(node, from) => to,
        PaneLeaf() => node,
        PaneSplit() => node.copyWith(
          first: _swap(node.first, from, to),
          second: _swap(node.second, from, to),
        ),
      };

  static PaneNode _replace(
    PaneNode node,
    TerminalSession target,
    PaneNode Function(PaneLeaf leaf) with_,
  ) => switch (node) {
    PaneLeaf() when identical(node.session, target) => with_(node),
    PaneLeaf() => node,
    PaneSplit() => node.copyWith(
      first: _replace(node.first, target, with_),
      second: _replace(node.second, target, with_),
    ),
  };

  /// The tree without [target]; a split with one child left collapses into it.
  static PaneNode? _remove(PaneNode node, TerminalSession target) =>
      switch (node) {
        PaneLeaf() => identical(node.session, target) ? null : node,
        PaneSplit() => () {
          final first = _remove(node.first, target);
          final second = _remove(node.second, target);
          if (first == null) return second;
          if (second == null) return first;
          return node.copyWith(first: first, second: second);
        }(),
      };

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final tab in _tabs) {
      for (final session in tab.sessions) {
        session.removeListener(notifyListeners);
        // Never leave a shell running on a host because the app window went away.
        session.dispose();
      }
    }
    _tabs.clear();
    super.dispose();
  }
}
