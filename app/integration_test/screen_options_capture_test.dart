import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:integration_test/integration_test.dart';

import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/design/theme.dart';

import 'package:cet_app/features/session/live_remote_view.dart';

late String previewBytes;
late int previewWidth, previewHeight;

class _ControlCore implements LiveOperations {
  final bool canControl = true;
  bool inputEnabled = false;
  bool closed = false;
  final received = <Map<String, Object?>>[];

  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('tenant');

  @override
  Capabilities capabilitiesFor(String nodeId) => Capabilities(
    screenCapture: true,
    inputInjection: canControl,
    isolationTiers: const [],
    gpu: false,
    remoteDesktop: true,
  );

  @override
  List<CoreConnection> get connections => const [];

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async {
    switch (command['type']) {
      case 'remote_view_open':
        return const CmdResult(
          ok: true,
          data: {'session_id': 'view-1', 'driver': 'test-driver'},
        );
      case 'remote_input_enable':
        return const CmdResult(
          ok: true,
          data: {'status': 'pending_approval', 'approval_id': 'approval-input'},
        );
      case 'remote_input':
        final request = command['request'] as Map;
        expect(request['session_id'], 'view-1');
        received.addAll(
          (request['events'] as List).cast<Map<String, Object?>>(),
        );
        return const CmdResult(ok: true, data: {'delivered': 1});
      case 'remote_view_close':
        closed = true;
        return const CmdResult(ok: true, data: {'closed': true});
    }
    return CmdResult.error('unexpected', 'unexpected command');
  }

  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    if (query['type'] == 'remote_view_list') {
      return CmdResult(
        ok: true,
        data: {
          'sessions': [
            if (!closed)
              {
                'session_id': 'view-1',
                'sequence': 0,
                'driver': 'test-driver',
                'input_enabled': inputEnabled,
              },
          ],
        },
      );
    }
    return CmdResult(
      ok: true,
      data: {
        'session_id': 'view-1',
        'sequence': 1,
        'width': previewWidth,
        'height': previewHeight,
        'driver': 'test-driver',
        'mime_type': 'image/png',
        'image_base64': previewBytes,
      },
    );
  }
}

class _Screens extends _ControlCore {
  Map? last;
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    if (query['type'] != 'remote_view_frame') return super.query(query);
    last = query['request'] as Map;
    final reply = await super.query(query);
    return CmdResult(
      ok: true,
      data: {
        ...(reply.data as Map),
        'additional_displays': [45],
        'display_id': last!['display_id'],
      },
    );
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('屏幕与画质 · 模拟副屏与切换', (tester) async {
    const input = String.fromEnvironment('SAMPLE_SCREEN');
    if (input.isEmpty) {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawColor(const Color(0xff204269), BlendMode.src);
      final sample = await recorder.endRecording().toImage(1024, 640);
      previewBytes = base64Encode(
        (await sample.toByteData(format: ui.ImageByteFormat.png))!.buffer
            .asUint8List(),
      );
      previewWidth = sample.width;
      previewHeight = sample.height;
      sample.dispose();
    } else {
      final bytes = await File(input).readAsBytes();
      final sample = await decodeImageFromList(bytes);
      previewWidth = sample.width;
      previewHeight = sample.height;
      previewBytes = base64Encode(bytes);
      sample.dispose();
    }
    final frame = GlobalKey();
    final core = _Screens();
    await tester.pumpWidget(
      RepaintBoundary(
        key: frame,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: LiveRemoteView(nodeId: 'a', operations: core),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-quality')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('副屏 1'));
    await tester.pumpAndSettle();
    final boundary =
        frame.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final img = await boundary.toImage(pixelRatio: 1.1);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    const out = String.fromEnvironment('FRAME_FILE');
    if (out.isNotEmpty) {
      await File(out).writeAsBytes(bytes!.buffer.asUint8List());
    }
    img.dispose();
    await tester.tap(find.text('应用设置'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('remote-input-request')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
