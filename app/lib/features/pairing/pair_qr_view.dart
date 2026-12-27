import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../design/tokens.dart';

class PairSteps extends StatelessWidget {
  const PairSteps({super.key, required this.step, required this.labels});
  final int step;
  final List<String> labels;

  @override
  Widget build(BuildContext context) {
    final palette = context.cet;
    final diameter = math.max(22.0, MediaQuery.textScalerOf(context).scale(17));
    Widget connector(int next) => Expanded(
      child: next == 0 || next == labels.length
          ? const SizedBox.shrink()
          : Divider(color: next <= step ? palette.brand : palette.borderStrong),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (index, label) in labels.indexed)
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      connector(index),
                      Container(
                        alignment: Alignment.center,
                        height: diameter,
                        width: diameter,
                        margin: const EdgeInsets.symmetric(horizontal: 5),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: index < step
                              ? palette.good.withValues(alpha: 0.12)
                              : index == step
                              ? palette.brand
                              : palette.surfaceSunken,
                        ),
                        child: index < step
                            ? Icon(
                                Icons.check_rounded,
                                size: 14,
                                color: palette.good,
                              )
                            : Text(
                                '${index + 1}',
                                style: context.text.labelMedium?.copyWith(
                                  color: index == step
                                      ? palette.onBrand
                                      : palette.textMuted,
                                ),
                              ),
                      ),
                      connector(index + 1),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: context.text.labelSmall?.copyWith(
                      color: index == step
                          ? palette.brand
                          : palette.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class PairQrImage extends StatelessWidget {
  const PairQrImage(this.data, {required this.label, super.key});

  final String data;
  final String label;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(context.metrics.radiusMd),
        child: QrImageView(
          data: data,
          size: 284,
          padding: const EdgeInsets.all(28),
          backgroundColor: Colors.white,
          semanticsLabel: label,
          errorStateBuilder: (_, _) => const Text('二维码无法显示，请使用短码'),
        ),
      ),
    ),
  );
}

Future<T?> scanPairQr<T>(
  BuildContext context,
  String title,
  T Function(String) parse,
) {
  return Navigator.of(context).push<T>(
    MaterialPageRoute(
      builder: (_) => _ScanPage<T>(title: title, parse: parse),
      fullscreenDialog: true,
    ),
  );
}

class _ScanPage<T> extends StatefulWidget {
  const _ScanPage({required this.title, required this.parse});
  final String title;
  final T Function(String) parse;

  @override
  State<_ScanPage<T>> createState() => _ScanPageState<T>();
}

class _ScanPageState<T> extends State<_ScanPage<T>> {
  bool _finished = false;
  String? _error;

  void _detect(BarcodeCapture capture) {
    if (_finished || !mounted || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null || barcode.format != BarcodeFormat.qrCode) continue;
      try {
        final result = widget.parse(raw);
        _finished = true;
        Navigator.pop(context, result);
        return;
      } on FormatException catch (error) {
        final message = error.source == null ? error.message : '二维码内容无效';
        if (_error != message) setState(() => _error = message);
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.title, style: context.text.titleLarge),
      centerTitle: true,
    ),
    body: SafeArea(
      child: Column(
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                MobileScanner(
                  onDetect: _detect,
                  errorBuilder: (_, error) => Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        error.errorCode ==
                                MobileScannerErrorCode.permissionDenied
                            ? '相机未获授权。请在系统设置中允许 CET 使用相机，或返回手动配对。'
                            : '无法打开相机。请检查相机是否被占用，或返回手动配对。',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                ),
                const IgnorePointer(child: CustomPaint(painter: _Viewfinder())),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              _error ?? '将对方屏幕上的二维码放进画面',
              textAlign: TextAlign.center,
              style: context.text.bodyLarge?.copyWith(
                color: _error == null
                    ? context.cet.textPrimary
                    : context.cet.critical,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _Viewfinder extends CustomPainter {
  const _Viewfinder();

  @override
  void paint(Canvas canvas, Size size) {
    final edge = math.min(400.0, size.shortestSide * 0.78);
    final window = Rect.fromCenter(
      center: size.center(Offset.zero),
      width: edge,
      height: edge,
    );
    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(Offset.zero & size)
        ..addRRect(RRect.fromRectAndRadius(window, const Radius.circular(18))),
      Paint()..color = Colors.black26,
    );
    final mark = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    canvas.save();
    canvas.translate(window.center.dx, window.center.dy);
    for (var turn = 0; turn < 4; turn++) {
      final start = -edge / 2;
      canvas.drawPath(
        Path()
          ..moveTo(start, start + 30)
          ..lineTo(start, start + 18)
          ..quadraticBezierTo(start, start, start + 18, start)
          ..lineTo(start + 30, start),
        mark,
      );
      canvas.rotate(math.pi / 2);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Viewfinder old) => false;
}
