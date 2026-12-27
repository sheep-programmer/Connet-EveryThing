import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../design/theme.dart';
import '../../design/motion.dart';
import '../../design/widgets/status.dart';
import '../../design/tokens.dart';
import '../../design/widgets/section.dart';
import '../../design/widgets/term.dart';
import 'pair_invite_dialog.dart';
import 'join_with_code_dialog.dart';

Future<void> showAddDeviceDialog(BuildContext context) {
  if (context.repo.coreInfo.isLive) {
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS)) {
      return showJoinWithCodeDialog(context, scanFirst: true);
    }
    return showPairInviteDialog(context);
  }
  return showDialog<void>(context: context, builder: (_) => const _AddDevice());
}

enum _Step { show, compare, done, mismatch }

class _AddDevice extends StatefulWidget {
  const _AddDevice();

  @override
  State<_AddDevice> createState() => _AddDeviceState();
}

class _AddDeviceState extends State<_AddDevice> {
  _Step _step = _Step.show;

  static const _glyphs = <IconData>[
    Icons.rocket_launch_rounded,
    Icons.local_florist_rounded,
    Icons.anchor_rounded,
    Icons.diamond_rounded,
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          // 手机上对话框两侧本来就被系统留了 40 的边距，再套 28 的内边距，
          // 内容区只剩 250 宽，四格 SAS 图案放不下。
          padding: EdgeInsets.all(context.windowClass.isCompact ? 20 : 28),
          child: AnimatedSwitcher(
            duration: CetMotion.of(context, CetMotion.base),
            child: switch (_step) {
              _Step.show => _show(context, c),
              _Step.compare => _compare(context, c),
              _Step.done => _done(context, c),
              _Step.mismatch => _mismatch(context, c),
            },
          ),
        ),
      ),
    );
  }

  Widget _show(BuildContext context, CetPalette c) {
    return Column(
      key: const ValueKey('show'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Tag('配对演示', icon: Icons.qr_code_2_rounded, color: c.warning),
        const SizedBox(height: 12),
        Text('添加设备', style: context.text.headlineMedium),
        const SizedBox(height: 6),
        Text(
          '用下方按钮模拟扫码，然后核对两台设备上的图案。',
          textAlign: TextAlign.center,
          style: context.text.bodyMedium,
        ),
        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(context.metrics.radiusMd),
            border: Border.all(color: c.borderSubtle),
          ),
          child: SizedBox(
            width: 188,
            height: 188,
            child: CustomPaint(painter: _QrPainter(seed: 42)),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          '示意二维码',
          style: context.text.bodySmall?.copyWith(color: c.textMuted),
        ),
        const SizedBox(height: 16),
        Text('示例短码', style: context.text.bodySmall),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
          decoration: BoxDecoration(
            color: c.surfaceSunken,
            borderRadius: BorderRadius.circular(12),
          ),
          child: SelectableText(
            'DEMO-0123',
            style: monoStyle(context, size: 18, color: c.brand),
          ),
        ),
        const SizedBox(height: 6),
        Text('演示短码无法用于真实配对', style: context.text.bodySmall),
        const SizedBox(height: 20),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            TermAction('取消', onTap: () => Navigator.pop(context)),
            TermAction(
              '模拟：对方已扫码',
              tone: ActionTone.primary,
              onTap: () => setState(() => _step = _Step.compare),
            ),
          ],
        ),
      ],
    );
  }

  Widget _compare(BuildContext context, CetPalette c) {
    return Column(
      key: const ValueKey('compare'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Tag('配对核验', icon: Icons.verified_user_outlined, color: c.brand),
        const SizedBox(height: 6),
        Text(
          '确认两台设备上的图案一致',
          style: context.text.headlineMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 6),
        Text(
          '这一步用来防止中间人。请对着另一台设备上显示的图案逐个核对。',
          textAlign: TextAlign.center,
          style: context.text.bodyMedium,
        ),
        const SizedBox(height: 20),
        // 四格图案在手机上按可用宽度均分，桌面仍然是 68 的方块。
        // 写死尺寸的话，390 宽的屏幕上第四格会被裁掉一半。
        LayoutBuilder(
          builder: (context, constraints) {
            final gap = 6.0;
            final size = math.min(
              68.0,
              (constraints.maxWidth - gap * (_glyphs.length - 1)) /
                  _glyphs.length,
            );
            return Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var i = 0; i < _glyphs.length; i++) ...[
                  if (i > 0) SizedBox(width: gap),
                  Container(
                    width: size,
                    height: size,
                    decoration: BoxDecoration(
                      color: c.brandSoft,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.brand.withValues(alpha: 0.5)),
                    ),
                    child: Icon(_glyphs[i], size: size / 2, color: c.series[i]),
                  ),
                ],
              ],
            );
          },
        ),
        const SizedBox(height: 8),
        Text('火箭 · 花 · 锚 · 钻石', style: context.text.bodySmall),
        const SizedBox(height: 24),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            TermAction(
              '不一致',
              tone: ActionTone.danger,
              onTap: () => setState(() => _step = _Step.mismatch),
            ),
            TermAction(
              '一致，加入网格',
              tone: ActionTone.primary,
              onTap: () => setState(() => _step = _Step.done),
            ),
          ],
        ),
      ],
    );
  }

  Widget _done(BuildContext context, CetPalette c) {
    return Column(
      key: const ValueKey('done'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.check_circle_rounded, size: 58, color: c.good),
        const SizedBox(height: 10),
        Text('已加入网格', style: context.text.headlineMedium),
        const SizedBox(height: 6),
        Text(
          '配对演示已完成。连接真实核心后可添加自己的设备。',
          textAlign: TextAlign.center,
          style: context.text.bodyMedium,
        ),
        const SizedBox(height: 20),
        const KeyValueRow('角色', '算力贡献机'),
        const KeyValueRow('首次权限', '仅监控（可稍后调整）'),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerRight,
          child: TermAction(
            '完成',
            tone: ActionTone.primary,
            onTap: () => Navigator.pop(context),
          ),
        ),
      ],
    );
  }

  Widget _mismatch(BuildContext context, CetPalette c) {
    return Column(
      key: const ValueKey('mismatch'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.cancel_outlined, size: 54, color: c.critical),
        const SizedBox(height: 10),
        Text('配对已中止', style: context.text.headlineMedium),
        const SizedBox(height: 6),
        Text(
          '图案不一致，可能有人在中间截获了这次配对。短码已作废，什么都没有被授权。',
          textAlign: TextAlign.center,
          style: context.text.bodyMedium,
        ),
        const SizedBox(height: 20),
        Align(
          alignment: Alignment.centerRight,
          child: TermAction('关闭', onTap: () => Navigator.pop(context)),
        ),
      ],
    );
  }
}

/// 示意用的伪二维码（真实二维码由 cet-pair 生成）。
class _QrPainter extends CustomPainter {
  _QrPainter({required this.seed});
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    const n = 29;
    final cell = size.width / n;
    final rng = math.Random(seed);
    final paint = Paint()..color = const Color(0xFF0B0B0B);

    bool inFinder(int x, int y) =>
        (x < 8 && y < 8) || (x >= n - 8 && y < 8) || (x < 8 && y >= n - 8);

    for (var y = 0; y < n; y++) {
      for (var x = 0; x < n; x++) {
        if (inFinder(x, y)) continue;
        if (rng.nextDouble() < 0.48) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(x * cell, y * cell, cell * 0.92, cell * 0.92),
              Radius.circular(cell * 0.2),
            ),
            paint,
          );
        }
      }
    }
    void finder(int ox, int oy) {
      final r = Rect.fromLTWH(ox * cell, oy * cell, cell * 7, cell * 7);
      canvas.drawRRect(
        RRect.fromRectAndRadius(r, Radius.circular(cell)),
        paint,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(r.deflate(cell), Radius.circular(cell * 0.6)),
        Paint()..color = Colors.white,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          r.deflate(cell * 2),
          Radius.circular(cell * 0.4),
        ),
        paint,
      );
    }

    finder(0, 0);
    finder(n - 7, 0);
    finder(0, n - 7);
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.seed != seed;
}
