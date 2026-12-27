import 'package:flutter/material.dart';

import '../../core/live_operations.dart';
import '../../data/models.dart';
import '../../design/tokens.dart';

Future<void> showPermissionEditor(
  BuildContext context,
  Grant grant,
  LiveOperations live,
) => showDialog<void>(
  context: context,
  builder: (_) => PermissionEditor(grant: grant, live: live),
);

class PermissionEditor extends StatefulWidget {
  const PermissionEditor({super.key, required this.grant, required this.live});
  final Grant grant;
  final LiveOperations live;
  @override
  State<PermissionEditor> createState() => _PermissionEditorState();
}

class _PermissionEditorState extends State<PermissionEditor> {
  static const options = [
    ('write', '文件写入', '上传、创建、重命名与删除', Icons.drive_folder_upload_outlined),
    ('jobs', '计算任务', '按舱内隔离等级执行任务', Icons.memory_rounded),
    ('terminal', '终端', '逐次审批后打开命令行', Icons.terminal_rounded),
    ('screen', '查看屏幕', '逐次审批后查看画面与声音', Icons.desktop_windows_outlined),
    ('input', '键鼠输入', '已获准查看屏幕后还需单独审批', Icons.mouse_outlined),
    ('apps', '应用操作', '启动应用或操作界面，每次需审批', Icons.apps_rounded),
  ];
  late final current = {...widget.grant.tenant.permissions!};
  bool saving = false;
  String? error;

  Future<void> save() async {
    final g = widget.grant;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final r = await widget.live.execute({
        'type': 'set_tenant_permissions',
        '_node_id': g.node.id,
        'pod_id': g.pod.id,
        'grant_id': g.tenant.tokenFingerprint,
        'permissions': current,
        'expected': g.tenant.permissions,
      });
      if (!mounted) return;
      if (r.ok) {
        Navigator.pop(context);
        return;
      }
      error = (r.errorMessage ?? '').contains('permissions changed')
          ? '权限已由其他窗口修改，请关闭后重新打开。'
          : '未保存，请检查节点连接、凭据有效期和宿主版本。';
    } catch (_) {
      error = '连接已中断，请刷新后核对当前权限。';
    }
    if (mounted) setState(() => saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    final g = widget.grant;
    final changed = options.any(
      (o) => current[o.$1] != g.tenant.permissions![o.$1],
    );
    final count = current.values.where((v) => v).length;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
      backgroundColor: c.surfaceRaised,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 550),
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    backgroundColor: c.brandSoft,
                    foregroundColor: c.brand,
                    child: const Icon(Icons.admin_panel_settings_outlined),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          g.tenant.name,
                          style: context.text.titleLarge,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          '${g.node.name}  /  ${g.pod.name}',
                          style: context.text.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: saving ? null : () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          gradient: LinearGradient(
                            colors: [c.brandSoft, c.surfaceSunken],
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    count == 0 ? '只读访问' : '已开放 $count 项操作',
                                    style: context.text.titleMedium,
                                  ),
                                ),
                                TextButton.icon(
                                  onPressed: saving || count == 0
                                      ? null
                                      : () => setState(
                                          () => current.updateAll(
                                            (k, v) => false,
                                          ),
                                        ),
                                  icon: const Icon(
                                    Icons.lock_outline_rounded,
                                    size: 16,
                                  ),
                                  label: const Text('设为只读'),
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                for (final o in options)
                                  Expanded(
                                    child: Container(
                                      height: 4,
                                      margin: const EdgeInsets.only(right: 3),
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(4),
                                        color: current[o.$1] == true
                                            ? c.brand
                                            : c.borderStrong,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Text(
                              g.tenant.capsule
                                  ? '分享舱只允许文件和计算操作。'
                                  : '保留当前 Pod 的读取权限。收紧授权会中止相关任务、传输和会话。',
                              style: context.text.bodySmall?.copyWith(
                                color: c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final (key, name, hint, icon) in options)
                        if (!g.tenant.capsule ||
                            key == 'write' ||
                            key == 'jobs')
                          SwitchListTile.adaptive(
                            key: ValueKey('permission-$key'),
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 2,
                            ),
                            secondary: Icon(
                              icon,
                              color: current[key] == true
                                  ? c.brand
                                  : c.textMuted,
                              size: 21,
                            ),
                            title: Text(name, style: context.text.titleSmall),
                            subtitle: Text(hint, style: context.text.bodySmall),
                            value: current[key] == true,
                            onChanged:
                                saving ||
                                    (key == 'input' &&
                                        current['screen'] != true)
                                ? null
                                : (v) => setState(() {
                                    current[key] = v;
                                    if (key == 'screen' && !v) {
                                      current['input'] = false;
                                    }
                                  }),
                          ),
                      if (error != null)
                        Text(error!, style: TextStyle(color: c.critical)),
                    ],
                  ),
                ),
              ),
              const Divider(),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      g.tenant.tokenFingerprint!,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodySmall,
                    ),
                  ),
                  FilledButton.icon(
                    onPressed: saving || !changed ? null : save,
                    icon: const Icon(Icons.check_rounded, size: 18),
                    label: Text(saving ? '保存中…' : '保存权限'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
