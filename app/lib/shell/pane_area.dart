import 'package:flutter/material.dart';

import '../design/tokens.dart';
import '../design/widgets/resizable_split.dart';
import 'nav.dart';

/// 内容区。没有分屏时就是当前标签的页面；分屏后按布局切成几栏，每栏显示一个标签。
///
/// 每一栏都是拖放目标：把标签拖到栏的左右 / 上下边就切出一栏，拖到中间就替换这一栏的内容。
/// 焦点栏用的是主导航（[NavController] 本身）；其他栏各有一个跟着标签走的导航，
/// 它们的「打开」交给主导航，所以页面里的跳转依然会开新标签。
class PaneArea extends StatefulWidget {
  const PaneArea({
    super.key,
    required this.nav,
    required this.focused,
    required this.paneBody,
  });

  final NavController nav;

  /// 焦点标签的页面（用主导航）。
  final Widget focused;

  /// 非焦点栏里某个路径的页面（外层会给它套上这一栏自己的导航）。
  final Widget Function(BuildContext context, String path) paneBody;

  @override
  State<PaneArea> createState() => _PaneAreaState();
}

class _PaneAreaState extends State<PaneArea> {
  final Map<int, NavController> _navs = {};

  /// 是否处于分屏（有两栏以上）；build 时更新，供焦点框判断。
  bool _split = false;

  @override
  void dispose() {
    for (final n in _navs.values) {
      n.dispose();
    }
    super.dispose();
  }

  /// 第 [tab] 个标签在非焦点栏里用的导航；页面跳转会回写到标签的路径。
  NavController _paneNav(NavTab tab) {
    final cached = _navs[tab.id];
    if (cached != null && cached.path == tab.path) return cached;
    cached?.dispose();
    final nav = NavController(initial: tab.path, workspace: widget.nav);
    nav.addListener(() => widget.nav.updateTabPath(tab.id, nav.path));
    _navs[tab.id] = nav;
    return nav;
  }

  @override
  Widget build(BuildContext context) {
    final nav = widget.nav;
    // 标签关掉后，它那一栏的导航也一起释放。
    final ids = {for (final t in nav.tabs) t.id};
    for (final id in _navs.keys.toList()) {
      if (!ids.contains(id)) _navs.remove(id)!.dispose();
    }
    final active = nav.activeNavTab?.id ?? -1;
    final panes = nav.panes;
    _split = panes != null;
    if (panes == null) {
      return _DropZone(nav: nav, targetId: active, child: widget.focused);
    }
    return _node(context, panes, active);
  }

  Widget _node(BuildContext context, ShellPane node, int active) {
    if (node is ShellPaneSplit) {
      return ResizableSplit(
        axis: node.axis,
        ratio: node.ratio,
        minimumExtent: node.axis == Axis.horizontal ? 320 : 200,
        gripKey: const ValueKey('page-divider'),
        first: _node(context, node.first, active),
        second: _node(context, node.second, active),
        onRatio: (ratio) => widget.nav.resizeSplit(node, ratio),
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(size: box.biggest),
          child: _leaf(context, (node as ShellPaneLeaf).tabId, active),
        );
      },
    );
  }

  Widget _leaf(BuildContext context, int tabId, int active) {
    final nav = widget.nav;
    final index = nav.tabs.indexWhere((t) => t.id == tabId);
    if (index < 0) return const SizedBox.shrink();
    if (tabId == active) {
      // 焦点栏用一圈品牌色线标出来，看得出键盘和标签操作落在哪一栏。
      return _DropZone(
        nav: nav,
        targetId: tabId,
        child: _split ? _FocusFrame(child: widget.focused) : widget.focused,
      );
    }
    final paneNav = _paneNav(nav.tabs[index]);
    return _DropZone(
      nav: nav,
      targetId: tabId,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        // 点一下非焦点栏，它就成为焦点。
        onPointerDown: (_) => nav.activateTab(index),
        child: NavScope(
          controller: paneNav,
          child: Builder(builder: (ctx) => widget.paneBody(ctx, paneNav.path)),
        ),
      ),
    );
  }
}

/// 一栏的拖放区：标签拖进来时显示落点（左 / 右 / 上 / 下 / 中），松手就分屏或替换。
class _DropZone extends StatefulWidget {
  const _DropZone({
    required this.nav,
    required this.targetId,
    required this.child,
  });

  final NavController nav;

  /// 这一栏显示的标签；-1 表示这里不接受拖放（例如主菜单）。
  final int targetId;
  final Widget child;

  @override
  State<_DropZone> createState() => _DropZoneState();
}

class _DropZoneState extends State<_DropZone> {
  DropEdge? _edge;

  /// 指针离哪一边最近，且在边缘带以内就是那一边，否则是中间。
  static DropEdge edgeAt(Offset p, Size s) {
    const band = 0.25;
    final dx = p.dx / s.width;
    final dy = p.dy / s.height;
    var best = DropEdge.center;
    var bestDistance = band;
    void consider(DropEdge edge, double distance) {
      if (distance < bestDistance) {
        bestDistance = distance;
        best = edge;
      }
    }

    consider(DropEdge.left, dx);
    consider(DropEdge.right, 1 - dx);
    consider(DropEdge.top, dy);
    consider(DropEdge.bottom, 1 - dy);
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    if (widget.targetId < 0) return widget.child;
    return DragTarget<int>(
      onWillAcceptWithDetails: (d) => d.data != widget.targetId,
      onMove: (d) {
        final box = context.findRenderObject() as RenderBox?;
        if (box == null || !box.hasSize) return;
        // 浮层左上角 + 锚点 = 指针位置。
        final local = box.globalToLocal(d.offset + const Offset(24, 17));
        final edge = edgeAt(local, box.size);
        if (edge != _edge) setState(() => _edge = edge);
      },
      onLeave: (_) => setState(() => _edge = null),
      onAcceptWithDetails: (d) {
        final edge = _edge ?? DropEdge.center;
        setState(() => _edge = null);
        widget.nav.dropTab(d.data, widget.targetId, edge);
      },
      builder: (context, candidates, _) => Stack(
        children: [
          widget.child,
          if (candidates.isNotEmpty && _edge != null)
            Positioned.fill(
              child: IgnorePointer(
                child: _EdgeHighlight(edge: _edge!, color: c.brand),
              ),
            ),
        ],
      ),
    );
  }
}

/// 落点预览：左右 / 上下是半块，中间是整块。
class _EdgeHighlight extends StatelessWidget {
  const _EdgeHighlight({required this.edge, required this.color});

  final DropEdge edge;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final alignment = switch (edge) {
      DropEdge.left => Alignment.centerLeft,
      DropEdge.right => Alignment.centerRight,
      DropEdge.top => Alignment.topCenter,
      DropEdge.bottom => Alignment.bottomCenter,
      DropEdge.center => Alignment.center,
    };
    final widthFactor = edge == DropEdge.left || edge == DropEdge.right
        ? 0.5
        : 1.0;
    final heightFactor = edge == DropEdge.top || edge == DropEdge.bottom
        ? 0.5
        : 1.0;
    return Align(
      alignment: alignment,
      child: FractionallySizedBox(
        widthFactor: widthFactor,
        heightFactor: heightFactor,
        child: Container(
          margin: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.16),
            border: Border.all(color: color, width: 2),
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      ),
    );
  }
}

/// 焦点栏的外框：只在分屏时用（单屏时外层没有这个包装）。
class _FocusFrame extends StatelessWidget {
  const _FocusFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Stack(
      children: [
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: c.brand.withValues(alpha: 0.55)),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
