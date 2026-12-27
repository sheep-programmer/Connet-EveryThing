import 'package:flutter/material.dart';

import '../data/mesh_repository.dart';
import '../data/models.dart';
import '../features/terminal/terminal_workspace.dart';
import '../ai/ai_client.dart';
import 'settings_store.dart';

enum McpProfile { readonly, agent, full }

extension McpProfileX on McpProfile {
  String get label => switch (this) {
    McpProfile.readonly => '只读',
    McpProfile.agent => '代理（默认）',
    McpProfile.full => '完整',
  };
}

enum SharePolicy { idleOnly, always, dedicated, scheduled }

extension SharePolicyX on SharePolicy {
  String get label => switch (this) {
    SharePolicy.idleOnly => '只在空闲且接电时',
    SharePolicy.always => '始终贡献（限额，用户活跃时礼让）',
    SharePolicy.dedicated => '专用算力机（满额运行）',
    SharePolicy.scheduled => '定时窗口（00:00 到 08:00）',
  };
}

/// 本地界面设置（外观、本机共享策略、MCP 接入）。
class AppSettings extends ChangeNotifier {
  /// [store] 有值时，全部界面设置从上次保存的内容开始，并在每次修改后保存。
  AppSettings({AppSettingsStore? store}) : _store = store {
    final saved = store?.load();
    if (saved != null) {
      _themeMode = saved.themeMode;
      _reduceMotion = saved.reduceMotion;
      _sharePolicy = _sharePolicyFrom(saved.sharePolicy);
      _allowRemoteView = saved.allowRemoteView;
      _allowUnattended = saved.allowUnattended;
      _meshOnlyBrowse = saved.meshOnlyBrowse;
      _mcpProfile = _mcpProfileFrom(saved.mcpProfile);
      _mcpMaxRisk =
          Risk.values[saved.mcpMaxRisk.clamp(Risk.l0.index, Risk.l4.index)];
      _yieldCpuPct = saved.yieldCpuPct.clamp(5, 100);
      _terminalFontSize = saved.terminalFontSize.clamp(
        TerminalWorkspace.minFontSize,
        TerminalWorkspace.maxFontSize,
      );
      _cursorShape = saved.cursorShape;
      _cursorBlink = saved.cursorBlink;
      _cursorLine = saved.cursorLine;
      _cursorWidth = saved.cursorWidth.clamp(1, 4);
      _relayUrl = saved.relayUrl;
      _aiEndpoint = saved.endpoint;
      _aiModel = saved.model;
      _aiProtocol = saved.protocol;
      _aiApiKey = saved.apiKey;
      _aiBearerAuth = saved.bearerAuth;
    }
  }

  final AppSettingsStore? _store;

  ThemeMode _themeMode = ThemeMode.dark; // 默认深色
  bool _reduceMotion = false;
  SharePolicy _sharePolicy = SharePolicy.idleOnly;
  bool _allowRemoteView = true;
  bool _allowUnattended = false;
  bool _meshOnlyBrowse = true;
  McpProfile _mcpProfile = McpProfile.agent;
  Risk _mcpMaxRisk = Risk.l2;
  double _yieldCpuPct = 25;
  double _terminalFontSize = 13;
  CursorShape _cursorShape = CursorShape.bar;
  bool _cursorBlink = true;
  bool _cursorLine = true;
  int _cursorWidth = 2;
  int get cursorWidth => _cursorWidth;
  void setCursorWidth(int width) {
    final next = width.clamp(1, 4);
    if (next != _cursorWidth) _set(() => _cursorWidth = next);
  }

  CursorShape get cursorShape => _cursorShape;
  bool get cursorBlink => _cursorBlink;
  bool get cursorLine => _cursorLine;
  void setCursorShape(CursorShape shape) => _set(() => _cursorShape = shape);
  void setCursorBlink(bool value) => _set(() => _cursorBlink = value);
  void setCursorLine(bool value) => _set(() => _cursorLine = value);
  String _relayUrl = '';
  String _aiEndpoint = '';
  String _aiModel = '';
  String _aiApiKey = '';
  AiProtocol _aiProtocol = AiProtocol.openaiChat;
  bool _aiBearerAuth = false;

  ThemeMode get themeMode => _themeMode;
  bool get reduceMotion => _reduceMotion;
  SharePolicy get sharePolicy => _sharePolicy;
  bool get allowRemoteView => _allowRemoteView;
  bool get allowUnattended => _allowUnattended;
  bool get meshOnlyBrowse => _meshOnlyBrowse;
  McpProfile get mcpProfile => _mcpProfile;
  Risk get mcpMaxRisk => _mcpMaxRisk;
  double get yieldCpuPct => _yieldCpuPct;

  /// 终端字号在所有会话之间共用，并在下次启动时恢复。
  double get terminalFontSize => _terminalFontSize;

  /// Optional iroh-compatible relay used by the next native host start.
  /// Keeping this in the same private settings file makes the desktop and
  /// Android host use the same user-visible connection policy.
  String get relayUrl => _relayUrl;

  /// AI 助手用的模型服务（OpenAI 兼容，例如本机网关 http://127.0.0.1:3425/v1）。
  String get aiEndpoint => _aiEndpoint;
  String get aiModel => _aiModel;

  /// 需要密钥的服务用的 key。随应用设置保存在用户私有配置文件中。
  String get aiApiKey => _aiApiKey;

  /// 接口协议：OpenAI 兼容，或 Anthropic 消息接口（Claude Code 用的）。
  AiProtocol get aiProtocol => _aiProtocol;

  /// 密钥是否用 Bearer 发送（Claude Code 的 AUTH_TOKEN 是这样）。
  bool get aiBearerAuth => _aiBearerAuth;

  /// 地址和模型名都填了才算配置好。
  bool get aiConfigured => _aiEndpoint.isNotEmpty && _aiModel.isNotEmpty;

  void setThemeMode(ThemeMode v) => _set(() => _themeMode = v);
  void setReduceMotion(bool v) => _set(() => _reduceMotion = v);
  void setSharePolicy(SharePolicy v) => _set(() => _sharePolicy = v);
  void setAllowRemoteView(bool v) => _set(() => _allowRemoteView = v);
  void setAllowUnattended(bool v) => _set(() => _allowUnattended = v);
  void setMeshOnlyBrowse(bool v) => _set(() => _meshOnlyBrowse = v);
  void setMcpProfile(McpProfile v) => _set(() => _mcpProfile = v);
  void setMcpMaxRisk(Risk v) => _set(() => _mcpMaxRisk = v);
  void setYieldCpuPct(double v) =>
      _set(() => _yieldCpuPct = v.clamp(5, 100).toDouble());
  void setTerminalFontSize(double v) => _set(
    () => _terminalFontSize = v
        .clamp(TerminalWorkspace.minFontSize, TerminalWorkspace.maxFontSize)
        .toDouble(),
  );
  void setRelayUrl(String v) => _set(() => _relayUrl = v.trim());
  void setAiEndpoint(String v) => _setAi(() => _aiEndpoint = v.trim());
  void setAiModel(String v) => _setAi(() => _aiModel = v.trim());
  void setAiApiKey(String v) => _setAi(() => _aiApiKey = v.trim());
  void setAiProtocol(AiProtocol v) => _setAi(() => _aiProtocol = v);

  /// 一次性应用一个选定的服务（来自「本机 AI 工具」的「用这个服务」）。
  void setAiService(AiServiceChoice service) => _setAi(() {
    _aiEndpoint = service.endpoint.trim();
    _aiModel = service.model.trim();
    _aiProtocol = service.protocol;
    _aiApiKey = (service.apiKey ?? '').trim();
    _aiBearerAuth = service.bearerAuth;
  });

  void _setAi(VoidCallback f) => _set(f);

  void _set(VoidCallback f) {
    f();
    notifyListeners();
    _persist();
  }

  /// 写盘失败（只读目录、磁盘满）只意味着下次启动恢复默认值，
  /// 不能让当前界面的设置操作抛错。
  void _persist() {
    final store = _store;
    if (store == null) return;
    try {
      store.save(
        StoredSettings(
          themeMode: _themeMode,
          reduceMotion: _reduceMotion,
          sharePolicy: _sharePolicy.name,
          allowRemoteView: _allowRemoteView,
          allowUnattended: _allowUnattended,
          meshOnlyBrowse: _meshOnlyBrowse,
          mcpProfile: _mcpProfile.name,
          mcpMaxRisk: _mcpMaxRisk.index,
          yieldCpuPct: _yieldCpuPct,
          terminalFontSize: _terminalFontSize,
          cursorShape: _cursorShape,
          cursorBlink: _cursorBlink,
          cursorLine: _cursorLine,
          cursorWidth: _cursorWidth,
          relayUrl: _relayUrl,
          endpoint: _aiEndpoint,
          model: _aiModel,
          protocol: _aiProtocol,
          apiKey: _aiApiKey,
          bearerAuth: _aiBearerAuth,
        ),
      );
    } on Object {
      // 设置持久化是尽力而为，不影响当前会话。
    }
  }

  static SharePolicy _sharePolicyFrom(String name) =>
      SharePolicy.values.firstWhere(
        (value) => value.name == name,
        orElse: () => SharePolicy.idleOnly,
      );

  static McpProfile _mcpProfileFrom(String name) =>
      McpProfile.values.firstWhere(
        (value) => value.name == name,
        orElse: () => McpProfile.agent,
      );
}

/// 向下传递仓库与设置，避免引入状态管理依赖。
class CetScope extends InheritedWidget {
  const CetScope({
    super.key,
    required this.repo,
    required this.settings,
    this.terminals,
    required super.child,
  });

  final MeshRepository repo;
  final AppSettings settings;

  /// The open shells. Held here, above any page, so leaving the terminal page
  /// and coming back finds them still running.
  final TerminalWorkspace? terminals;

  static CetScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CetScope>()!;

  @override
  bool updateShouldNotify(CetScope old) =>
      repo != old.repo ||
      settings != old.settings ||
      terminals != old.terminals;
}

extension ScopeContext on BuildContext {
  MeshRepository get repo => CetScope.of(this).repo;
  AppSettings get settings => CetScope.of(this).settings;
  TerminalWorkspace get terminals {
    final workspace = CetScope.of(this).terminals;
    if (workspace == null) {
      throw StateError('CetScope was built without a terminal workspace');
    }
    return workspace;
  }
}

/// 订阅仓库变化并重建。
class MeshBuilder extends StatelessWidget {
  const MeshBuilder({super.key, required this.builder});
  final Widget Function(BuildContext context, MeshRepository repo) builder;

  @override
  Widget build(BuildContext context) {
    final repo = context.repo;
    return ListenableBuilder(
      listenable: repo,
      builder: (context, _) => builder(context, repo),
    );
  }
}
