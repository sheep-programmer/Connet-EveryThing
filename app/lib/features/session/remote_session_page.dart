import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/live_operations.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/motion.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/link_line.dart';
import '../../design/widgets/status.dart';
import 'live_remote_view.dart';
import '../../core/app_operations.dart';
import 'ai_view.dart';
import 'live_terminal.dart';

enum SessionMode { control, view, terminal }

/// 远程会话（docs/13 第 7 节）：深色沉浸式，周围工具栏不干扰画面。
class RemoteSessionPage extends StatelessWidget {
  const RemoteSessionPage({
    super.key,
    required this.nodeId,
    required this.mode,
  });
  final String nodeId;
  final SessionMode mode;

  @override
  Widget build(BuildContext context) {
    // 会话界面固定使用深色，画面本身不受主题影响
    final dark = buildTheme(
      Brightness.dark,
      platform: Theme.of(context).platform,
    );
    return Theme(
      data: dark,
      child: _Session(nodeId: nodeId, mode: mode),
    );
  }
}

class _Session extends StatefulWidget {
  const _Session({required this.nodeId, required this.mode});
  final String nodeId;
  final SessionMode mode;

  @override
  State<_Session> createState() => _SessionState();
}

class _SessionState extends State<_Session> {
  bool _connected = false;
  bool _aiPanel = false;
  bool _toolbarCollapsed = false;
  String _quality = '自动';
  Duration _elapsed = Duration.zero;
  Timer? _timer;
  bool _touchpad = true;

  bool _startedClock = false;

  void _startClock() {
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsed += const Duration(seconds: 1));
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_startedClock) return;
    _startedClock = true;
    // 真实会话的画面与会话状态由核心给出，不需要演示用的 1.8 秒「连线」
    // 延迟，直接开始计时。
    if (context.repo.live != null) {
      _connected = true;
      if (widget.mode == SessionMode.terminal) _startClock();
      return;
    }
    Future.delayed(const Duration(milliseconds: 1800), () {
      if (!mounted) return;
      setState(() => _connected = true);
      _startClock();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  /// 真实会话没有演示工具条，AI 视图从顶部状态条进入；宽屏展开侧栏，
  /// 窄屏用底部面板，和工具条里的入口保持一致。
  void _toggleAi({required bool wide}) {
    if (wide) {
      setState(() => _aiPanel = !_aiPanel);
      return;
    }
    final repo = context.repo;
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => Theme(
        data: Theme.of(context),
        child: SizedBox(
          height: 420,
          child: AiViewPanel(
            nodeId: widget.nodeId,
            operations: repo.appOperations,
            onClose: () => Navigator.pop(context),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final repo = context.repo;
    final node = repo.nodeById(widget.nodeId)!;
    final wide = MediaQuery.sizeOf(context).width >= 900;
    final liveOperations = repo.live;
    final liveTerminal = widget.mode == SessionMode.terminal
        ? liveOperations
        : null;
    final liveView = widget.mode == SessionMode.terminal
        ? null
        : liveOperations;
    final realSession = liveTerminal != null || liveView != null;

    return Scaffold(
      backgroundColor: const Color(0xFF0E0E0D),
      body: SafeArea(
        child: !_connected && !realSession
            ? _Connecting(node: node, mode: widget.mode)
            : Stack(
                children: [
                  Positioned.fill(
                    child: Row(
                      children: [
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              12,
                              64,
                              12,
                              realSession ? 12 : 76,
                            ),
                            child: widget.mode == SessionMode.terminal
                                ? (liveTerminal != null
                                      ? (repo.canUseTerminal(node.id)
                                            ? LiveTerminal(
                                                nodeId: node.id,
                                                operations: liveTerminal,
                                              )
                                            : const _TerminalUnavailable())
                                      : _Terminal(node: node))
                                : liveView != null
                                ? (repo.capabilitiesFor(node.id).screenCapture
                                      ? LiveRemoteView(
                                          nodeId: node.id,
                                          operations: liveView,
                                          androidTarget:
                                              node.os == OsKind.android,
                                          onConnectionChanged: (connected) {
                                            _timer?.cancel();
                                            if (!mounted) return;
                                            setState(
                                              () => _elapsed = Duration.zero,
                                            );
                                            if (connected) _startClock();
                                          },
                                        )
                                      : const _RemoteViewUnavailable())
                                : Center(
                                    child: AspectRatio(
                                      aspectRatio: node.kind == DeviceKind.phone
                                          ? 9 / 19.5
                                          : 16 / 10,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(10),
                                        child: MockDesktop(
                                          os: node.os,
                                          title: node.name,
                                        ),
                                      ),
                                    ),
                                  ),
                          ),
                        ),
                        if (_aiPanel && wide)
                          SizedBox(
                            width: 320,
                            child: AiViewPanel(
                              nodeId: widget.nodeId,
                              operations: repo.appOperations,
                              onClose: () => setState(() => _aiPanel = false),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Positioned(
                    top: 10,
                    left: 12,
                    right: 12,
                    child: _TopBar(
                      node: node,
                      quality: _quality,
                      elapsed: _elapsed,
                      mode: widget.mode,
                      live: realSession,
                      aiOpen: _aiPanel,
                      onAi: realSession ? () => _toggleAi(wide: wide) : null,
                    ),
                  ),
                  if (!realSession)
                    Positioned(
                      bottom: 14,
                      left: 8,
                      right: 8,
                      child: Center(
                        child: _Toolbar(
                          collapsed: _toolbarCollapsed,
                          mode: widget.mode,
                          touchpad: _touchpad,
                          onToggleCollapse: () => setState(
                            () => _toolbarCollapsed = !_toolbarCollapsed,
                          ),
                          onToggleTouchpad: () =>
                              setState(() => _touchpad = !_touchpad),
                          onAi: () => _toggleAi(wide: wide),
                          onQuality: (q) => setState(() => _quality = q),
                          quality: _quality,
                        ),
                      ),
                    ),
                ],
              ),
      ),
      resizeToAvoidBottomInset: false,
    );
  }
}

class _Connecting extends StatefulWidget {
  const _Connecting({required this.node, required this.mode});
  final MeshNode node;
  final SessionMode mode;

  @override
  State<_Connecting> createState() => _ConnectingState();
}

class _ConnectingState extends State<_Connecting>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (CetMotion.reduced(context)) {
      _ctl.stop();
      _ctl.value = 0.6;
    } else if (!_ctl.isAnimating) {
      _ctl.repeat();
    }
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 280,
            height: 60,
            child: AnimatedBuilder(
              animation: _ctl,
              builder: (_, _) =>
                  CustomPaint(painter: _GrowPainter(c, _ctl.value)),
            ),
          ),
          const SizedBox(height: 20),
          Text('正在连接 ${widget.node.name}', style: context.text.headlineMedium),
          const SizedBox(height: 6),
          Text('等待对方设备上的用户确认…', style: context.text.bodyMedium),
          const SizedBox(height: 4),
          Text(
            '端到端加密 · 中继看不到内容',
            style: context.text.bodySmall?.copyWith(color: c.textMuted),
          ),
          const SizedBox(height: 24),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }
}

/// 连线生长动画：点线从本机向目标生长（docs/12 7）。
class _GrowPainter extends CustomPainter {
  _GrowPainter(this.c, this.t);
  final CetPalette c;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final a = Offset(24, y), b = Offset(size.width - 24, y);
    paintLink(canvas, a, b, PathKind.pending, c.linkPending, t);
    canvas.drawCircle(a, 9, Paint()..color = c.brand);
    canvas.drawCircle(
      b,
      9,
      Paint()..color = c.brand.withValues(alpha: 0.35 + 0.4 * t),
    );
  }

  @override
  bool shouldRepaint(_GrowPainter old) => old.t != t;
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.node,
    required this.quality,
    required this.elapsed,
    required this.mode,
    required this.live,
    this.aiOpen = false,
    this.onAi,
  });
  final MeshNode node;
  final String quality;
  final Duration elapsed;
  final SessionMode mode;
  final bool live;
  final bool aiOpen;
  final VoidCallback? onAi;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final rtt = node.path.rttMs;
    final relayed = node.path.kind.isRelayed;
    final wide = MediaQuery.sizeOf(context).width >= 520;
    // 真实查看会话是否可控制由宿主逐次批准，状态行在画面下方实时说明；
    // 顶部不能写死「只读」，否则用户获准控制后这里仍是错的。
    final modeLabel = live
        ? (mode == SessionMode.terminal ? ' · PTY' : ' · 屏幕帧')
        : (mode == SessionMode.terminal ? '' : ' · 1080p60 · H.265 · $quality');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: CetPalette.dark.surfaceSunken.withValues(alpha: .96),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: CetPalette.dark.borderStrong),
      ),
      child: Row(
        children: [
          PathGlyph(node.path.kind),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '${node.name} · ${node.path.kind.label}${rtt != null && !wide ? ' · $rtt ms' : ''}$modeLabel',
              overflow: TextOverflow.ellipsis,
              style: context.text.labelLarge?.copyWith(color: Colors.white),
            ),
          ),
          // 延迟按分级着色，同时保留文字，不只靠颜色表达。
          if (wide && rtt != null) ...[
            const SizedBox(width: 8),
            StatusChip(
              level: rtt < 40
                  ? StatusLevel.good
                  : (rtt < 90 ? StatusLevel.warning : StatusLevel.critical),
              label: '$rtt ms',
              compact: true,
            ),
          ],
          if (relayed && MediaQuery.sizeOf(context).width >= 620) ...[
            const SizedBox(width: 8),
            const StatusChip(
              level: StatusLevel.warning,
              label: '经中继，延迟较高',
              compact: true,
            ),
          ],
          if (onAi != null) ...[
            IconButton(
              tooltip: 'AI 视图',
              onPressed: onAi,
              color: aiOpen ? c.brand : Colors.white,
              iconSize: 18,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 32, height: 32),
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: const Icon(Icons.auto_awesome_rounded),
            ),
            const SizedBox(width: 6),
          ],
          if (MediaQuery.sizeOf(context).width >= 420) ...[
            const Icon(Icons.timer_rounded, size: 14, color: Colors.white70),
            const SizedBox(width: 4),
            Text(
              fmtClock(elapsed),
              style: context.text.labelMedium?.copyWith(
                color: Colors.white70,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 10),
          ],
          if (MediaQuery.sizeOf(context).width < 520)
            IconButton.filled(
              tooltip: '断开会话',
              style: IconButton.styleFrom(
                backgroundColor: CetPalette.light.critical,
                foregroundColor: Colors.white,
                minimumSize: const Size(34, 34),
                maximumSize: const Size(34, 34),
                padding: EdgeInsets.zero,
              ),
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.call_end_rounded, size: 16),
            )
          else
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: CetPalette.light.critical,
                foregroundColor: Colors.white,
                minimumSize: const Size(0, 34),
              ),
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.call_end_rounded, size: 16),
              label: const Text('断开'),
            ),
        ],
      ),
    );
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.collapsed,
    required this.mode,
    required this.touchpad,
    required this.quality,
    required this.onToggleCollapse,
    required this.onToggleTouchpad,
    required this.onAi,
    required this.onQuality,
  });
  final bool collapsed;
  final SessionMode mode;
  final bool touchpad;
  final String quality;
  final VoidCallback onToggleCollapse;
  final VoidCallback onToggleTouchpad;
  final VoidCallback onAi;
  final ValueChanged<String> onQuality;

  @override
  Widget build(BuildContext context) {
    final mobile = !context.metrics.isDesktop;
    if (collapsed) {
      return IconButton.filledTonal(
        onPressed: onToggleCollapse,
        tooltip: '展开工具条',
        icon: const Icon(Icons.more_horiz_rounded),
      );
    }
    // 手机上把点击区收到 36×36：M3 的 IconButton 即使写了 constraints，
    // tapTargetSize 默认仍是 padded，布局尺寸会被撑到 48——九个按钮就是
    // 432，390 的屏幕右端直接溢出。
    final compact = mobile
        ? IconButton.styleFrom(
            // M3 的默认最小尺寸是 40，只写 fixedSize 会被 minimumSize 顶回去。
            minimumSize: const Size(36, 36),
            maximumSize: const Size(36, 36),
            fixedSize: const Size(36, 36),
            padding: EdgeInsets.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          )
        : null;
    Widget btn(IconData i, String tip, VoidCallback? onTap) => IconButton(
      tooltip: tip,
      onPressed: onTap,
      color: Colors.white,
      style: compact,
      padding: mobile ? EdgeInsets.zero : null,
      icon: Icon(i, size: 22),
    );
    Widget divider() => Container(
      width: 1,
      height: 22,
      margin: EdgeInsets.symmetric(horizontal: mobile ? 2 : 4),
      color: Colors.white24,
    );
    void todo(String s) => ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$s（演示）'), duration: const Duration(seconds: 1)),
    );

    return Container(
      key: const ValueKey('session-toolbar'),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      decoration: BoxDecoration(
        color: CetPalette.dark.surfaceRaised.withValues(alpha: .96),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: CetPalette.dark.borderStrong),
        boxShadow: [
          BoxShadow(blurRadius: 24, color: Colors.black.withValues(alpha: .18)),
        ],
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            btn(Icons.keyboard_alt_rounded, '键盘', () => todo('软键盘')),
            btn(Icons.content_paste_rounded, '剪贴板', () => todo('同步剪贴板')),
            btn(Icons.folder_open_rounded, '文件', () => todo('传输文件')),
            divider(),
            if (mode != SessionMode.terminal) ...[
              btn(Icons.monitor_rounded, '显示器 1', () => todo('切换显示器')),
              btn(Icons.volume_up_rounded, '声音', () => todo('远端声音')),
              PopupMenuButton<String>(
                tooltip: '画质',
                padding: mobile ? EdgeInsets.zero : const EdgeInsets.all(8),
                style: compact,
                icon: const Icon(
                  Icons.tune_rounded,
                  color: Colors.white,
                  size: 22,
                ),
                onSelected: onQuality,
                itemBuilder: (_) => [
                  for (final q in const ['自动', '流畅优先', '清晰优先', '省流'])
                    CheckedPopupMenuItem(
                      value: q,
                      checked: q == quality,
                      child: Text(q),
                    ),
                ],
              ),
              if (mobile)
                btn(
                  touchpad ? Icons.mouse_rounded : Icons.touch_app_rounded,
                  touchpad ? '触控板模式' : '直接触控模式',
                  onToggleTouchpad,
                ),
              const Tooltip(
                message: '隐私模式仅 Windows 支持',
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 6),
                  child: Icon(
                    Icons.lock_outline_rounded,
                    color: Colors.white24,
                    size: 22,
                  ),
                ),
              ),
            ],
            divider(),
            if (mobile)
              // 手机上「AI 视图」只留图标：文字标签加内边距要多占 90 宽，
              // 工具条就被挤出屏幕了。桌面保持带文字。
              IconButton(
                tooltip: 'AI 视图',
                onPressed: onAi,
                color: Colors.white,
                style: compact,
                icon: const Icon(Icons.auto_awesome_rounded, size: 20),
              )
            else
              TextButton.icon(
                onPressed: onAi,
                icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                label: const Text('AI 视图'),
                style: TextButton.styleFrom(foregroundColor: Colors.white),
              ),
            btn(Icons.keyboard_arrow_down_rounded, '收起', onToggleCollapse),
          ],
        ),
      ),
    );
  }
}

class _RemoteViewUnavailable extends StatelessWidget {
  const _RemoteViewUnavailable();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Text(
          '目标节点没有可用的屏幕采集驱动，或当前凭据没有查看权限。屏幕查看需要宿主逐次批准；输入注入是另一项能力，同样由宿主逐次批准，且要求宿主具备可用的输入驱动。',
          textAlign: TextAlign.center,
          style: context.text.bodyLarge,
        ),
      ),
    );
  }
}

class _TerminalUnavailable extends StatelessWidget {
  const _TerminalUnavailable();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Text(
          '目标节点没有开放 PTY，或当前凭据没有终端权限。租户可请求终端，但必须由宿主所有者逐次审批；观察者只读。',
          textAlign: TextAlign.center,
          style: context.text.bodyLarge,
        ),
      ),
    );
  }
}

class _Terminal extends StatefulWidget {
  const _Terminal({required this.node});
  final MeshNode node;

  @override
  State<_Terminal> createState() => _TerminalState();
}

class _TerminalState extends State<_Terminal> {
  final _ctl = TextEditingController();
  final _lines = <String>[
    'Last login: ${DateTime.now().toString().substring(0, 19)}',
    '会话经端到端加密，已写入审计日志。',
    '',
  ];

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  void _submit(String cmd) {
    setState(() {
      _lines.add('\$ $cmd');
      switch (cmd.trim()) {
        case 'whoami':
          _lines.add('demo');
        case 'hostname':
          _lines.add(widget.node.name);
        case 'uptime':
          _lines.add('up 3 days, 4:12');
        case '':
          break;
        default:
          _lines.add('（演示终端）未实际执行：$cmd');
      }
    });
    _ctl.clear();
  }

  @override
  Widget build(BuildContext context) {
    final style = monoStyle(context, size: 13, color: const Color(0xFFD7D6D0));
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF151514),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: [
          Expanded(
            child: ListView(
              children: [for (final l in _lines) Text(l, style: style)],
            ),
          ),
          Row(
            children: [
              Text('\$ ', style: style.copyWith(color: context.cet.good)),
              Expanded(
                child: TextField(
                  controller: _ctl,
                  autofocus: true,
                  onSubmitted: _submit,
                  style: style,
                  decoration: const InputDecoration(
                    isCollapsed: true,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    filled: false,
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

/// 假的远端桌面画面，用于演示布局。
class MockDesktop extends StatelessWidget {
  const MockDesktop({super.key, required this.os, required this.title});
  final OsKind os;
  final String title;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _DesktopPainter(os, title),
    child: const SizedBox.expand(),
  );
}

class _DesktopPainter extends CustomPainter {
  _DesktopPainter(this.os, this.title);
  final OsKind os;
  final String title;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF2B2A66), Color(0xFF4B4ACF), Color(0xFF1F6F8B)],
        ).createShader(rect),
    );
    // 柔光
    canvas.drawCircle(
      Offset(size.width * 0.78, size.height * 0.2),
      size.shortestSide * 0.45,
      Paint()
        ..shader =
            RadialGradient(
              colors: [
                Colors.white.withValues(alpha: 0.18),
                Colors.transparent,
              ],
            ).createShader(
              Rect.fromCircle(
                center: Offset(size.width * 0.78, size.height * 0.2),
                radius: size.shortestSide * 0.45,
              ),
            ),
    );

    final isPhone = size.height > size.width;
    final win = Paint()..color = const Color(0xFFF6F5F2);
    final bar = Paint()..color = const Color(0xFFE4E2DC);
    final line = Paint()..color = const Color(0xFFCFCDC6);

    void window(Rect r) {
      final rr = RRect.fromRectAndRadius(r, const Radius.circular(10));
      canvas.drawShadow(Path()..addRRect(rr), Colors.black, 14, true);
      canvas.drawRRect(rr, win);
      canvas.drawRRect(
        RRect.fromRectAndCorners(
          Rect.fromLTWH(r.left, r.top, r.width, 26),
          topLeft: const Radius.circular(10),
          topRight: const Radius.circular(10),
        ),
        bar,
      );
      for (var i = 0; i < 3; i++) {
        canvas.drawCircle(
          Offset(r.left + 14 + i * 14, r.top + 13),
          4,
          Paint()
            ..color = [
              const Color(0xFFFF5F57),
              const Color(0xFFFEBC2E),
              const Color(0xFF28C840),
            ][i],
        );
      }
      for (var i = 0; i < 6; i++) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(
              r.left + 18,
              r.top + 46 + i * 22,
              r.width * (0.35 + 0.08 * ((i * 3) % 5)),
              8,
            ),
            const Radius.circular(4),
          ),
          line,
        );
      }
    }

    if (isPhone) {
      window(
        Rect.fromLTWH(
          size.width * 0.08,
          size.height * 0.1,
          size.width * 0.84,
          size.height * 0.45,
        ),
      );
    } else {
      window(
        Rect.fromLTWH(
          size.width * 0.08,
          size.height * 0.14,
          size.width * 0.5,
          size.height * 0.56,
        ),
      );
      window(
        Rect.fromLTWH(
          size.width * 0.38,
          size.height * 0.28,
          size.width * 0.5,
          size.height * 0.5,
        ),
      );
    }

    // 任务栏 / Dock
    if (os == OsKind.windows) {
      canvas.drawRect(
        Rect.fromLTWH(0, size.height - 30, size.width, 30),
        Paint()..color = const Color(0xE61F1F1E),
      );
      for (var i = 0; i < 6; i++) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset(size.width / 2 - 70 + i * 28, size.height - 15),
              width: 18,
              height: 18,
            ),
            const Radius.circular(5),
          ),
          Paint()..color = Colors.white.withValues(alpha: i == 1 ? 0.9 : 0.5),
        );
      }
    } else if (os == OsKind.macos) {
      canvas.drawRect(
        Rect.fromLTWH(0, 0, size.width, 20),
        Paint()..color = Colors.black.withValues(alpha: 0.35),
      );
      final dock = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(size.width / 2, size.height - 28),
          width: 230,
          height: 40,
        ),
        const Radius.circular(14),
      );
      canvas.drawRRect(
        dock,
        Paint()..color = Colors.white.withValues(alpha: 0.25),
      );
      for (var i = 0; i < 6; i++) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset(size.width / 2 - 85 + i * 34, size.height - 28),
              width: 26,
              height: 26,
            ),
            const Radius.circular(7),
          ),
          Paint()..color = Colors.white.withValues(alpha: 0.85),
        );
      }
    } else {
      canvas.drawRect(
        Rect.fromLTWH(0, 0, size.width, 22),
        Paint()..color = Colors.black.withValues(alpha: 0.4),
      );
    }

    final tp = TextPainter(
      text: TextSpan(
        text: title,
        style: const TextStyle(color: Colors.white70, fontSize: 11),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(
      canvas,
      Offset(
        size.width - tp.width - 10,
        os == OsKind.windows ? size.height - 22 : 4,
      ),
    );
  }

  @override
  bool shouldRepaint(_DesktopPainter old) => old.os != os || old.title != title;
}

// ====================================================================
// 被控指示器预览（docs/13 第 8 节）：主题与设置都无法关闭的强制提示。
// ====================================================================

class ControlledIndicatorPreview extends StatefulWidget {
  const ControlledIndicatorPreview({super.key});

  @override
  State<ControlledIndicatorPreview> createState() =>
      _ControlledIndicatorPreviewState();
}

class _ControlledIndicatorPreviewState extends State<ControlledIndicatorPreview>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  );
  Timer? _t;
  Duration _elapsed = const Duration(minutes: 12, seconds: 34);
  bool _control = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (CetMotion.reduced(context)) {
      _pulse.stop();
      _pulse.value = 0;
    } else if (!_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    }
  }

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsed += const Duration(seconds: 1));
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    // 仅查看 = 蓝；可控制 = 橙（docs/13 第 8 节）
    final color = _control ? c.risk[3] : c.risk[1];
    final os = Theme.of(context).platform == TargetPlatform.windows
        ? OsKind.windows
        : OsKind.macos;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: MockDesktop(os: os, title: '这是你的屏幕（预览）'),
          ),
          // 屏幕边缘框：4px，点击穿透
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _pulse,
                builder: (_, _) => DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: color.withValues(alpha: 0.7 + 0.3 * _pulse.value),
                      width: 4,
                    ),
                  ),
                ),
              ),
            ),
          ),
          // 悬浮条：顶部居中，可拖动但不能隐藏
          SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.only(top: 14),
                child: Material(
                  color: const Color(0xFF1A1A19),
                  elevation: 8,
                  borderRadius: BorderRadius.circular(28),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.circle, size: 10, color: color),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Text(
                            '笔记本 air 正在${_control ? '远程控制' : '查看'}此电脑',
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          fmtClock(_elapsed),
                          style: const TextStyle(
                            color: Colors.white70,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: () => setState(() => _control = !_control),
                          child: Text(_control ? '暂停' : '允许控制'),
                        ),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: c.critical,
                            minimumSize: const Size(0, 34),
                          ),
                          onPressed: () => Navigator.pop(context),
                          child: const Text('断开'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 24,
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Text(
                  '这是预览：被查看或被控制期间，这个边框、悬浮条和系统通知会一直存在，设置里无法关闭。',
                  style: TextStyle(color: Colors.white70),
                ),
              ),
            ),
          ),
          Positioned(
            right: 16,
            bottom: 16,
            child: TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('退出预览'),
            ),
          ),
        ],
      ),
    );
  }
}
