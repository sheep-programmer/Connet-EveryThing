import 'dart:async';

import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_state.dart';
import '../core/live_operations.dart';
import '../core/protocol.dart' show CoreInfo;
import '../data/mesh_repository.dart';
import '../design/motion.dart';
import '../design/shortcuts.dart';
import '../design/tokens.dart';
import '../design/widgets/cet_logo.dart';
import '../design/widgets/motion_kit.dart';
import '../design/widgets/press_feedback.dart';
import '../design/widgets/status.dart';
import '../design/widgets/term.dart';
import '../features/activity/activity_page.dart';
import '../features/command_palette.dart';
import '../features/compute/compute_page.dart';
import '../features/devices/devices_page.dart';
import '../features/overview/overview_page.dart';
import '../features/settings/settings_page.dart';
import '../features/terminal/terminal_page.dart';
import 'emergency.dart';
import 'hotkeys.dart';
import 'menu_page.dart' show MenuPage;
import 'nav.dart';
import 'pane_area.dart';
import 'tab_strip.dart';

/// 工作区标签留在上方，功能导航独立停靠在底部，不遮挡滚动内容。
class AdaptiveShell extends StatefulWidget {
  const AdaptiveShell({super.key, this.initialPath = '/'});

  final String initialPath;

  @override
  State<AdaptiveShell> createState() => _AdaptiveShellState();
}

class _AdaptiveShellState extends State<AdaptiveShell> {
  late final NavController _nav = NavController(initial: widget.initialPath);
  StreamSubscription<String>? _errorSub;
  MeshRepository? _watched;
  bool _collapsed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final repo = context.repo;
    if (!identical(repo, _watched)) {
      _errorSub?.cancel();
      _watched = repo;
      _errorSub = repo.errors.listen((msg) {
        if (!mounted) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('✕ $msg'),
              duration: const Duration(seconds: 5),
            ),
          );
      });
    }
  }

  @override
  void dispose() {
    _errorSub?.cancel();
    _nav.dispose();
    super.dispose();
  }

  void _openPalette() => showCommandPalette(context, _nav);

  void _panic() => emergencyRecall(context);

  bool _onKey(String ch) {
    switch (ch) {
      case '1':
      case '2':
      case '3':
      case '4':
      case '5':
      case '6':
        _nav.go(Dest.values[int.parse(ch) - 1]);
        return true;
      case 'm':
        _nav.push('/');
        return true;
      case 't':
        _nav.go(Dest.terminal);
        return true;
      case '/':
        _openPalette();
        return true;
      case '?':
        showShortcutHelp(context);
        return true;
      case '[':
        _nav.back();
        return true;
      case ']':
        _nav.forward();
        return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return NavScope(
      controller: _nav,
      child: GlobalHotkeys(
        onKey: _onKey,
        child: CallbackShortcuts(
          bindings: {
            CetShortcut.primary(context.platform, LogicalKeyboardKey.keyK):
                _openPalette,
            const SingleActivator(
              LogicalKeyboardKey.escape,
              control: true,
              alt: true,
              shift: true,
            ): _panic,
          },
          child: Focus(
            autofocus: true,
            child: ListenableBuilder(
              listenable: _nav,
              builder: (context, _) => LayoutBuilder(
                builder: (context, box) => _layout(context, box.maxWidth),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _layout(BuildContext context, double width) {
    final c = context.cet;
    final nav = _nav;
    final fullscreen = !nav.isMenu && nav.dest == Dest.terminal;
    final body = nav.isMenu
        ? const MenuPage()
        : PaneArea(
            nav: nav,
            focused: _Pages(dest: nav.dest),
            paneBody: (context, path) => _Pages(dest: nav.destOf(path)),
          );

    if (WindowClass.of(width).isCompact) {
      return PopScope(
        canPop: nav.isMenu,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop || nav.isMenu) return;
          if (nav.canBack) {
            nav.back();
          } else {
            nav.push('/');
          }
        },
        child: Scaffold(
          backgroundColor: c.surfaceBase,
          body: SafeArea(
            bottom: false,
            child: Column(
              children: [
                if (!fullscreen) const _CompactBar(),
                if (!fullscreen) const _SharingBanner(),
                Expanded(child: body),
              ],
            ),
          ),
          bottomNavigationBar: fullscreen ? null : _MobileNav(nav: nav),
        ),
      );
    }

    final canResize = !fullscreen && width >= 900;
    final iconsOnly = !canResize || _collapsed;
    return Scaffold(
      backgroundColor: c.surfaceBase,
      body: Column(
        children: [
          _TopBar(
            key: const ValueKey('shell-toolbar'),
            collapsed: iconsOnly,
            fullscreen: fullscreen,
            onToggleDock: canResize
                ? () => setState(() => _collapsed = !_collapsed)
                : null,
            onOpenPalette: _openPalette,
            onPanic: _panic,
          ),
          if (!fullscreen) const _SharingBanner(),
          Expanded(child: body),
          if (!fullscreen) _WorkspaceDock(iconsOnly: iconsOnly),
        ],
      ),
    );
  }
}

/// 手机底栏：大仓、设备、共享算力、审计、设置（设置永远在最后）。
class _MobileNav extends StatelessWidget {
  const _MobileNav({required this.nav});

  final NavController nav;

  static const _tabs = [
    Dest.devices,
    Dest.compute,
    Dest.activity,
    Dest.settings,
  ];

  @override
  Widget build(BuildContext context) {
    final selected = nav.isMenu || !_tabs.contains(nav.dest)
        ? 0
        : _tabs.indexOf(nav.dest) + 1;
    return SafeArea(
      top: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(10, 5, 10, 8),
        decoration: _dockSurface(context, 18),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(17),
          child: MediaQuery.removePadding(
            context: context,
            removeBottom: true,
            child: NavigationBar(
              key: const ValueKey('bottom-nav'),
              selectedIndex: selected,
              onDestinationSelected: (i) =>
                  i == 0 ? nav.push('/') : nav.go(_tabs[i - 1]),
              destinations: [
                const NavigationDestination(
                  icon: Icon(CupertinoIcons.square_grid_2x2),
                  selectedIcon: Icon(CupertinoIcons.square_grid_2x2_fill),
                  label: '大仓',
                ),
                for (final d in _tabs)
                  NavigationDestination(
                    icon: Icon(d.icon),
                    selectedIcon: Icon(d.selectedIcon),
                    label: d.label,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Pages extends StatelessWidget {
  const _Pages({required this.dest});
  final Dest dest;

  @override
  Widget build(BuildContext context) {
    final child = switch (dest) {
      Dest.overview => const OverviewPage(key: ValueKey('overview')),
      Dest.devices => const DevicesPage(key: ValueKey('devices')),
      Dest.compute => const ComputePage(key: ValueKey('compute')),
      Dest.activity => const ActivityPage(key: ValueKey('activity')),
      Dest.settings => const SettingsPage(key: ValueKey('settings')),
      Dest.terminal => TerminalPage(
        key: const ValueKey('terminal'),
        openNodes:
            NavScope.of(context).uri.queryParametersAll['open'] ?? const [],
      ),
    };
    return AnimatedSwitcher(
      duration: CetMotion.of(context, CetMotion.base),
      switchInCurve: CetMotion.emphasized,
      switchOutCurve: Curves.easeIn,
      layoutBuilder: (current, previous) => Stack(
        fit: StackFit.expand,
        alignment: Alignment.topCenter,
        children: [...previous, ?current],
      ),
      transitionBuilder: (w, a) => FadeTransition(
        opacity: a,
        child: SlideTransition(
          position: Tween(
            begin: const Offset(0, 0.008),
            end: Offset.zero,
          ).animate(a),
          child: w,
        ),
      ),
      child: child,
    );
  }
}

/// 品牌、工作区标签和常用工具。窄窗口优先给会话标签留出空间。
class _TopBar extends StatelessWidget {
  const _TopBar({
    super.key,
    required this.collapsed,
    required this.fullscreen,
    required this.onOpenPalette,
    required this.onPanic,
    this.onToggleDock,
  });

  final bool collapsed;
  final bool fullscreen;
  final VoidCallback? onToggleDock;
  final VoidCallback onOpenPalette;
  final VoidCallback onPanic;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final nav = context.nav;
    final width = MediaQuery.sizeOf(context).width;
    final tight =
        width < 850 ||
        (nav.hasTabs && width < 1120) ||
        MediaQuery.textScalerOf(context).scale(13) > 17;
    final vaultActive = nav.isMenu;
    final podsActive =
        !nav.isMenu &&
        nav.dest == Dest.compute &&
        nav.sharesTab == SharesTab.pods;
    return Container(
      height: fullscreen || MediaQuery.sizeOf(context).height < 580 ? 46 : 56,
      padding: EdgeInsets.symmetric(horizontal: tight ? 10 : 22),
      decoration: BoxDecoration(
        color: c.surfaceBase,
        border: nav.isMenu
            ? null
            : Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: Row(
        children: [
          _HomeButton(
            onTap: () => nav.push('/'),
            iconOnly: tight,
            compact: fullscreen,
          ),
          Container(
            width: 1,
            height: 19,
            margin: EdgeInsets.symmetric(horizontal: tight ? 5 : 16),
            color: c.borderSubtle,
          ),
          _WorkspaceTab(
            key: const ValueKey('topbar-vault'),
            icon: CupertinoIcons.archivebox,
            label: '大仓',
            iconOnly: tight,
            active: vaultActive,
            onTap: () => nav.push('/'),
          ),
          const SizedBox(width: 4),
          _WorkspaceTab(
            key: const ValueKey('topbar-pods'),
            icon: CupertinoIcons.folder,
            label: 'Pod 文件',
            iconOnly: tight,
            active: podsActive,
            onTap: () => nav.go(Dest.compute, computeTab: 0),
          ),
          if (nav.hasTabs) ...[
            Container(
              width: 1,
              height: 16,
              margin: const EdgeInsets.symmetric(horizontal: 8),
              color: c.borderSubtle,
            ),
            Expanded(child: TabStrip(nav: nav)),
          ] else
            const Spacer(),
          const SizedBox(width: 4),
          _TopIconButton(
            key: const ValueKey('topbar-new-terminal'),
            tooltip: '新建终端工作区',
            icon: CupertinoIcons.add,
            onTap: () => nav.go(Dest.terminal),
          ),
          const SizedBox(width: 8),
          MeshBuilder(
            builder: (context, repo) {
              final online = repo.nodes.where((n) => n.online).length;
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!tight && !nav.isMenu) ...[
                    StatusDot(color: online > 0 ? c.good : c.linkOff, size: 6),
                    const SizedBox(width: 6),
                    Text(
                      '$online/${repo.nodes.length} 在线',
                      style: context.text.labelMedium?.copyWith(
                        color: c.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: tight ? 112 : 162),
                    child: _CoreBadge(info: repo.coreInfo),
                  ),
                  const SizedBox(width: 8),
                  _TopIconButton(
                    key: const ValueKey('sharing-switch'),
                    tooltip: repo.sharingEnabled
                        ? '算力共享中（点击收回）'
                        : '算力共享已暂停（点击恢复）',
                    icon: repo.sharingEnabled
                        ? CupertinoIcons.bolt_fill
                        : CupertinoIcons.bolt_slash,
                    color: repo.sharingEnabled ? c.good : c.warning,
                    onTap: () =>
                        repo.sharingEnabled ? onPanic() : repo.resumeSharing(),
                  ),
                ],
              );
            },
          ),
          _TopIconButton(
            tooltip:
                '命令面板 (${CetShortcut.label(context.platform, 'K', primary: true)})',
            icon: CupertinoIcons.search,
            onTap: onOpenPalette,
          ),
          _TopIconButton(
            tooltip: '键盘快捷键',
            icon: CupertinoIcons.keyboard,
            onTap: () => showShortcutHelp(context),
          ),
          if (onToggleDock != null)
            _TopIconButton(
              key: const ValueKey('toggle-explorer'),
              tooltip: collapsed ? '显示导航文字' : '精简底部导航',
              icon: collapsed
                  ? Icons.view_week_outlined
                  : Icons.view_day_outlined,
              onTap: onToggleDock!,
            ),
          const _ThemeToggle(),
        ],
      ),
    );
  }
}

class _WorkspaceTab extends StatelessWidget {
  const _WorkspaceTab({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
    required this.iconOnly,
  });

  final IconData icon;
  final String label;
  final bool active;
  final bool iconOnly;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Semantics(
      button: true,
      selected: active,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Tooltip(
        message: iconOnly ? label : '',
        child: PressFeedback(
          onTap: onTap,
          builder: (context, s) => AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: active
                  ? c.brandSoft
                  : (s.hovered ? c.surfaceRaised : Colors.transparent),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: s.focused ? c.brand : Colors.transparent,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 16, color: active ? c.brand : c.textSecondary),
                if (!iconOnly) ...[
                  const SizedBox(width: 7),
                  Text(
                    label,
                    style: context.text.labelLarge?.copyWith(
                      color: active ? c.brand : c.textSecondary,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TopIconButton extends StatelessWidget {
  const _TopIconButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.color,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Tooltip(
      message: tooltip,
      child: PressFeedback(
        onTap: onTap,
        pressedScale: 0.96,
        builder: (context, s) => Container(
          width: 33,
          height: 33,
          decoration: BoxDecoration(
            color: s.pressed
                ? c.textPrimary.withValues(alpha: 0.12)
                : (s.hovered
                      ? c.textPrimary.withValues(alpha: 0.06)
                      : Colors.transparent),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: s.focused ? c.brand : Colors.transparent),
          ),
          child: Icon(
            icon,
            size: 17,
            color: color ?? (s.hovered ? c.textPrimary : c.textSecondary),
          ),
        ),
      ),
    );
  }
}

BoxDecoration _dockSurface(BuildContext context, double radius) {
  final c = context.cet;
  final dark = Theme.of(context).brightness == Brightness.dark;
  return BoxDecoration(
    color: Color.alphaBlend(
      c.textPrimary.withValues(alpha: dark ? 0.034 : 0),
      c.surfaceRaised,
    ),
    border: Border.all(color: dark ? c.borderStrong : c.borderSubtle),
    borderRadius: BorderRadius.circular(radius),
    boxShadow: [
      BoxShadow(
        color: Colors.black.withValues(alpha: dark ? .16 : .035),
        blurRadius: 12,
        offset: const Offset(0, 3),
      ),
    ],
  );
}

class _WorkspaceDock extends StatelessWidget {
  const _WorkspaceDock({required this.iconsOnly});
  final bool iconsOnly;

  @override
  Widget build(BuildContext context) {
    final nav = context.nav;
    final media = MediaQuery.of(context);
    final small = media.size.height < 560;
    final compact = iconsOnly || media.textScaler.scale(13) > 15;
    final cluster =
        !nav.isMenu &&
        nav.dest == Dest.compute &&
        nav.sharesTab == SharesTab.cluster;
    bool at(Dest d) => !nav.isMenu && nav.dest == d;
    return SafeArea(
      top: false,
      child: CetReveal(
        child: Container(
          key: const ValueKey('explorer'),
          margin: EdgeInsets.fromLTRB(8, small ? 3 : 10, 8, small ? 5 : 16),
          padding: EdgeInsets.all(small ? 4 : 6),
          decoration: _dockSurface(context, small ? 15 : 18),
          child: MeshBuilder(
            builder: (context, repo) {
              final items = [
                (
                  'devices',
                  '设备节点',
                  CupertinoIcons.square_grid_2x2,
                  at(Dest.devices),
                  () => nav.go(Dest.devices),
                ),
                (
                  'compute',
                  '共享算力',
                  CupertinoIcons.cube_box,
                  at(Dest.compute) && !cluster,
                  () => nav.go(Dest.compute),
                ),
                (
                  'cluster',
                  '算力集群',
                  Icons.hub_outlined,
                  cluster,
                  () =>
                      nav.go(Dest.compute, computeTab: SharesTab.cluster.index),
                ),
                (
                  'overview',
                  '网络拓扑',
                  CupertinoIcons.globe,
                  at(Dest.overview),
                  () => nav.go(Dest.overview),
                ),
                (
                  'terminal',
                  '终端',
                  Icons.terminal_rounded,
                  at(Dest.terminal),
                  () => nav.go(Dest.terminal),
                ),
                (
                  'audit',
                  '审批与审计',
                  CupertinoIcons.waveform_path_ecg,
                  at(Dest.activity),
                  () => nav.go(Dest.activity),
                ),
                (
                  'settings',
                  '设置',
                  CupertinoIcons.gear_alt,
                  at(Dest.settings),
                  () => nav.go(Dest.settings),
                ),
              ];
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final (id, label, icon, active, open) in items) ...[
                    if (id == 'settings')
                      Container(
                        width: 1,
                        height: 20,
                        color: context.cet.borderStrong,
                        margin: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                    _DockItem(
                      key: ValueKey('menu-$id'),
                      label: label,
                      icon: icon,
                      active: active,
                      compact: compact,
                      small: small,
                      onTap: open,
                      badge: id == 'audit' ? repo.approvals.length : 0,
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _DockItem extends StatelessWidget {
  const _DockItem({
    super.key,
    required this.label,
    required this.icon,
    required this.active,
    required this.compact,
    required this.small,
    required this.onTap,
    required this.badge,
  });
  final String label;
  final IconData icon;
  final bool active;
  final bool compact;
  final bool small;
  final VoidCallback onTap;
  final int badge;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Semantics(
      button: true,
      selected: active,
      label: label,
      onTap: onTap,
      value: badge > 0 ? '$badge 项待审批' : null,
      excludeSemantics: true,
      child: Tooltip(
        message: compact ? label : '',
        child: PressFeedback(
          onTap: onTap,
          pressedScale: .96,
          builder: (context, s) {
            final fg = active
                ? c.brand
                : s.hovered
                ? c.textPrimary
                : c.textSecondary;
            // The selected item inverts the foreground against its fill.
            return AnimatedContainer(
              duration: Duration.zero,
              height: small ? 34 : 42,
              margin: const EdgeInsets.symmetric(horizontal: 1),
              padding: EdgeInsets.symmetric(horizontal: compact ? 14 : 13),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(small ? 12 : 15),
                color: active ? c.brandSoft : Colors.transparent,
                border: Border.all(
                  color: s.focused
                      ? c.brand
                      : active
                      ? c.brand.withValues(alpha: .24)
                      : s.hovered
                      ? c.borderStrong
                      : Colors.transparent,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Badge(
                    isLabelVisible: badge > 0,
                    backgroundColor: active ? c.brand : c.warning,
                    child: Icon(icon, size: 18, color: fg),
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 8),
                    Text(
                      label,
                      style: context.text.labelLarge?.copyWith(
                        fontSize: 13,
                        color: fg,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _HomeButton extends StatelessWidget {
  const _HomeButton({
    required this.onTap,
    this.dimWhenDisabled = true,
    this.iconOnly = false,
    this.compact = false,
  });

  final bool iconOnly;
  final bool compact;
  final VoidCallback? onTap;
  final bool dimWhenDisabled;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final enabled = onTap != null;
    final dim = !enabled && dimWhenDisabled;
    return Semantics(
      button: true,
      enabled: enabled,
      label: '返回主菜单',
      onTap: onTap,
      child: ExcludeSemantics(
        child: Tooltip(
          message: '返回大仓',
          child: PressFeedback(
            key: const ValueKey('shell-home'),
            onTap: onTap,
            pressedScale: 0.98,
            builder: (context, s) => Container(
              padding: EdgeInsets.symmetric(
                horizontal: 5,
                vertical: compact ? 3 : 5,
              ),
              decoration: BoxDecoration(
                color: s.pressed
                    ? c.textPrimary.withValues(alpha: 0.1)
                    : (s.hovered || s.focused
                          ? c.textPrimary.withValues(alpha: 0.05)
                          : Colors.transparent),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CetLogo(size: compact ? 23 : 32),
                  if (!iconOnly) ...[
                    const SizedBox(width: 8),
                    Text(
                      'CET',
                      style: context.text.titleLarge?.copyWith(
                        color: dim ? c.textMuted : c.textPrimary,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.3,
                        fontSize: compact ? 15 : 19,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ThemeToggle extends StatelessWidget {
  const _ThemeToggle();

  @override
  Widget build(BuildContext context) {
    final s = context.settings;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return _TopIconButton(
      tooltip: dark ? '切换为浅色' : '切换为深色',
      icon: dark ? CupertinoIcons.sun_max : CupertinoIcons.moon,
      onTap: () => s.setThemeMode(dark ? ThemeMode.light : ThemeMode.dark),
    );
  }
}

class _CoreBadge extends StatelessWidget {
  const _CoreBadge({required this.info});
  final CoreInfo info;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final color = info.isLive ? c.good : c.warning;
    return Tooltip(
      message:
          '${info.name} ${info.version} · ${info.backend} · ${info.platform}'
          '${info.note != null ? '\n${info.note}' : ''}',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: color.withValues(alpha: 0.3)),
        ),
        child: Text(
          info.badge,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.text.labelSmall?.copyWith(
            color: color,
            fontWeight: FontWeight.w700,
            height: 1.3,
          ),
        ),
      ),
    );
  }
}

// ============================================================ 窄屏

class _CompactBar extends StatelessWidget {
  const _CompactBar();

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final nav = context.nav;
    return Container(
      key: const ValueKey('compact-bar'),
      height: 50,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(color: c.surfaceBase),
      child: Row(
        children: [
          _HomeButton(
            onTap: nav.isMenu ? null : () => nav.push('/'),
            dimWhenDisabled: false,
            compact: true,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: _CoreBadge(info: context.repo.coreInfo),
            ),
          ),
          const _ThemeToggle(),
          const SizedBox(width: 6),
          MeshBuilder(
            builder: (context, repo) {
              final n = repo.approvals.length;
              if (n == 0) return const SizedBox.shrink();
              return _ApprovalBadge(
                count: n,
                onTap: () => nav.go(Dest.activity),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _ApprovalBadge extends StatelessWidget {
  const _ApprovalBadge({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Semantics(
      button: true,
      label: '$count 项待审批',
      onTap: onTap,
      child: ExcludeSemantics(
        child: Tooltip(
          message: '$count 项待审批',
          child: PressFeedback(
            key: const ValueKey('compact-approvals'),
            onTap: onTap,
            pressedScale: 1,
            builder: (context, s) => Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 9),
              decoration: BoxDecoration(
                color: c.serious.withValues(alpha: s.pressed ? 0.22 : 0.14),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(CupertinoIcons.tray, size: 15, color: c.serious),
                  const SizedBox(width: 5),
                  Text(
                    '$count',
                    style: context.text.labelLarge?.copyWith(
                      color: c.serious,
                      fontWeight: FontWeight.w700,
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

class _SharingBanner extends StatelessWidget {
  const _SharingBanner();

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return MeshBuilder(
      builder: (context, repo) {
        final uncertain = repo.live?.connections.any((x) => !x.online) == true;
        if (repo.sharingEnabled && !uncertain) return const SizedBox.shrink();
        return Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: c.warning.withValues(alpha: 0.10),
            border: Border(
              bottom: BorderSide(color: c.warning.withValues(alpha: 0.35)),
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Row(
            children: [
              Icon(Icons.warning_amber_rounded, size: 18, color: c.warning),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  uncertain
                      ? '部分节点离线，无法确认其共享状态。连接恢复前不能确认已收回算力。'
                      : '算力共享已暂停：当前节点不再接受新的文件与计算请求。',
                  style: context.text.bodyMedium?.copyWith(
                    color: c.textPrimary,
                  ),
                ),
              ),
              if (!repo.sharingEnabled &&
                  repo.nodes.any((n) => repo.manages(n.id)))
                TermAction(
                  '恢复共享',
                  tone: ActionTone.primary,
                  dense: true,
                  onTap: repo.resumeSharing,
                ),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================ 帮助

Future<void> showShortcutHelp(BuildContext context) {
  final platform = Theme.of(context).platform;
  final isMac = CetShortcut.isMac(platform);
  final rows = <(String, String)>[
    ('1 – 6', '跳转到 总览 / 设备 / 终端 / 共享算力 / 审计 / 设置'),
    ('m', '返回大仓（设备节点主页）'),
    ('t', '直接进入终端工作区（终端里有焦点时，按键归终端，不触发快捷键）'),
    (
      isMac ? '⌘T  ⌘D  ⇧⌘D  ⌘W' : 'Ctrl+Shift+T / D / E / W',
      '终端里：新建标签 / 左右分屏 / 上下分屏 / 关闭窗格',
    ),
    (
      '/  或  ${CetShortcut.label(platform, 'K', primary: true)}',
      '打开搜索与指令面板（也可以直接输入路径，如 /shares/jobs）',
    ),
    ('[  ]', '后退 / 前进（浏览历史）'),
    ('?', '显示这份帮助'),
    (
      CetShortcut.label(platform, 'Esc', ctrl: true, alt: true, shift: true),
      '紧急收回：断开所有会话并冻结所有 Pod 任务',
    ),
  ];
  return showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 580),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(CupertinoIcons.keyboard, color: ctx.cet.brand),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text('键盘快捷键', style: ctx.text.headlineMedium),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              for (final r in rows)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: LayoutBuilder(
                    builder: (context, box) {
                      final key = KeyCap(r.$1);
                      final label = Text(r.$2, style: ctx.text.bodyLarge);
                      if (box.maxWidth < 410) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [key, const SizedBox(height: 4), label],
                        );
                      }
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: 176,
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: key,
                            ),
                          ),
                          Expanded(child: label),
                        ],
                      );
                    },
                  ),
                ),
              const SizedBox(height: 14),
              Align(
                alignment: Alignment.centerRight,
                child: TermAction(
                  '关闭',
                  tone: ActionTone.primary,
                  onTap: () => Navigator.pop(ctx),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
