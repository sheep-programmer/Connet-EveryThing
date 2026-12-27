import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/mesh_repository.dart';
import '../design/theme.dart';
import '../design/tokens.dart';
import '../design/widgets/cet_logo.dart';
import 'app_state.dart';
import 'bootstrap.dart';
import 'cet_app.dart';

/// 先显示窗口，再在后台打开核心。
///
/// Rust 核心的首次快照、远程连接和运行目录初始化都可能要几百毫秒；如果
/// 在 `runApp` 之前 await，用户看到的是没有内容的窗口。这里把这段时间变成
/// 一个明确的启动页，核心就绪后无缝换成真正的界面。
class CetBoot extends StatefulWidget {
  const CetBoot({
    super.key,
    required this.settings,
    this.choice,
    this.platform,
    this.initialPath = '/',
    this.open,
  });

  final AppSettings settings;
  final String? choice;
  final TargetPlatform? platform;
  final String initialPath;

  /// 测试注入；生产环境走 [openRepository]。
  final Future<MeshRepository> Function()? open;

  @override
  State<CetBoot> createState() => _CetBootState();
}

class _CetBootState extends State<CetBoot> {
  static const _window = OptionalMethodChannel('dev.cet.cet_app/window');
  ThemeMode? _windowTheme;
  MeshRepository? _repo;
  String? _error;
  bool _opening = false;

  /// 只有本页自己打开的核心才由本页释放；[CetBoot.open] 注入的仓库归调用方所有。
  bool _ownsRepo = false;

  @override
  void initState() {
    super.initState();
    widget.settings.addListener(_syncWindowTheme);
    _syncWindowTheme();
    _load();
  }

  @override
  void didUpdateWidget(CetBoot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.settings != widget.settings) {
      oldWidget.settings.removeListener(_syncWindowTheme);
      widget.settings.addListener(_syncWindowTheme);
    }
    _syncWindowTheme();
  }

  void _syncWindowTheme() {
    if (kIsWeb ||
        (widget.platform ?? defaultTargetPlatform) != TargetPlatform.macOS) {
      return;
    }
    final mode = widget.settings.themeMode;
    if (_windowTheme == mode) return;
    _windowTheme = mode;
    _window.invokeMethod<void>('setAppearance', mode.name);
  }

  @override
  void dispose() {
    widget.settings.removeListener(_syncWindowTheme);
    // 核心持有轮询定时器和真实连接；启动页消失时必须一起释放。
    if (_ownsRepo) _repo?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _error = null;
    });
    try {
      final injected = widget.open;
      final repo =
          await (injected?.call() ?? openRepository(choice: widget.choice));
      if (!mounted) {
        // 启动过程中窗口已经关闭：不要在后台留一个无人释放的核心。
        if (injected == null) repo.dispose();
        return;
      }
      setState(() {
        _ownsRepo = injected == null;
        _repo = repo;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = startupErrorMessage(error));
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final repo = _repo;
    if (repo != null) {
      return CetApp(
        repo: repo,
        settings: widget.settings,
        platformOverride: widget.platform,
        initialPath: widget.initialPath,
      );
    }
    return MaterialApp(
      title: 'CET',
      debugShowCheckedModeBanner: false,
      themeAnimationStyle: AnimationStyle.noAnimation,
      themeMode: widget.settings.themeMode,
      theme: buildTheme(Brightness.light, platform: widget.platform),
      darkTheme: buildTheme(Brightness.dark, platform: widget.platform),
      home: _BootScreen(error: _error, opening: _opening, onRetry: _load),
    );
  }
}

class _BootScreen extends StatelessWidget {
  const _BootScreen({
    required this.error,
    required this.opening,
    required this.onRetry,
  });

  final String? error;
  final bool opening;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final failed = error != null;
    return Scaffold(
      backgroundColor: c.surfaceBase,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.brandSoft.withValues(alpha: .4),
                    shape: BoxShape.circle,
                    border: Border.all(color: c.brand.withValues(alpha: .25)),
                    boxShadow: [
                      BoxShadow(
                        color: c.brand.withValues(alpha: .12),
                        blurRadius: 40,
                      ),
                    ],
                  ),
                  child: const CetLogo(size: 68),
                ),
                const SizedBox(height: 18),
                Text(
                  failed ? '核心启动失败' : '正在打开 CET',
                  key: const ValueKey('cet-boot-title'),
                  style: context.text.headlineMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  failed ? error! : '正在连接本机核心并读取设备状态…',
                  key: const ValueKey('cet-boot-message'),
                  textAlign: TextAlign.center,
                  style: context.text.bodyMedium?.copyWith(
                    color: failed ? c.critical : c.textSecondary,
                  ),
                ),
                const SizedBox(height: 20),
                if (!failed)
                  SizedBox(
                    width: 180,
                    child: LinearProgressIndicator(
                      key: const ValueKey('cet-boot-progress'),
                      minHeight: 3,
                      backgroundColor: c.surfaceSunken,
                    ),
                  )
                else
                  FilledButton.tonal(
                    key: const ValueKey('cet-boot-retry'),
                    onPressed: opening ? null : onRetry,
                    child: const Text('重试'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
