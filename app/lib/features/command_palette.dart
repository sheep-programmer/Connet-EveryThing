import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_state.dart';
import '../data/models.dart';
import '../design/tokens.dart';
import '../design/widgets/device_visuals.dart' show deviceIcon;
import '../design/widgets/press_feedback.dart';
import '../design/widgets/term.dart';
import '../shell/adaptive_shell.dart' show showShortcutHelp;
import '../shell/nav.dart';
import 'compute/create_pod_sheet.dart';
import 'pairing/add_device_dialog.dart';

class _Cmd {
  const _Cmd(this.icon, this.title, this.subtitle, this.group, this.run);
  final IconData icon;
  final String title;
  final String subtitle;
  final String group;
  final void Function(BuildContext context) run;
}

/// 全局指令面板（`/` 或 ⌘K / Ctrl+K）：搜索设备、Pod、任务，执行动作，
/// 或者直接输入路径（例如 `/shares/jobs`）跳转。
Future<void> showCommandPalette(BuildContext context, NavController nav) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.55),
    builder: (_) => _Palette(nav: nav, outer: context),
  );
}

class _Palette extends StatefulWidget {
  const _Palette({required this.nav, required this.outer});
  final NavController nav;
  final BuildContext outer;

  @override
  State<_Palette> createState() => _PaletteState();
}

class _PaletteState extends State<_Palette> {
  final _ctl = TextEditingController();
  final _focus = FocusNode();
  int _sel = 0;

  List<_Cmd> _all() {
    final repo = widget.outer.repo;
    final nav = widget.nav;
    // 手机上既没有数字键也没有 ? 键，写「快捷键 1」只会占掉半行宽度。
    final desktop = widget.outer.metrics.isDesktop;
    return [
      for (final d in Dest.values)
        _Cmd(
          d.icon,
          d.label,
          desktop ? '${d.path} · 快捷键 ${d.index + 1}' : d.path,
          '路由',
          (_) => nav.go(d),
        ),
      for (final t in SharesTab.values.skip(1))
        _Cmd(
          Icons.subdirectory_arrow_right_rounded,
          '共享算力 · ${t.label}',
          '/shares/${t.segment}',
          '路由',
          (_) => nav.setSharesTab(t),
        ),
      for (final n in repo.nodes)
        _Cmd(
          deviceIcon(n.kind),
          n.name,
          n.online
              ? '/nodes/${n.id} · ${n.path.kind.label}'
              : '/nodes/${n.id} · 离线',
          '设备',
          (_) => nav.selectNode(n.id),
        ),
      for (final p in repo.allPods)
        _Cmd(
          Icons.hexagon_rounded,
          'Pod ${p.name}',
          '/shares/pods/${p.id} · ${repo.nodeById(p.nodeId)?.name ?? ''} · ${p.tier.code}',
          'Pod',
          (_) => nav.selectPod(p.id),
        ),
      for (final j in repo.jobs)
        _Cmd(
          Icons.play_arrow_rounded,
          j.name,
          '任务 · ${j.state.label}',
          '任务',
          (_) => nav.setSharesTab(SharesTab.jobs),
        ),
      _Cmd(
        Icons.add_rounded,
        '创建 Pod',
        '动作 · L3',
        '动作',
        (_) => showCreatePodSheet(widget.outer),
      ),
      _Cmd(
        Icons.add_rounded,
        '添加设备',
        '动作',
        '动作',
        (_) => showAddDeviceDialog(widget.outer),
      ),
      _Cmd(
        Icons.pan_tool_rounded,
        '收回全部算力',
        '动作 · L2',
        '动作',
        (_) => repo.recallAll(),
      ),
      _Cmd(
        Icons.play_circle_outline_rounded,
        '恢复共享算力',
        '动作',
        '动作',
        (_) => repo.resumeSharing(),
      ),
      _Cmd(Icons.contrast_rounded, '切换深色 / 浅色', '外观', '动作', (_) {
        final s = widget.outer.settings;
        final dark = Theme.of(widget.outer).brightness == Brightness.dark;
        s.setThemeMode(dark ? ThemeMode.light : ThemeMode.dark);
      }),
      if (desktop)
        _Cmd(
          Icons.keyboard_rounded,
          '快捷键帮助',
          '动作',
          '动作',
          (_) => showShortcutHelp(widget.outer),
        ),
    ];
  }

  List<_Cmd> get _results {
    final raw = _ctl.text.trim();
    final q = raw.toLowerCase();
    final nav = widget.nav;
    final all = _all();
    if (raw.startsWith('/')) {
      // 直接输入路径：第一项永远是「跳转到该路径」
      final matches = all
          .where((c) => c.subtitle.toLowerCase().contains(q))
          .toList();
      return [
        _Cmd(
          Icons.arrow_forward_rounded,
          '跳转到 $raw',
          '路由',
          '路由',
          (_) => nav.push(raw),
        ),
        ...matches,
      ];
    }
    if (q.isEmpty) {
      return all.where((c) => c.group == '路由' || c.group == '动作').toList();
    }
    return all
        .where(
          (c) =>
              c.title.toLowerCase().contains(q) ||
              c.subtitle.toLowerCase().contains(q),
        )
        .toList();
  }

  void _run(_Cmd cmd) {
    Navigator.of(context).pop();
    cmd.run(widget.outer);
  }

  @override
  void dispose() {
    _ctl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final results = _results;
    final desktop = context.metrics.isDesktop;
    if (_sel >= results.length) _sel = results.isEmpty ? 0 : results.length - 1;
    // 手机上输入法一弹出就占掉三分之一屏，480 高的面板底部会被整个盖住。
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final maxHeight = math.max(
      200.0,
      math.min(480.0, MediaQuery.sizeOf(context).height - inset - 96),
    );

    return Padding(
      padding: EdgeInsets.only(bottom: inset),
      child: SafeArea(
        bottom: false,
        child: Align(
          // 手机上贴着键盘上方展开，输入时结果列表始终看得见。
          alignment: Alignment(0, desktop ? -0.55 : -1),
          child: Padding(
            // 手机上 640 的宽度上限不起作用，面板会贴到屏幕两侧、圆角被切掉。
            padding: EdgeInsets.symmetric(
              horizontal: desktop ? 0 : 12,
              vertical: desktop ? 0 : 8,
            ),
            child: Material(
              key: const ValueKey('command-palette'),
              color: c.surfaceRaised,
              clipBehavior: Clip.antiAlias,
              elevation: 18,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(context.metrics.radiusXl),
                side: BorderSide(color: c.borderStrong),
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 700,
                  maxHeight: maxHeight,
                ),
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                        setState(
                          () => _sel = results.isEmpty
                              ? 0
                              : (_sel + 1) % results.length,
                        ),
                    const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                        setState(
                          () => _sel = results.isEmpty
                              ? 0
                              : (_sel - 1 + results.length) % results.length,
                        ),
                    const SingleActivator(LogicalKeyboardKey.escape): () =>
                        Navigator.of(context).pop(),
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                        child: Row(
                          children: [
                            Icon(
                              Icons.search_rounded,
                              size: 20,
                              color: c.textMuted,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: TextField(
                                controller: _ctl,
                                focusNode: _focus,
                                autofocus: true,
                                onChanged: (_) => setState(() => _sel = 0),
                                onSubmitted: (_) {
                                  if (results.isNotEmpty) _run(results[_sel]);
                                },
                                style: context.text.bodyLarge?.copyWith(
                                  fontSize: 14,
                                ),
                                decoration: const InputDecoration(
                                  hintText: '搜索设备、Pod、任务，或输入路径 /shares/jobs …',
                                  border: InputBorder.none,
                                  enabledBorder: InputBorder.none,
                                  focusedBorder: InputBorder.none,
                                  filled: false,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Divider(color: c.borderSubtle),
                      Flexible(
                        child: results.isEmpty
                            ? Container(
                                margin: const EdgeInsets.all(16),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                  vertical: 22,
                                ),
                                decoration: BoxDecoration(
                                  color: c.surfaceSunken,
                                  borderRadius: BorderRadius.circular(
                                    context.metrics.radiusSm,
                                  ),
                                  border: Border.all(color: c.borderSubtle),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.search_off_rounded,
                                      color: c.textMuted,
                                    ),
                                    const SizedBox(width: 12),
                                    Text(
                                      '没有匹配的结果',
                                      style: context.text.bodyMedium,
                                    ),
                                  ],
                                ),
                              )
                            : ListView.builder(
                                shrinkWrap: true,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 4,
                                ),
                                itemCount: results.length,
                                itemBuilder: (_, i) {
                                  final r = results[i];
                                  final selected = i == _sel;
                                  return Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    child: PressFeedback(
                                      onTap: () => _run(r),
                                      onHoverChanged: (h) {
                                        if (h) setState(() => _sel = i);
                                      },
                                      pressedScale: 1,
                                      builder: (context, s) => Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 8,
                                        ),
                                        decoration: BoxDecoration(
                                          color: selected
                                              ? (s.pressed
                                                    ? c.brand.withValues(
                                                        alpha: 0.22,
                                                      )
                                                    : c.brandSoft)
                                              : (s.pressed
                                                    ? c.textPrimary.withValues(
                                                        alpha: 0.1,
                                                      )
                                                    : (s.hovered
                                                          ? c.textPrimary
                                                                .withValues(
                                                                  alpha: 0.05,
                                                                )
                                                          : Colors
                                                                .transparent)),
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                        ),
                                        child: Row(
                                          children: [
                                            Container(
                                              width: 30,
                                              height: 30,
                                              margin: const EdgeInsets.only(
                                                right: 12,
                                              ),
                                              decoration: BoxDecoration(
                                                color: selected
                                                    ? c.surfaceRaised
                                                    : c.surfaceSunken,
                                                borderRadius:
                                                    BorderRadius.circular(9),
                                              ),
                                              child: Icon(
                                                r.icon,
                                                size: 18,
                                                color: selected
                                                    ? c.brand
                                                    : c.textMuted,
                                              ),
                                            ),
                                            Expanded(
                                              child: Text(
                                                r.title,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: context.text.bodyLarge
                                                    ?.copyWith(
                                                      color: c.textPrimary,
                                                      fontWeight: selected
                                                          ? FontWeight.w600
                                                          : FontWeight.w400,
                                                    ),
                                              ),
                                            ),
                                            Flexible(
                                              child: Text(
                                                r.subtitle,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: context.text.bodySmall,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                      ),
                      Divider(color: c.borderSubtle),
                      // 手机上没有物理键盘，方向键/回车/esc 这排提示只是白占高度。
                      if (desktop)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 7,
                          ),
                          child: Row(
                            children: [
                              const KeyCap('↑↓'),
                              const SizedBox(width: 6),
                              Text('选择', style: context.text.bodySmall),
                              const SizedBox(width: 14),
                              const KeyCap('↵'),
                              const SizedBox(width: 6),
                              Text('执行', style: context.text.bodySmall),
                              const SizedBox(width: 14),
                              const KeyCap('esc'),
                              const SizedBox(width: 6),
                              Text('关闭', style: context.text.bodySmall),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
