import '../features/terminal/direct/desk_stub.dart'
    if (dart.library.io) '../features/terminal/direct/sftp_io.dart'
    show clearDownloadCache;
import '../services/access_stub.dart'
    if (dart.library.io) '../services/access_desk.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../core/core_repository.dart';
import '../core/live_operations.dart';
import '../data/mesh_repository.dart';
import '../features/terminal/terminal_backend.dart';
import '../features/terminal/terminal_workspace.dart';
import '../design/theme.dart';
import '../design/motion.dart';
import '../shell/adaptive_shell.dart';
import 'app_state.dart';

class CetApp extends StatefulWidget {
  const CetApp({
    super.key,
    required this.repo,
    this.settings,
    this.platformOverride,
    this.initialPath = '/',
  });

  /// 起始路由，例如 `/shares/pods/desk/ml`
  final String initialPath;

  final MeshRepository repo;
  final AppSettings? settings;

  /// 用于在一个平台上预览另一个平台的外观（开发调试、截图）
  final TargetPlatform? platformOverride;

  @override
  State<CetApp> createState() => _CetAppState();
}

class _CetAppState extends State<CetApp> with WidgetsBindingObserver {
  late final AppSettings _settings = widget.settings ?? AppSettings();
  bool _wasInBackground = false;

  /// Real shells through the core when there is one; a scripted, clearly
  /// labelled demo otherwise.
  late final TerminalWorkspace _terminals = TerminalWorkspace(
    backend: switch (widget.repo.live) {
      final live? => LiveTerminalBackend(live),
      null => DemoTerminalBackend(),
    },
    initialFontSize: _settings.terminalFontSize,
    onFontSizeChanged: _settings.setTerminalFontSize,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Inactive still leaves the window on screen (macOS menus, focus changes).
    // Hidden/paused means nobody can see the terminals: stop polling the hosts.
    _terminals.setPaused(
      state == AppLifecycleState.hidden || state == AppLifecycleState.paused,
    );
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _wasInBackground = true;
    } else if (state == AppLifecycleState.resumed && _wasInBackground) {
      _wasInBackground = false;
      final repo = widget.repo;
      if (repo is CoreRepository) unawaited(repo.refreshAfterResume());
    }
    super.didChangeAppLifecycleState(state);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Closing the window must not leave shells running on a host.
    stopAccessDesk();
    clearDownloadCache();
    _terminals.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CetScope(
      repo: widget.repo,
      settings: _settings,
      terminals: _terminals,
      child: ListenableBuilder(
        listenable: _settings,
        builder: (context, _) {
          final platform = widget.platformOverride ?? defaultTargetPlatform;
          return MaterialApp(
            title: 'CET',
            debugShowCheckedModeBanner: false,
            // Text and surface colours must switch together, even on a slow frame.
            themeAnimationStyle: AnimationStyle.noAnimation,
            themeMode: _settings.themeMode,
            theme: buildTheme(Brightness.light, platform: platform),
            darkTheme: buildTheme(Brightness.dark, platform: platform),
            builder: (context, child) {
              // 「减少动态效果」设置并入系统无障碍选项
              final mq = MediaQuery.of(context);
              return MediaQuery(
                data: mq.copyWith(
                  disableAnimations:
                      mq.disableAnimations || _settings.reduceMotion,
                ),
                child: CetThemeTransition(child: child!),
              );
            },
            home: AdaptiveShell(initialPath: widget.initialPath),
          );
        },
      ),
    );
  }
}
