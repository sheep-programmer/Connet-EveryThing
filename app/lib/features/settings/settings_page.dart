import '../../services/access_stub.dart'
    if (dart.library.io) 'access_panel.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../data/models.dart';
import '../../design/motion.dart';
import '../../design/shortcuts.dart';
import '../../ai/ai_client.dart';
import '../../ai/local_files_stub.dart'
    if (dart.library.io) '../../ai/local_files_io.dart';
import '../../design/theme.dart' show monoStyle;
import '../../design/tokens.dart';
import '../../design/widgets/cute_icons.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/press_feedback.dart';
import '../../design/widgets/risk_badge.dart';
import '../../design/widgets/status.dart';
import '../../design/widgets/term.dart';
import '../../platform/platform.dart';
import '../../platform/start_app_host.dart';
import '../../platform/android_remote_access.dart';
import '../../shell/emergency.dart';
import '../pairing/join_with_code_dialog.dart';
import '../session/remote_session_page.dart';
import '../terminal/terminal_caret.dart';
import 'about_card.dart';
import 'local_agents_panel.dart';
import 'theme_picker.dart';

/// 设置：本机共享策略、安全、网络、AI 接入（MCP）、外观。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsScrollPhysics extends ScrollPhysics {
  const _SettingsScrollPhysics({super.parent});

  @override
  _SettingsScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _SettingsScrollPhysics(parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    if (!isScrolling &&
        oldPosition.maxScrollExtent > 0 &&
        (newPosition.pixels - oldPosition.maxScrollExtent).abs() < 1 &&
        oldPosition.viewportDimension == newPosition.viewportDimension &&
        newPosition.maxScrollExtent > oldPosition.maxScrollExtent) {
      return newPosition.maxScrollExtent;
    }
    return super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
  }
}

class _SettingsPageState extends State<SettingsPage> {
  // 每个分区一个稳定的 GlobalKey。必须缓存：在 build 里新建会让分区每次重建都卸载重挂，状态丢失。
  final Map<String, GlobalKey> _anchors = {};
  final _selected = ValueNotifier<String?>(null);
  late final _scroll = ScrollController()..addListener(_trackSection);

  @override
  void dispose() {
    _scroll.dispose();
    _selected.dispose();
    super.dispose();
  }

  double? _sectionOffset(GlobalKey key) {
    final render = key.currentContext?.findRenderObject();
    if (render == null || !render.attached) return null;
    final viewport = RenderAbstractViewport.maybeOf(render);
    return viewport?.getOffsetToReveal(render, 0).offset;
  }

  void _trackSection() {
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
    final bottom = _scroll.position.extentAfter < 1 && _scroll.offset > 0;
    String? next;
    for (final entry in _anchors.entries) {
      final offset = _sectionOffset(entry.value);
      if (offset == null) continue;
      if (!bottom && offset > _scroll.offset + 22) break;
      next = entry.key;
    }
    _selected.value = next;
  }

  GlobalKey _anchor(String id) => _anchors.putIfAbsent(id, GlobalKey.new);

  Future<void> _jump(String id) async {
    final anchor = _anchors[id];
    if (anchor == null) return;
    final target = anchor.currentContext;
    if (target == null) return;
    await Scrollable.ensureVisible(
      target,
      duration: CetMotion.of(context, CetMotion.slow),
      curve: CetMotion.emphasized,
      alignment: 0,
    );
    if (!mounted || !target.mounted || !_scroll.hasClients) return;
    final offset = _sectionOffset(anchor);
    if (offset == null) return;
    final position = _scroll.position;
    if ((offset.clamp(0, position.maxScrollExtent) - position.pixels).abs() <
        1) {
      _selected.value = id;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.settings;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final isIos = defaultTargetPlatform == TargetPlatform.iOS;
        final live = context.repo.coreInfo.isLive;
        final showPlatformHost =
            !kIsWeb &&
            (defaultTargetPlatform == TargetPlatform.android ||
                (defaultTargetPlatform == TargetPlatform.macOS && live));
        // 跳转条只列出本次真正渲染出来的分区
        final aiReady = s.aiConfigured;
        final jumps = <_Jump>[
          if (live)
            const _Jump(
              'runtime',
              '运行时',
              CuteKind.overview,
              state: '原生核心在线',
              level: StatusLevel.good,
            )
          else ...[
            _Jump(
              'sharing',
              '本机共享',
              CuteKind.share,
              state: _policyShort(s.sharePolicy),
              level: StatusLevel.good,
            ),
            const _Jump(
              'security',
              '安全',
              CuteKind.shield,
              state: '被控提示常开',
              level: StatusLevel.good,
            ),
            const _Jump('network', '网络', CuteKind.relay, state: '直连优先'),
          ],
          if (showPlatformHost)
            _Jump(
              'host',
              defaultTargetPlatform == TargetPlatform.macOS ? 'Mac 宿主' : '移动宿主',
              CuteKind.devices,
              state: '启动与权限',
            ),
          _Jump(
            'mcp',
            'AI 接入',
            CuteKind.terminal,
            state: s.mcpProfile.label,
            level: StatusLevel.good,
          ),
          _Jump(
            'assistant',
            'AI 助手',
            CuteKind.chat,
            state: aiReady ? '已配置' : '未配置',
            level: aiReady ? StatusLevel.good : StatusLevel.warning,
          ),
          const _Jump('appearance', '外观', CuteKind.appearance, state: '主题与动效'),
          const _Jump('about', '关于', CuteKind.about, state: '版本信息'),
        ];
        final sections = <Widget>[
          if (live) ...[
            _Group(
              key: _anchor('runtime'),
              icon: CuteKind.overview,
              zh: '真实运行时',
              children: [
                _Row(
                  title: '共享能力',
                  subtitle: '专用目录文件共享与受限 WASM 任务。管理员可暂停 Pod 或收回所管理节点的共享。',
                ),
                _Row(title: '访问控制', subtitle: '管理操作需要本机确认；远程只接受已配对公钥与作用域令牌。'),
                _Row(
                  title: '跨设备连接',
                  subtitle: switch (defaultTargetPlatform) {
                    TargetPlatform.macOS =>
                      '在下方启动本机 QUIC 宿主并复制公开地址；其它设备仍需公钥配对和逐次访问审批。',
                    TargetPlatform.android =>
                      '在下方启动手机 QUIC 宿主；用短码完成设备配对，远端查看与控制由你逐次批准。',
                    _ =>
                      '通过独立 cetd 和 CLI 配置 QUIC 与自建中继；当前界面不展示未经测量的 NAT 或中继状态。',
                  },
                  trailing: TermAction(
                    '用短码加入网格',
                    onTap: () => showJoinWithCodeDialog(context),
                  ),
                ),
                _Row(
                  title: '当前边界',
                  subtitle: switch (defaultTargetPlatform) {
                    TargetPlatform.macOS =>
                      '远端查看与控制需要逐次审批；有活动远端屏幕会话时显示原生被控状态条。',
                    TargetPlatform.android =>
                      '屏幕与系统声音需系统投屏授权，控制需无障碍授权；只采集允许共享的媒体播放。',
                    _ => '未启用远程桌面、系统生物识别、CPU 百分比礼让与原生沙箱。',
                  },
                ),
              ],
            ),
            const VGap(18),
          ] else ...[
            _Group(
              key: _anchor('sharing'),
              icon: CuteKind.share,
              zh: '本机共享',
              children: [
                _Row(
                  title: '共享策略',
                  subtitle: '决定什么时候把算力借出去',
                  below: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final p in SharePolicy.values)
                        _Pick(
                          label: p.label,
                          kind: _policyKind(p),
                          selected: s.sharePolicy == p,
                          onTap: () => s.setSharePolicy(p),
                        ),
                    ],
                  ),
                ),
                _Row(
                  title: '用户活跃时礼让',
                  subtitle: '你在使用电脑时，Pod 最多占用 ${s.yieldCpuPct.round()}% CPU',
                  below: Slider(
                    value: s.yieldCpuPct,
                    min: 5,
                    max: 100,
                    divisions: 19,
                    label: '${s.yieldCpuPct.round()}%',
                    onChanged: s.setYieldCpuPct,
                  ),
                ),
                if (!isIos) ...[
                  _Row(
                    title: '允许其他设备查看本机屏幕',
                    subtitle: '每次查看仍需要你实时确认',
                    trailing: TermSwitch(
                      value: s.allowRemoteView,
                      onChanged: s.setAllowRemoteView,
                      semanticLabel: '允许查看屏幕',
                    ),
                  ),
                  _Row(
                    title: '允许无人值守访问',
                    subtitle: '开启后，已授权设备无需你在场确认即可远程控制。我们会定期提醒你这项仍然开着。',
                    trailing: TermSwitch(
                      value: s.allowUnattended,
                      onChanged: s.setAllowUnattended,
                      semanticLabel: '允许无人值守访问',
                    ),
                    warn: s.allowUnattended,
                  ),
                ] else
                  const _Note(
                    'iPhone 可以：控制其他设备、监控、批准请求、共享屏幕给其他设备查看、运行 WASM 小任务。iOS 不允许第三方应用被远程控制。',
                  ),
                _Row(
                  title: '仅在网格内浏览',
                  subtitle: '陌生设备无法看到本机的任何 Pod 名称',
                  trailing: TermSwitch(
                    value: s.meshOnlyBrowse,
                    onChanged: s.setMeshOnlyBrowse,
                    semanticLabel: '仅在网格内浏览',
                  ),
                ),
              ],
            ),
            const VGap(18),
            _Group(
              key: _anchor('security'),
              icon: CuteKind.shield,
              zh: '安全',
              children: [
                const _Row(
                  title: '被控提示',
                  subtitle: '被查看或控制时，屏幕边缘框、悬浮条和通知会一直显示。这一项不可关闭。',
                  trailing: Tag('始终开启', icon: Icons.lock_outline_rounded),
                ),
                _Row(
                  title: '紧急断开',
                  // 快捷键只写在桌面端的说明里，不做成按钮上的键帽；手机没有组合键。
                  subtitle: context.metrics.isDesktop
                      ? '立即断开所有远程会话，并冻结所有 Pod 任务。快捷键 ${CetShortcut.label(context.platform, 'Esc', ctrl: true, alt: true, shift: true)}'
                      : '立即断开所有远程会话，并冻结所有 Pod 任务',
                  trailing: TermAction(
                    '立即断开',
                    tone: ActionTone.danger,
                    dense: true,
                    onTap: () => emergencyRecall(context),
                  ),
                ),
                _Row(
                  title: '预览被控指示器',
                  subtitle: '看看别人控制你的电脑时，你的屏幕上会出现什么',
                  trailing: TermAction(
                    '预览',
                    onTap: () =>
                        Navigator.of(context, rootNavigator: true).push(
                          MaterialPageRoute<void>(
                            fullscreenDialog: true,
                            builder: (_) => const ControlledIndicatorPreview(),
                          ),
                        ),
                  ),
                ),
                _Row(
                  title: '网格根密钥备份',
                  subtitle: '尚未备份。根密钥丢失后无法找回，也无法加入或撤销设备。',
                  warn: true,
                  trailing: TermAction(
                    '查看备份说明',
                    tone: ActionTone.primary,
                    onTap: () => _showRootKeyBackupGuide(context),
                  ),
                ),
                const _Row(
                  title: '设备证书',
                  subtitle: '有效期 90 天，在线时自动续签 · 距到期 71 天',
                  trailing: StatusChip(
                    level: StatusLevel.good,
                    label: '有效',
                    compact: true,
                  ),
                ),
              ],
            ),
            const VGap(18),
            _Group(
              key: _anchor('network'),
              icon: CuteKind.relay,
              zh: '网络',
              children: [
                const _Row(
                  title: 'IPv6',
                  subtitle: '有全局可达的 IPv6 地址，优先用于直连',
                  trailing: StatusChip(
                    level: StatusLevel.good,
                    label: '可用',
                    compact: true,
                  ),
                ),
                const _Row(
                  title: '端口映射（UPnP / PCP）',
                  subtitle: '路由器未响应，已回退到打洞',
                  trailing: StatusChip(
                    level: StatusLevel.warning,
                    label: '不可用',
                    compact: true,
                  ),
                ),
                const _Row(
                  title: 'NAT 类型',
                  subtitle: '映射 EIM · 过滤 APDF · 发夹 否 · 绑定超时约 90 秒',
                  trailing: Tag('EIM / APDF'),
                ),
                _Row(
                  title: '中继',
                  subtitle: '直连失败时使用端到端加密的 iroh 兼容中继。地址会在下次启动宿主时生效。',
                  below: _Relays(
                    relayUrl: s.relayUrl,
                    onChanged: s.setRelayUrl,
                  ),
                ),
              ],
            ),
            const VGap(18),
          ],
          if (showPlatformHost) ...[
            _PlatformHostGroup(
              key: _anchor('host'),
              platform: defaultTargetPlatform,
            ),
            const VGap(18),
          ],
          _McpGroup(key: _anchor('mcp'), settings: s),
          const VGap(18),
          _AiAssistantGroup(key: _anchor('assistant'), settings: s),
          const VGap(18),
          _Group(
            key: _anchor('appearance'),
            icon: CuteKind.appearance,
            zh: '外观',
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 14),
                child: SettingsThemePicker(
                  mode: s.themeMode,
                  onChanged: s.setThemeMode,
                ),
              ),
              _Row(
                title: '终端光标',
                below: Material(
                  type: MaterialType.transparency,
                  child: CursorControls(settings: s),
                ),
              ),
              _Row(
                title: '减少动态效果',
                subtitle: '停用连线流光和过渡动画',
                trailing: TermSwitch(
                  value: s.reduceMotion,
                  onChanged: s.setReduceMotion,
                  semanticLabel: '减少动态效果',
                ),
              ),
            ],
          ),
          const VGap(18),
          AboutCard(key: _anchor('about'), info: context.repo.coreInfo),
        ];
        return LayoutBuilder(
          builder: (context, bounds) {
            final desktop = bounds.maxWidth >= 820 && bounds.maxHeight >= 360;
            final palette = context.cet;
            final margin = context.workspaceInset;
            final contentWidth = (bounds.maxWidth - margin * 2).clamp(
              0.0,
              1200.0,
            );
            final line =
                contentWidth / jumps.length >= 139 &&
                MediaQuery.textScalerOf(context).scale(13) < 16;
            final columns = line ? jumps.length : (jumps.length / 2).ceil();

            final content = Scrollbar(
              controller: _scroll,
              child: SingleChildScrollView(
                key: const ValueKey('settings-content'),
                controller: _scroll,
                physics: const _SettingsScrollPhysics(),
                padding: EdgeInsets.fromLTRB(margin, 0, margin, 24),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1200),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: sections,
                    ),
                  ),
                ),
              ),
            );
            return Column(
              children: [
                SizedBox(
                  width: contentWidth,
                  child: Padding(
                    padding: EdgeInsets.only(top: desktop ? 24 : 6),
                    child: Row(
                      children: [
                        const Expanded(child: PageHeader(title: '设置')),
                        if (!desktop)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: PopupMenuButton<String>(
                              key: const ValueKey('settings-sections'),
                              tooltip: '跳转到设置分区',
                              onSelected: _jump,
                              itemBuilder: (context) => [
                                for (final item in jumps)
                                  PopupMenuItem(
                                    value: item.id,
                                    child: Row(
                                      children: [
                                        CuteGlyph(
                                          item.kind,
                                          size: 17,
                                          color: palette.textSecondary,
                                        ),
                                        const SizedBox(width: 10),
                                        Text(item.label),
                                      ],
                                    ),
                                  ),
                              ],
                              child: ValueListenableBuilder(
                                valueListenable: _selected,
                                builder: (context, id, _) {
                                  final item = jumps.firstWhere(
                                    (jump) => jump.id == id,
                                    orElse: () => jumps.first,
                                  );
                                  return Container(
                                    constraints: BoxConstraints(
                                      maxWidth: contentWidth * .53,
                                      minHeight: 44,
                                    ),
                                    decoration: BoxDecoration(
                                      color: palette.surfaceRaised,
                                      borderRadius: BorderRadius.circular(
                                        context.metrics.radiusSm,
                                      ),
                                      border: Border.all(
                                        color: palette.borderSubtle,
                                      ),
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (contentWidth >= 255) ...[
                                          CuteGlyph(
                                            item.kind,
                                            size: 16,
                                            color: palette.brand,
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        Flexible(
                                          child: Text(
                                            item.label,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: context.text.titleSmall,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        const Icon(
                                          Icons.expand_more_rounded,
                                          size: 17,
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (desktop)
                  SizedBox(
                    width: contentWidth,
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 16),
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(
                          context.metrics.radiusLg,
                        ),
                        color: palette.surfaceSunken,
                        border: Border.all(color: palette.borderSubtle),
                      ),
                      child: ValueListenableBuilder(
                        valueListenable: _selected,
                        builder: (context, selected, _) => Wrap(
                          spacing: 2,
                          runSpacing: 2,
                          children: [
                            for (final item in jumps)
                              SizedBox(
                                width:
                                    (contentWidth - 10 - 2 * (columns - 1)) /
                                    columns,
                                child: _SectionItem(
                                  key: ValueKey('jump-${item.id}'),
                                  item: item,
                                  active:
                                      (selected ?? jumps.first.id) == item.id,
                                  onTap: () => _jump(item.id),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                Expanded(child: content),
              ],
            );
          },
        );
      },
    );
  }
}

class _PlatformHostGroup extends StatefulWidget {
  const _PlatformHostGroup({super.key, required this.platform});
  final TargetPlatform platform;

  @override
  State<_PlatformHostGroup> createState() => _PlatformHostGroupState();
}

class _PlatformHostGroupState extends State<_PlatformHostGroup>
    with WidgetsBindingObserver {
  late final _host = createPlatformHost(platform: widget.platform);
  bool get _isMac => widget.platform == TargetPlatform.macOS;
  PlatformHostStatus? _status;
  String? _error;
  bool _busy = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Starting is asynchronous (the service has to bind an endpoint), so keep
  /// looking until it settles instead of showing "starting" forever.
  void _watchWhileStarting(PlatformHostStatus? status) {
    _poll?.cancel();
    if (status?.state != PlatformHostState.starting) return;
    _poll = Timer.periodic(const Duration(seconds: 1), (timer) async {
      final next = await _host.status();
      if (!mounted) return timer.cancel();
      setState(() => _status = next);
      if (next.state != PlatformHostState.starting) timer.cancel();
    });
  }

  /// The system permission dialog is another screen: when the user comes back
  /// from it (or from system settings) the answer is already there.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_busy) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final status = await _host.status();
    if (!mounted) return;
    setState(() => _status = status);
    _watchWhileStarting(status);
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final status = await startAppHost(_host, relay: context.settings.relayUrl);
    if (!mounted) return;
    setState(() {
      _status = status;
      _busy = false;
      _error = status.state == PlatformHostState.failed ? status.message : null;
    });
    _watchWhileStarting(status);
  }

  /// The system prompt answers later, so look again a few times.
  Future<void> _requestPermissions() async {
    setState(() => _busy = true);
    var status = await _host.requestPermissions();
    for (var i = 0; i < 20 && mounted; i++) {
      if (status.capabilities['notifications']?.usable == true) break;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      status = await _host.status();
    }
    if (!mounted) return;
    setState(() {
      _status = status;
      _busy = false;
    });
  }

  Future<void> _requestMacPermission(String permission) async {
    setState(() => _busy = true);
    final status = await _host.requestPermissions(permission: permission);
    if (!mounted) return;
    setState(() {
      _status = status;
      _busy = false;
    });
  }

  Future<void> _stop() async {
    setState(() => _busy = true);
    final status = await _host.stop();
    if (!mounted) return;
    setState(() {
      _status = status;
      _busy = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final capability = status?.capabilities['rustQuicHost'];
    final running = status?.isRunning == true && capability?.usable == true;
    final level = switch (status?.state) {
      PlatformHostState.running => StatusLevel.good,
      PlatformHostState.blocked => StatusLevel.warning,
      PlatformHostState.failed => StatusLevel.critical,
      _ => StatusLevel.neutral,
    };
    final rawPeer = status?.details['peerId'];
    final rawAddress = status?.details['address'];
    final peer = rawPeer is String && rawPeer.isNotEmpty ? rawPeer : '端点待发布';
    final hasAddress = rawAddress is String && rawAddress.isNotEmpty;
    return _Group(
      icon: CuteKind.devices,
      zh: _isMac ? 'Mac 宿主' : '移动宿主',
      children: [
        if (!_isMac) const AndroidRemoteAccess(),
        if (_isMac) ...[
          _Row(
            title: '屏幕录制',
            subtitle:
                status?.capabilities['screenCapture']?.message ??
                '查看屏幕与系统声音需要屏幕录制权限；文件与 PTY 宿主不依赖此权限。',
            trailing: StatusChip(
              level: status?.capabilities['screenCapture']?.usable == true
                  ? StatusLevel.good
                  : StatusLevel.warning,
              label: status?.capabilities['screenCapture']?.usable == true
                  ? '已授权'
                  : '未授权',
              compact: true,
            ),
            below: status?.capabilities['screenCapture']?.usable == true
                ? null
                : TermAction(
                    '授予屏幕录制权限',
                    onTap: _busy
                        ? null
                        : () => _requestMacPermission('screenRecording'),
                  ),
          ),
          _Row(
            title: '辅助功能',
            subtitle:
                status?.capabilities['inputInjection']?.message ??
                '远程控制需要辅助功能权限；文件与 PTY 宿主不依赖此权限。',
            trailing: StatusChip(
              level: status?.capabilities['inputInjection']?.usable == true
                  ? StatusLevel.good
                  : StatusLevel.warning,
              label: status?.capabilities['inputInjection']?.usable == true
                  ? '已授权'
                  : '未授权',
              compact: true,
            ),
            below: status?.capabilities['inputInjection']?.usable == true
                ? null
                : TermAction(
                    '授予辅助功能权限',
                    onTap: _busy
                        ? null
                        : () => _requestMacPermission('accessibility'),
                  ),
          ),
        ],
        _Row(
          title: _isMac ? 'Rust / QUIC 本机宿主' : 'Rust / QUIC 前台宿主',
          subtitle:
              capability?.message ??
              (_isMac
                  ? '点击启动后，与当前应用共享本机运行时和审批队列。关闭应用会停止宿主。'
                  : '启动前台服务后，真实 Rust 节点和 iroh 端点会在服务进程中运行。'),
          trailing: StatusChip(
            level: level,
            label: (status?.state.wireName ?? 'unknown').toUpperCase(),
            compact: true,
          ),
        ),
        _Row(
          title: '端点状态',
          subtitle: running
              ? '$peer ${hasAddress ? '· 已生成公共地址' : ''}'
              : '未运行时不创建 QUIC 端点，也不宣称网络已连接。',
        ),
        if (_isMac && hasAddress)
          _Row(
            title: '公开端点地址',
            subtitle: '把地址交给要配对的设备；查看与控制仍需本机逐次批准。',
            trailing: TermAction(
              '复制地址',
              onTap: () => Clipboard.setData(ClipboardData(text: rawAddress)),
            ),
            below: SelectableText(rawAddress, style: monoStyle(context)),
          ),
        if (!_isMac)
          _Row(
            title: '网络绑定',
            subtitle: 'Android 网络绑定仍未实现，调用会 fail-closed；当前使用系统默认网络。',
          ),
        _Row(
          title: '控制',
          subtitle: _error ?? status?.message,
          warn: _error != null,
          below: Wrap(
            spacing: 8,
            children: [
              TermAction(
                _busy ? '处理中…' : '启动宿主',
                tone: ActionTone.primary,
                onTap: _busy || status?.canStart != true ? null : _start,
              ),
              TermAction(
                '停止',
                onTap: _busy || status?.canStop != true ? null : _stop,
              ),
              if (!_isMac &&
                  status != null &&
                  status.capabilities['notifications']?.usable == false)
                TermAction(
                  '授予通知权限',
                  key: const ValueKey('host-grant-notifications'),
                  tone: ActionTone.primary,
                  onTap: _busy ? null : _requestPermissions,
                ),
              TermAction('刷新', onTap: _busy ? null : _refresh),
            ],
          ),
        ),
      ],
    );
  }
}

/// 终端里的 AI 助手用的模型服务。地址和模型名都填了才会真的调用模型。
class _AiAssistantGroup extends StatelessWidget {
  const _AiAssistantGroup({super.key, required this.settings});
  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return _Group(
      icon: CuteKind.chat,
      zh: 'AI 助手',
      children: [
        if (context.metrics.isDesktop && !kIsWeb)
          _Row(
            title: '本机 AI 工具',
            below: LocalAgentsPanel(
              loadFiles: loadLocalFiles,
              onUseService: settings.setAiService,
            ),
          ),
        _Row(
          title: '接口协议',
          below: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _Pick(
                label: 'OpenAI 兼容',
                selected: settings.aiProtocol == AiProtocol.openaiChat,
                onTap: () => settings.setAiProtocol(AiProtocol.openaiChat),
              ),
              _Pick(
                label: 'Anthropic 消息接口',
                selected: settings.aiProtocol == AiProtocol.anthropicMessages,
                onTap: () =>
                    settings.setAiProtocol(AiProtocol.anthropicMessages),
              ),
              _Pick(
                label: 'OpenAI Responses',
                selected: settings.aiProtocol == AiProtocol.openaiResponses,
                onTap: () => settings.setAiProtocol(AiProtocol.openaiResponses),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              _SettingsField(
                fieldKey: const ValueKey('ai-endpoint'),
                icon: Icons.link_rounded,
                label: '模型服务地址',
                initial: settings.aiEndpoint,
                hint: 'http://127.0.0.1:3425/v1',
                onChanged: settings.setAiEndpoint,
              ),
              _SettingsField(
                fieldKey: const ValueKey('ai-model'),
                icon: Icons.view_in_ar_outlined,
                label: '模型名',
                initial: settings.aiModel,
                hint: 'auto/deepseek-v4.1-flash',
                onChanged: settings.setAiModel,
                style: monoStyle(context, size: 13, color: c.textPrimary),
              ),
              _SettingsField(
                fieldKey: const ValueKey('ai-api-key'),
                icon: Icons.key_outlined,
                label: 'API 密钥（可选）',
                initial: settings.aiApiKey,
                hint: '留空则不带密钥',
                onChanged: settings.setAiApiKey,
                style: monoStyle(context, size: 13, color: c.textPrimary),
                obscure: true,
              ),
              Text('密钥保存在本机私有配置文件中，未加密。', style: context.text.bodySmall),
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingsField extends StatefulWidget {
  const _SettingsField({
    required this.fieldKey,
    required this.icon,
    required this.label,
    required this.initial,
    required this.hint,
    required this.onChanged,
    this.style,
    this.obscure = false,
  });

  final Key fieldKey;
  final IconData icon;
  final String label;
  final bool obscure;
  final String initial;
  final String hint;
  final ValueChanged<String> onChanged;
  final TextStyle? style;

  @override
  State<_SettingsField> createState() => _SettingsFieldState();
}

class _SettingsFieldState extends State<_SettingsField> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void didUpdateWidget(covariant _SettingsField old) {
    super.didUpdateWidget(old);
    // 值从别处改了（例如「用这个服务」）时同步进来；键入时两边本来就相等，不会打断输入。
    if (widget.initial != _controller.text) _controller.text = widget.initial;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final title = Row(
      children: [
        Icon(widget.icon, size: 16, color: context.cet.textMuted),
        const SizedBox(width: 8),
        Expanded(child: Text(widget.label, style: context.text.titleSmall)),
      ],
    );
    final field = Semantics(
      label: widget.label,
      child: TextField(
        key: widget.fieldKey,
        controller: _controller,
        style: widget.style,
        obscureText: widget.obscure,
        decoration: InputDecoration(hintText: widget.hint, isDense: true),
        onChanged: widget.onChanged,
      ),
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        final labelWidth = MediaQuery.textScalerOf(context).scale(156);
        if (bounds.maxWidth < labelWidth + 360) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [title, field],
          );
        }
        return Row(
          children: [
            SizedBox(width: labelWidth, child: title),
            Expanded(child: field),
          ],
        );
      },
    );
  }
}

class _McpGroup extends StatelessWidget {
  const _McpGroup({super.key, required this.settings});
  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final c = context.cet;
    if (context.repo.coreInfo.isLive) {
      return const _Group(
        icon: CuteKind.terminal,
        zh: 'AI 接入（MCP）',
        children: [
          AccessPanel(),
          _Row(
            title: '独立服务接入',
            subtitle: '先启动 cetd 并批准作用域令牌。daemon/mesh 模式可与 MCP 使用同一服务；local 内嵌模式需使用独立运行目录。',
          ),
          _Row(
            title: '只读入口',
            below: SelectableText(
              'cet --data-dir <daemon目录> --token-file <令牌文件> mcp',
            ),
          ),
          _Row(
            title: 'Pod 写入与计算',
            subtitle: '使用对应 Pod 的令牌，并增加 --allow-writes。审批和发放令牌不向 AI 暴露。',
          ),
        ],
      );
    }
    final cmd =
        'claude mcp add cet -- cet --data-dir <daemon目录> '
        '--token-file <令牌文件> mcp '
        '--profile ${s.mcpProfile.name} --max-risk ${s.mcpMaxRisk.index}';
    return _Group(
      icon: CuteKind.terminal,
      zh: 'AI 接入（MCP）',
      children: [
        _Row(
          title: '工具配置档',
          subtitle: '决定暴露哪些工具，工具越少，占用的上下文越少',
          below: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final p in McpProfile.values)
                _Pick(
                  label: p.label,
                  selected: s.mcpProfile == p,
                  onTap: () => s.setMcpProfile(p),
                ),
            ],
          ),
        ),
        _Row(
          title: 'AI 的风险上限',
          subtitle: '超过上限的工具调用会被直接拒绝；需要时再提高上限',
          below: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final r in Risk.values)
                Semantics(
                  button: true,
                  enabled: r != Risk.l4,
                  selected: s.mcpMaxRisk == r,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: r == Risk.l4 ? null : () => s.setMcpMaxRisk(r),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: s.mcpMaxRisk == r ? c.brandSoft : c.surfaceBase,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: s.mcpMaxRisk == r ? c.brand : c.borderSubtle,
                          width: s.mcpMaxRisk == r ? 1.5 : 1,
                        ),
                      ),
                      child: r == Risk.l4
                          ? Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.lock_outline_rounded,
                                  size: 14,
                                  color: c.textMuted,
                                ),
                                const SizedBox(width: 5),
                                RiskBadge(r, size: 14),
                              ],
                            )
                          : RiskBadge(r, size: 14),
                    ),
                  ),
                ),
            ],
          ),
        ),
        _Row(
          title: '接入命令',
          subtitle: '先由 cetd 签发作用域令牌，再把令牌文件交给 MCP；MCP 不会自行提升权限',
          below: CodeBlock(cmd),
        ),
      ],
    );
  }
}

Future<void> _showRootKeyBackupGuide(BuildContext context) => showDialog<void>(
  context: context,
  builder: (dialogContext) => AlertDialog(
    title: const Text('备份网格根密钥'),
    content: const Text(
      '当前应用不会在界面中导出根密钥，也不会把私钥复制到剪贴板。\n\n'
      '请在应用私有数据目录停止宿主后，使用系统加密备份工具备份完整的 CET 运行目录。'
      '不要把 mesh.key 上传到网盘或发送给其他人。恢复时需要保留文件权限，并在恢复后重新启动应用。',
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(dialogContext),
        child: const Text('知道了'),
      ),
    ],
  ),
);

class _Relays extends StatelessWidget {
  const _Relays({required this.relayUrl, required this.onChanged});

  final String relayUrl;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final current = relayUrl.trim();
    Widget row(String name, String detail, bool home) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Text(
            '▪ ',
            style: context.text.bodyLarge?.copyWith(color: c.textMuted),
          ),
          Expanded(child: Text(name, style: context.text.bodyLarge)),
          Text(detail, style: context.text.bodySmall),
          if (home) ...[const SizedBox(width: 8), const Tag('home')],
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (current.isEmpty) ...[
          Text(
            '未配置自建中继，当前使用直连优先策略。',
            style: context.text.bodySmall?.copyWith(color: c.textSecondary),
          ),
        ] else ...[
          row(current, '已保存', true),
        ],
        const SizedBox(height: 8),
        _RelayField(initial: current, onChanged: onChanged),
        Align(
          alignment: Alignment.centerLeft,
          child: Text(
            '格式示例 https://relay.example.com',
            style: context.text.labelSmall?.copyWith(color: c.textMuted),
          ),
        ),
      ],
    );
  }
}

class _RelayField extends StatefulWidget {
  const _RelayField({required this.initial, required this.onChanged});

  final String initial;
  final ValueChanged<String> onChanged;

  @override
  State<_RelayField> createState() => _RelayFieldState();
}

class _RelayFieldState extends State<_RelayField> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void didUpdateWidget(covariant _RelayField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initial != widget.initial &&
        widget.initial != _controller.text) {
      _controller.text = widget.initial;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextField(
        key: const ValueKey('relay-url'),
        controller: _controller,
        keyboardType: TextInputType.url,
        autocorrect: false,
        enableSuggestions: false,
        decoration: const InputDecoration(
          labelText: '自建中继 URL',
          hintText: 'https://relay.example.com',
          isDense: true,
        ),
        onChanged: widget.onChanged,
      ),
      const SizedBox(height: 8),
      TermAction(
        '添加自建中继',
        key: const ValueKey('relay-save'),
        tone: ActionTone.primary,
        dense: true,
        onTap: () {
          widget.onChanged(_controller.text);
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              const SnackBar(content: Text('自建中继地址已保存，下次启动宿主时生效')),
            );
        },
      ),
    ],
  );
}

class _Jump {
  const _Jump(
    this.id,
    this.label,
    this.kind, {
    this.state = '',
    this.level = StatusLevel.neutral,
  });
  final String id;
  final String label;
  final CuteKind kind;
  final String state;
  final StatusLevel level;
}

CuteKind _policyKind(SharePolicy p) => switch (p) {
  SharePolicy.idleOnly => CuteKind.pause,
  SharePolicy.always => CuteKind.gauge,
  SharePolicy.dedicated => CuteKind.compute,
  SharePolicy.scheduled => CuteKind.history,
};

String _policyShort(SharePolicy p) => switch (p) {
  SharePolicy.idleOnly => '空闲接电',
  SharePolicy.always => '限额共享',
  SharePolicy.dedicated => '满额运行',
  SharePolicy.scheduled => '定时窗口',
};

class _SectionItem extends StatelessWidget {
  const _SectionItem({
    super.key,
    required this.item,
    required this.active,
    required this.onTap,
  });
  final _Jump item;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    final color = active ? palette.brand : palette.textSecondary;
    return Semantics(
      button: true,
      selected: active,
      label: '${item.label}，${item.state}',
      onTap: onTap,
      child: ExcludeSemantics(
        child: PressFeedback(
          onTap: onTap,
          pressedScale: 0.99,
          builder: (context, state) => AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: active
                  ? palette.surfaceRaised
                  : state.hovered || state.pressed
                  ? palette.brandSoft
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(context.metrics.radiusMd),
              border: Border.all(
                color: state.focused
                    ? palette.brand
                    : active
                    ? palette.borderSubtle
                    : Colors.transparent,
              ),
            ),
            child: Row(
              children: [
                CuteGlyph(item.kind, size: 18, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.text.titleSmall?.copyWith(color: color),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        item.state,
                        maxLines: 1,
                        style: context.text.labelSmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                if (item.level != StatusLevel.neutral)
                  StatusDot(color: item.level.color(palette), size: 6),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Group extends StatelessWidget {
  const _Group({
    super.key,
    required this.zh,
    this.icon,
    required this.children,
  });
  final String zh;
  final CuteKind? icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final m = context.metrics;
    return Container(
      padding: EdgeInsets.fromLTRB(
        m.isDesktop ? 18 : 14,
        14,
        m.isDesktop ? 18 : 14,
        4,
      ),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(m.radiusLg),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (icon != null) ...[
                CuteBadge(icon!, color: c.brand, size: 30),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(zh, style: context.text.titleLarge),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const Divider(),
            children[i],
          ],
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.title,
    this.subtitle,
    this.trailing,
    this.below,
    this.warn = false,
  });
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Widget? below;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final t = trailing;
    final compactTrailing =
        t is TermSwitch ||
        t is Tag ||
        t is StatusChip ||
        t is TermAction ||
        t is Text;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: warn ? c.warning.withValues(alpha: 0.06) : Colors.transparent,
        borderRadius: BorderRadius.circular(context.metrics.radiusSm),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: warn ? 8 : 0, vertical: 13),
        child: LayoutBuilder(
          builder: (context, box) {
            // 窄屏下，较宽的控件（分段控件、快捷键）移到标题下方
            final inline =
                t != null &&
                ((compactTrailing && box.maxWidth >= 252) ||
                    box.maxWidth >= 560);
            final head = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (warn) ...[
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: c.warning,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(title, style: context.text.titleMedium),
                    ),
                  ],
                ),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(subtitle!, style: context.text.bodySmall),
                  ),
              ],
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (inline)
                  Row(
                    children: [
                      Expanded(child: head),
                      const SizedBox(width: 16),
                      t,
                    ],
                  )
                else ...[
                  head,
                  if (t != null) ...[const SizedBox(height: 8), t],
                ],
                if (below != null) ...[const SizedBox(height: 10), below!],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.info.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.info.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline_rounded, size: 18, color: c.info),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: context.text.bodyMedium)),
        ],
      ),
    );
  }
}

/// 选项卡片：代替文字药丸。选中时有品牌色边框、淡底和勾，图标可选。
class _Pick extends StatelessWidget {
  const _Pick({
    required this.label,
    required this.selected,
    required this.onTap,
    this.kind,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final CuteKind? kind;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: onTap,
      child: ExcludeSemantics(
        child: PressFeedback(
          onTap: onTap,
          builder: (context, s) => AnimatedContainer(
            duration: CetMotion.of(context, CetMotion.fast),
            constraints: BoxConstraints(
              minHeight: context.metrics.controlHeight,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: selected
                  ? c.brandSoft
                  : (s.hovered
                        ? c.brand.withValues(alpha: 0.08)
                        : c.surfaceRaised),
              borderRadius: BorderRadius.circular(context.metrics.radiusSm),
              border: Border.all(
                color: selected || s.focused ? c.brand : c.borderSubtle,
                width: selected || s.focused ? 1.5 : 1,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (kind != null) ...[
                  CuteGlyph(
                    kind!,
                    size: 18,
                    color: selected ? c.brand : c.textSecondary,
                  ),
                  const SizedBox(width: 8),
                ],
                Flexible(
                  child: Text(
                    label,
                    style: context.text.labelMedium?.copyWith(
                      color: selected ? c.textPrimary : c.textSecondary,
                    ),
                  ),
                ),
                if (selected) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check_circle_rounded, size: 16, color: c.brand),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
