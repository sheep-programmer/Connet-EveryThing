import 'package:flutter/material.dart';

import '../../core/app_operations.dart';
import '../../data/app_models.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/term.dart';

/// 设备详情里的「应用」：列出这台设备上已安装的应用，可以打开，也可以「接入 AI」
/// 看 AI 通过无障碍结构能读到什么。打开与读取都由核心转给目标设备，并经本机 owner 批准；
/// 没有权限或不支持时说明原因，不编造应用列表。
class DeviceAppsPanel extends StatefulWidget {
  const DeviceAppsPanel({
    super.key,
    required this.nodeId,
    required this.operations,
    required this.demo,
  });

  final String nodeId;
  final AppOperations operations;

  /// 演示数据要明确标出来，不能被当成真实设备。
  final bool demo;

  @override
  State<DeviceAppsPanel> createState() => _DeviceAppsPanelState();
}

class _Note {
  const _Note(this.text, {this.error = false});
  final String text;
  final bool error;
}

class _DeviceAppsPanelState extends State<DeviceAppsPanel> {
  late Future<AppInventory> _inventory;
  String _query = '';
  final _busy = <String>{};
  final _notes = <String, _Note>{};

  @override
  void initState() {
    super.initState();
    _inventory = widget.operations.apps(widget.nodeId);
  }

  @override
  void didUpdateWidget(DeviceAppsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The same State is reused when the selected device changes. Everything that
    // belongs to the old device must go, including launches still in flight.
    if (oldWidget.nodeId != widget.nodeId ||
        oldWidget.operations != widget.operations) {
      _inventory = widget.operations.apps(widget.nodeId);
      _query = '';
      _busy.clear();
      _notes.clear();
    }
  }

  Future<_Note> _launch(AppEntry app) async {
    try {
      final result = await widget.operations.launch(
        widget.nodeId,
        app.bundleId,
      );
      return result.pending
          ? _Note('等待本机 owner 批准（审批 ${result.approvalId}），批准后才会打开')
          : const _Note('已启动');
    } on AppError catch (error) {
      return _Note(error.message, error: true);
    } catch (error) {
      return _Note('打开失败：$error', error: true);
    }
  }

  Future<void> _open(AppEntry app) async {
    final nodeId = widget.nodeId;
    setState(() {
      _busy.add(app.bundleId);
      _notes.remove(app.bundleId);
    });
    final note = await _launch(app);
    if (!mounted || widget.nodeId != nodeId) return;
    setState(() {
      _busy.remove(app.bundleId);
      _notes[app.bundleId] = note;
    });
  }

  void _attach(AppEntry app) {
    showDialog<void>(
      context: context,
      builder: (_) => _AttachDialog(
        nodeId: widget.nodeId,
        operations: widget.operations,
        app: app,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return FutureBuilder<AppInventory>(
      future: _inventory,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          final error = snapshot.error;
          // 演示核心没有 app_list，回的是 unsupported。那是后端诊断，不是
          // 读取失败：整块不画，别把英文错误码当成设备的问题。
          if (error is AppError && error.unsupported) {
            return const SizedBox.shrink();
          }
          final message = error is AppError ? error.message : '读取应用列表失败：$error';
          return TermPanel(
            title: 'APPS',
            zh: '应用',
            child: Text(
              message,
              style: context.text.bodySmall?.copyWith(color: c.warning),
            ),
          );
        }
        final inventory = snapshot.data;
        if (inventory == null) {
          return TermPanel(
            title: 'APPS',
            zh: '应用',
            child: Text('正在读取这台设备上的应用…', style: context.text.bodySmall),
          );
        }
        final query = _query.trim().toLowerCase();
        final shown = [
          for (final app in inventory.apps)
            if (query.isEmpty ||
                app.name.toLowerCase().contains(query) ||
                app.bundleId.toLowerCase().contains(query))
              app,
        ];
        return TermPanel(
          title: 'APPS',
          zh: '应用',
          count: inventory.apps.length,
          trailing: widget.demo
              ? Text(
                  '演示数据',
                  style: context.text.bodySmall?.copyWith(color: c.warning),
                )
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!inventory.supported)
                Text(
                  inventory.reason,
                  style: context.text.bodySmall?.copyWith(color: c.warning),
                )
              else if (!inventory.accessibilityTrusted) ...[
                Text(
                  '尚未授予辅助功能权限，AI 暂时不能读取这台设备上应用的界面。'
                  '${accessibilityHint(Theme.of(context).platform)}'
                  '应用列表与打开不受影响。',
                  style: context.text.bodySmall?.copyWith(color: c.warning),
                ),
                const VGap(10),
              ],
              TextField(
                decoration: const InputDecoration(
                  isDense: true,
                  prefixIcon: Icon(Icons.search_rounded, size: 18),
                  hintText: '搜索应用',
                ),
                onChanged: (value) => setState(() => _query = value),
              ),
              const VGap(8),
              if (shown.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    inventory.apps.isEmpty ? '这台设备上没有找到应用' : '没有匹配的应用',
                    style: context.text.bodySmall,
                  ),
                ),
              for (final app in shown)
                _AppRow(
                  app: app,
                  busy: _busy.contains(app.bundleId),
                  note: _notes[app.bundleId],
                  onOpen: () => _open(app),
                  onAttach: () => _attach(app),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _AppRow extends StatelessWidget {
  const _AppRow({
    required this.app,
    required this.busy,
    required this.note,
    required this.onOpen,
    required this.onAttach,
  });

  final AppEntry app;
  final bool busy;
  final _Note? note;
  final VoidCallback onOpen;
  final VoidCallback onAttach;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (context.windowClass.atLeastExpanded) ...[
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: c.brandSoft,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    app.name.isEmpty
                        ? '?'
                        : app.name.characters.first.toUpperCase(),
                    style: context.text.titleMedium?.copyWith(color: c.brand),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      app.name,
                      style: context.text.titleSmall?.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                    Text(
                      '${app.version.isEmpty ? '版本未知' : app.version} · ${app.bundleId}',
                      style: monoStyle(context, size: 11, color: c.textMuted),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              TermAction(
                '打开',
                icon: context.windowClass.isCompact
                    ? null
                    : Icons.open_in_new_rounded,
                dense: true,
                tone: ActionTone.primary,
                onTap: busy ? null : onOpen,
              ),
              const SizedBox(width: 6),
              TermAction('接入 AI', dense: true, onTap: onAttach),
            ],
          ),
          if (note != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                note!.text,
                style: context.text.bodySmall?.copyWith(
                  color: note!.error ? c.critical : c.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// AI 能读到的界面结构。只读；密码框的值由核心省略，这里只说明它存在。
class _AttachDialog extends StatefulWidget {
  const _AttachDialog({
    required this.nodeId,
    required this.operations,
    required this.app,
  });

  final String nodeId;
  final AppOperations operations;
  final AppEntry app;

  @override
  State<_AttachDialog> createState() => _AttachDialogState();
}

class _AttachDialogState extends State<_AttachDialog> {
  // Read once. Rebuilding the dialog (theme, media query) must not touch the
  // accessibility API again.
  late final Future<UiTree> _tree = widget.operations.uiTree(
    widget.nodeId,
    widget.app.bundleId,
  );

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return AlertDialog(
      title: Text('AI 接入：${widget.app.name}'),
      content: SizedBox(
        width: 520,
        height: 420,
        child: FutureBuilder<UiTree>(
          future: _tree,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              final error = snapshot.error;
              return Text(
                error is AppError ? error.message : '读取界面结构失败：$error',
                style: context.text.bodyMedium?.copyWith(color: c.critical),
              );
            }
            final tree = snapshot.data;
            if (tree == null) {
              return Text('正在读取界面结构…', style: context.text.bodySmall);
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'AI 通过 app_ui_tree 读到的就是下面这份结构；它可以用 app_ui_act 按下按钮或填写文本，'
                  '每次操作都需要本机 owner 批准。',
                  style: context.text.bodySmall,
                ),
                if (tree.window != null) ...[
                  const VGap(8),
                  Text('窗口：${tree.window}', style: context.text.bodySmall),
                ],
                if (tree.truncated) ...[
                  const VGap(4),
                  Text(
                    '界面较大，结构已截断，只显示前面的部分。',
                    style: context.text.bodySmall?.copyWith(color: c.warning),
                  ),
                ],
                const VGap(10),
                Expanded(
                  child: tree.elements.isEmpty
                      ? Text('这个窗口没有可读的元素', style: context.text.bodySmall)
                      : ListView(
                          children: [
                            for (final element in tree.elements)
                              _ElementRow(element: element),
                          ],
                        ),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _ElementRow extends StatelessWidget {
  const _ElementRow({required this.element});
  final UiElement element;

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final name = element.name ?? '（无名称）';
    final value = element.secure ? '值已隐藏' : element.value;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Text(
              roleLabel(element.role),
              style: context.text.labelMedium?.copyWith(color: c.textMuted),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: context.text.bodyMedium?.copyWith(
                    color: c.textPrimary,
                  ),
                ),
                if (value != null) Text(value, style: context.text.bodySmall),
              ],
            ),
          ),
          if (element.actions.isNotEmpty)
            Text(
              element.actions.map(actionLabel).join('、'),
              style: monoStyle(context, size: 11, color: c.textMuted),
            ),
        ],
      ),
    );
  }
}

const _roleLabels = {
  'AXWindow': '窗口',
  'AXButton': '按钮',
  'AXTextField': '文本框',
  'AXTextArea': '多行文本',
  'AXSecureTextField': '密码框',
  'AXSearchField': '搜索框',
  'AXComboBox': '组合框',
  'AXCheckBox': '复选框',
  'AXRadioButton': '单选按钮',
  'AXPopUpButton': '弹出按钮',
  'AXLink': '链接',
  'AXStaticText': '文字',
  'AXImage': '图片',
  'AXGroup': '分组',
  'AXScrollArea': '滚动区域',
  'AXMenuItem': '菜单项',
  'AXRow': '行',
  'AXTable': '表格',
  'AXToolbar': '工具栏',
  'AXTabGroup': '标签页组',
  'AXSlider': '滑块',
};

/// 角色的中文名；没有对应的译名时保留去掉 AX 前缀的原文。
String roleLabel(String role) =>
    _roleLabels[role] ?? role.replaceFirst('AX', '');

const _actionLabels = {
  'AXPress': '按下',
  'AXConfirm': '确认',
  'AXShowMenu': '显示菜单',
  'AXOpen': '打开',
  'AXRaise': '前置',
  'AXIncrement': '增加',
  'AXDecrement': '减少',
};

String actionLabel(String action) => _actionLabels[action] ?? action;

/// What the user has to do before the accessibility tree can be read. The steps are
/// different on each system, so the text follows the platform the theme is built for.
String accessibilityHint(TargetPlatform platform) => switch (platform) {
  TargetPlatform.macOS =>
    '请在 系统设置 › 隐私与安全性 › 辅助功能 中允许运行 CET 核心的程序（cetd 或 CET 应用）。',
  TargetPlatform.linux => '请在桌面的无障碍设置里开启无障碍支持（AT-SPI），并确认目标应用支持它。',
  TargetPlatform.windows =>
    'Windows 通过 UI Automation 读取界面，CET 与目标应用需要在同一个桌面会话中运行。',
  _ => '当前系统暂不支持读取应用界面。',
};
