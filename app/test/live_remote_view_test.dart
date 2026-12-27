import 'package:cet_app/features/session/stream_quality.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/core/cet_core.dart';
import 'package:cet_app/core/live_operations.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/session/live_remote_view.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2Z3sAAAAASUVORK5CYII=';

class _DisplayCore implements LiveOperations {
  final sessions = <String>[];
  bool closed = false;
  int audioQueries = 0;

  @override
  CoreAccess accessFor(String nodeId) => const CoreAccess('owner');

  @override
  Capabilities capabilitiesFor(String nodeId) => const Capabilities(
    screenCapture: true,
    inputInjection: false,
    isolationTiers: [],
    gpu: false,
    remoteDesktop: true,
  );

  @override
  List<CoreConnection> get connections => const [];

  @override
  Future<CmdResult> execute(Map<String, Object?> command) async {
    if (command['type'] == 'remote_view_open') {
      return const CmdResult(
        ok: true,
        data: {'status': 'pending_approval', 'approval_id': 'approval-view'},
      );
    }
    if (command['type'] == 'remote_view_close') {
      closed = true;
      sessions.clear();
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
            for (final session in sessions)
              {'session_id': session, 'sequence': 0, 'driver': 'test-driver'},
          ],
        },
      );
    }
    if (query['type'] == 'remote_view_frame') {
      return const CmdResult(
        ok: true,
        data: {
          'session_id': 'view-1',
          'sequence': 1,
          'width': 1,
          'height': 1,
          'driver': 'test-driver',
          'mime_type': 'image/png',
          'image_base64': _png,
        },
      );
    }
    if (query['type'] == 'remote_view_audio') {
      audioQueries++;
      // 1 秒 8 kHz 单声道、两个采样值：足够验证 WAV 包装与状态行。
      return CmdResult(
        ok: true,
        data: {
          'session_id': 'view-1',
          'sample_rate': 8000,
          'channels': 1,
          'seconds': 1,
          'frames': 2,
          'peak': 1234,
          'driver': 'test-driver',
          'mime_type': 'audio/pcm;bits=16;endian=little',
          'pcm_base64': base64Encode([0x01, 0x02, 0x03, 0x04]),
        },
      );
    }
    return CmdResult.error('unexpected', 'unexpected query');
  }
}

class _ControlCore implements LiveOperations {
  _ControlCore({this.canControl = true});
  final bool canControl;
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
    return const CmdResult(
      ok: true,
      data: {
        'session_id': 'view-1',
        'sequence': 1,
        'width': 1,
        'height': 1,
        'driver': 'test-driver',
        'mime_type': 'image/png',
        'image_base64': _png,
      },
    );
  }
}

class _LargeFrameCore extends _ControlCore {
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    if (query['type'] == 'remote_view_frame') {
      final result = await super.query(query);
      final data = Map<String, Object?>.from(result.data as Map);
      data['image_base64'] = base64Encode([
        ...base64Decode(_png),
        ...List<int>.filled(70 * 1024, 0),
      ]);
      return CmdResult(ok: true, data: data);
    }
    return super.query(query);
  }
}

class _DelayedCore extends _ControlCore {
  final frame = Completer<CmdResult>();
  bool throwOpen = false;
  @override
  Future<CmdResult> execute(Map<String, Object?> command) {
    if (throwOpen && command['type'] == 'remote_view_open') {
      throw StateError('连接已中断');
    }
    return super.execute(command);
  }

  @override
  Future<CmdResult> query(Map<String, Object?> query) {
    if (query['type'] == 'remote_view_frame') return frame.future;
    return super.query(query);
  }
}

class _ConcurrentCore extends _DisplayCore {
  bool ownApproved = false;
  bool otherVisible = false;
  @override
  Future<CmdResult> query(Map<String, Object?> query) async {
    if (query['type'] == 'remote_view_list') {
      return CmdResult(
        ok: true,
        data: {
          'sessions': [
            if (otherVisible)
              {'session_id': 'someone-else', 'approval_id': 'another-approval'},
            if (ownApproved)
              {'session_id': 'view-1', 'approval_id': 'approval-view'},
          ],
          'pending_approvals': [if (!ownApproved) 'approval-view'],
        },
      );
    }
    return super.query(query);
  }
}

class _PendingOpenCore extends _ControlCore {
  final opening = Completer<CmdResult>();
  @override
  Future<CmdResult> execute(Map<String, Object?> command) {
    if (command['type'] == 'remote_view_open') return opening.future;
    return super.execute(command);
  }
}

class _RaceCore extends _ControlCore {
  Completer<CmdResult>? firstList, openWait, inputWait, frameWait, sendWait;
  int lists = 0, frames = 0;
  bool closeFails = false;
  final closedNodes = <Object?>[];
  Completer<CmdResult>? closeWait;
  bool holdLists = false;
  final delayedLists = <Completer<CmdResult>>[];
  @override
  Future<CmdResult> execute(Map<String, Object?> command) {
    if (command['type'] == 'remote_view_open' && openWait != null) {
      return openWait!.future;
    }
    if (command['type'] == 'remote_input_enable' && inputWait != null) {
      return inputWait!.future;
    }
    if (command['type'] == 'remote_input' && sendWait != null) {
      return sendWait!.future;
    }
    if (command['type'] == 'remote_view_close') {
      closedNodes.add(command['_node_id']);
      if (closeWait != null) return closeWait!.future;
      if (closeFails) {
        return Future.value(CmdResult.error('transport', '关闭连接超时'));
      }
    }
    return super.execute(command);
  }

  @override
  Future<CmdResult> query(Map<String, Object?> query) {
    if (query['type'] == 'remote_view_list' && holdLists) {
      final pending = Completer<CmdResult>();
      delayedLists.add(pending);
      return pending.future;
    }
    if (query['type'] == 'remote_view_list' &&
        ++lists == 1 &&
        firstList != null) {
      return firstList!.future;
    }
    if (query['type'] == 'remote_view_frame') {
      frames++;
      if (frameWait != null) return frameWait!.future;
    }
    return super.query(query);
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
  test('慢帧降档、连续快速恢复、失败退避和手动覆盖', () {
    final p = FramePacing();
    expect(p.budget, 700000);
    p.record(1300, 100);
    expect(p.budget, 260000);
    p.missed();
    p.missed();
    expect(p.ticks, 10);
    for (var i = 0; i < 20; i++) {
      p.record(110, 300);
    }
    expect(p.ticks, 2);
    expect(p.budget, 1100000);
    p.profile = FrameProfile.economy;
    expect(p.budget, 260000);
    expect(p.received, 6100);
  });
  testWidgets('仅查看副屏时不提供键鼠控制，切回主屏后可再次申请', (tester) async {
    final core = _Screens();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    await tester.pump();
    Future<void> set(String target) async {
      await tester.tap(find.byKey(const ValueKey('remote-quality')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('节省流量'));
      await tester.tap(find.text(target));
      await tester.tap(find.text('应用设置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1300));
      await tester.pump();
    }

    await set('副屏 1');
    expect(core.last!['display_id'], 45);
    expect(core.last!['max_bytes'], 260000);
    expect(find.byKey(const ValueKey('remote-input-request')), findsNothing);
    await set('主屏');
    expect(core.last!.containsKey('display_id'), isFalse);
    expect(find.byKey(const ValueKey('remote-input-request')), findsOneWidget);
  });

  testWidgets('初始列表未返回时发起查看不会锁死后续授权轮询', (tester) async {
    final core = _RaceCore()
      ..firstList = Completer<CmdResult>()
      ..openWait = Completer<CmdResult>();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    core.openWait!.complete(
      const CmdResult(ok: true, data: {'approval_id': 'pending'}),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(core.lists, greaterThan(1));
    core.firstList!.complete(const CmdResult(ok: true, data: {'sessions': []}));
    await tester.pump();
  });

  testWidgets('查看请求进行中不能恢复接入另一个会话', (tester) async {
    final core = _RaceCore()..openWait = Completer<CmdResult>();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    final restore = find.byWidgetPredicate(
      (w) => w is TermAction && w.label == '接入',
    );
    expect(tester.widget<TermAction>(restore).onTap, isNull);
    core.openWait!.complete(CmdResult.error('transport', 'network failed'));
    await tester.pump();
  });
  testWidgets('退出期间才创建的远端会话也会回收', (tester) async {
    final core = _PendingOpenCore();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    core.opening.complete(
      const CmdResult(ok: true, data: {'session_id': 'view-1'}),
    );
    await tester.pump();
    expect(core.closed, isTrue);
    expect(tester.takeException(), isNull);
  });
  testWidgets('并发审批只接入自己请求对应的画面', (tester) async {
    final core = _ConcurrentCore();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    core.otherVisible = true;
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('审批 ID：approval-view'), findsOneWidget);
    core.ownApproved = true;
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-view-frame')), findsOneWidget);
  });
  testWidgets('请求异常会恢复重试按钮并显示原因', (tester) async {
    final core = _DelayedCore()..throwOpen = true;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('连接已中断'), findsOneWidget);
    expect(
      tester
          .widget<TermAction>(find.byKey(const ValueKey('remote-view-open')))
          .onTap,
      isNotNull,
    );
  });

  testWidgets('切换设备会关闭旧会话并忽略迟到帧', (tester) async {
    final core = _DelayedCore();
    Widget screen(String id) => MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: LiveRemoteView(nodeId: id, operations: core),
      ),
    );
    await tester.pumpWidget(screen('a'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpWidget(screen('b'));
    await tester.pump();
    core.frame.complete(
      const CmdResult(
        ok: true,
        data: {
          'session_id': 'view-1',
          'width': 1,
          'height': 1,
          'sequence': 1,
          'image_base64': _png,
        },
      ),
    );
    await tester.pump();
    expect(core.closed, isTrue);
    expect(find.byKey(const ValueKey('remote-view-open')), findsOneWidget);
    expect(find.byKey(const ValueKey('remote-view-frame')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('360宽的真实远程工具条不溢出且支持暂停恢复', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final core = _ControlCore();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('暂停画面'));
    await tester.pump();
    expect(find.byTooltip('恢复画面'), findsOneWidget);
  });

  testWidgets('远程画面完成审批发现、帧显示和关闭', (tester) async {
    final operations = _DisplayCore();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'node-a', operations: operations),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    expect(find.textContaining('审批 ID：approval-view'), findsOneWidget);

    operations.sessions.add('view-1');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-view-frame')), findsOneWidget);

    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is TermAction && widget.label == '关闭画面',
      ),
    );
    await tester.pump();
    expect(operations.closed, isTrue);
    expect(find.byKey(const ValueKey('remote-view-open')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('远端声音直接播放，停止后丢弃迟到音频', (tester) async {
    const media = MethodChannel('dev.cet.cet_app/remote_media');
    final playback = Completer<void>();
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(media, (
      call,
    ) async {
      calls.add(call.method);
      if (call.method == 'playPcm') await playback.future;
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        media,
        null,
      ),
    );
    final operations = _DisplayCore();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'node-a', operations: operations),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    operations.sessions.add('view-1');
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('remote-view-audio')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final note = find.byKey(const ValueKey('remote-view-audio-note'));
    expect(note, findsOneWidget);
    final text = (tester.widget<Text>(note)).data ?? '';
    expect(text, contains('正在播放'));
    expect(text, contains('1027'));
    expect(calls, contains('playPcm'));
    expect(
      operations.audioQueries,
      2,
      reason: 'playback overlaps one bounded lookahead capture',
    );
    await tester.tap(find.byKey(const ValueKey('remote-view-audio')));
    await tester.pump();
    playback.complete();
    await tester.pump();
    expect(calls.where((m) => m == 'playPcm').length, 1);
    expect(calls, contains('stopAudio'));
    expect(find.textContaining('声音已停止'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Future<void> openView(WidgetTester tester, _ControlCore core) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        // 桌面端走绝对指针映射：手指/鼠标点哪里就是哪里。
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.macOS),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'node-a', operations: core),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
  }

  // 手机（Android 主题、窄屏）进入控制后默认是触控板模式。
  Future<void> openPhone(
    WidgetTester tester,
    _ControlCore core, {
    EdgeInsets viewInsets = EdgeInsets.zero,
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark, platform: TargetPlatform.android),
        home: MediaQuery(
          data: MediaQueryData.fromView(tester.view)
              .copyWith(viewInsets: viewInsets),
          child: Scaffold(
            body: LiveRemoteView(nodeId: 'node-a', operations: core),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-view-open')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    core.inputEnabled = true;
    await tester.tap(find.byKey(const ValueKey('remote-input-request')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-input-start')));
    await tester.pump();
  }

  testWidgets('手机触控板：拖动移指针、轻点左键、双指右键与滚动', (tester) async {
    final core = _ControlCore();
    await openPhone(tester, core);
    expect(find.byKey(const ValueKey('remote-pad-cursor')), findsOneWidget);
    final center = tester
        .getRect(find.byKey(const ValueKey('remote-view-frame')))
        .center;

    // 单指拖动只移动虚拟指针，不产生点击。
    final drag = await tester.startGesture(center);
    await tester.pump();
    await drag.moveBy(const Offset(30, 20));
    await tester.pump();
    await drag.up();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    final moves = core.received
        .where((e) => e['type'] == 'mouse_move')
        .toList();
    expect(moves, isNotEmpty, reason: '拖动应发送指针移动');
    expect((moves.last['x'] as double), greaterThan(0.5));
    expect(
      core.received.where((e) => e['type'] == 'mouse_button'),
      isEmpty,
      reason: '拖动不是点击',
    );

    core.received.clear();
    // 轻点：在虚拟指针处按下并抬起左键。
    final tap = await tester.startGesture(center + const Offset(10, 10));
    await tester.pump();
    await tap.up();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    final buttons = core.received
        .where((e) => e['type'] == 'mouse_button')
        .toList();
    expect(buttons.map((e) => '${e['button']}:${e['pressed']}'), [
      'left:true',
      'left:false',
    ]);

    core.received.clear();
    // 双指轻点：右键。
    final a = await tester.startGesture(center + const Offset(-20, 0));
    final b = await tester.startGesture(center + const Offset(20, 0));
    await tester.pump();
    await a.up();
    await b.up();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    final right = core.received
        .where((e) => e['type'] == 'mouse_button')
        .toList();
    expect(right.map((e) => '${e['button']}:${e['pressed']}'), [
      'right:true',
      'right:false',
    ]);

    core.received.clear();
    // 双指滑动：滚动。
    final s1 = await tester.startGesture(center + const Offset(-20, 0));
    final s2 = await tester.startGesture(center + const Offset(20, 0));
    await tester.pump();
    await s1.moveBy(const Offset(0, -30));
    await s2.moveBy(const Offset(0, -30));
    await tester.pump();
    await s1.up();
    await s2.up();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    expect(
      core.received.where((e) => e['type'] == 'scroll'),
      isNotEmpty,
      reason: '双指滑动应发送滚动',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机可在触控板与直接触控之间切换', (tester) async {
    final core = _ControlCore();
    await openPhone(tester, core);
    expect(find.byKey(const ValueKey('remote-pad-cursor')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('remote-input-mode')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-input-mode')));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-pad-cursor')), findsNothing);
    await tester.ensureVisible(find.byKey(const ValueKey('remote-input-mode')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-input-mode')));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-pad-cursor')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机功能键条：修饰键点亮后带上下一个键', (tester) async {
    final core = _ControlCore();
    await openPhone(tester, core);
    expect(find.byKey(const ValueKey('remote-function-keys')), findsNothing);
    await tester.ensureVisible(
      find.byKey(const ValueKey('remote-function-keys-toggle')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-function-keys-toggle')));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-function-keys')), findsOneWidget);

    core.received.clear();
    await tester.tap(find.text('Ctrl'));
    await tester.pump();
    await tester.tap(find.text('Esc'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    final keys = core.received
        .where((e) => e['type'] == 'key')
        .map((e) => '${e['key']}:${e['pressed']}')
        .toList();
    expect(keys, [
      'Control:true',
      'Escape:true',
      'Escape:false',
      'Control:false',
    ]);

    // 再点一次取消修饰键，单独的功能键不再带修饰。
    core.received.clear();
    await tester.tap(find.text('Ctrl'));
    await tester.pump();
    await tester.tap(find.text('Tab'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
    expect(core.received.map((e) => '${e['key']}:${e['pressed']}'), [
      'Tab:true',
      'Tab:false',
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机工具条可收起再展开', (tester) async {
    final core = _ControlCore();
    await openPhone(tester, core);
    await tester.tap(find.byKey(const ValueKey('remote-toolbar-collapse')));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-toolbar-expand')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('remote-toolbar-expand')));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('remote-toolbar-collapse')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏时控制栏挪到右侧', (tester) async {
    final core = _ControlCore();
    await openPhone(tester, core, size: const Size(844, 390));
    final bar = tester.getRect(
      find.byKey(const ValueKey('remote-live-toolbar')),
    );
    expect(bar.left, greaterThan(844 / 2));
    expect(bar.width, lessThanOrEqualTo(60));
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机工具条保持单行，收起按钮固定在右端', (tester) async {
    final core = _ControlCore();
    await openPhone(tester, core);
    final bar = tester.getRect(
      find.byKey(const ValueKey('remote-live-toolbar')),
    );
    expect(bar.height, lessThan(80));
    final collapse = tester.getRect(
      find.byKey(const ValueKey('remote-toolbar-collapse')),
    );
    expect(collapse.right, lessThanOrEqualTo(bar.right + 0.5));
    expect(collapse.left, greaterThan(bar.center.dx));
    expect(tester.takeException(), isNull);
  });

  testWidgets('取帧未完成时关闭失败，后续画面仍可继续刷新', (tester) async {
    final core = _RaceCore()..closeFails = true;
    await openView(tester, core);
    core.frameWait = Completer<CmdResult>();
    await tester.pump(const Duration(milliseconds: 600));
    final before = core.frames;
    await tester.tap(
      find.byWidgetPredicate((w) => w is TermAction && w.label == '关闭画面'),
    );
    await tester.pump();
    expect(find.textContaining('关闭连接超时'), findsOneWidget);
    core.frameWait!.complete(const CmdResult(ok: true, data: {}));
    core.frameWait = null;
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(core.frames, greaterThan(before));
  });

  testWidgets('关闭前的列表不能清除关闭后新列表的占用或恢复过期会话', (tester) async {
    final core = _RaceCore()..closeWait = Completer<CmdResult>();
    await openView(tester, core);
    core.holdLists = true;
    await tester.tap(
      find.byWidgetPredicate((w) => w is TermAction && w.label == '关闭画面'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    core.closed = true;
    core.closeWait!.complete(const CmdResult(ok: true));
    await tester.pump();
    expect(core.delayedLists, hasLength(2));
    core.delayedLists.first.complete(
      const CmdResult(
        ok: true,
        data: {
          'sessions': [
            {'session_id': 'view-1', 'driver': 'stale'},
          ],
        },
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      core.delayedLists,
      hasLength(2),
      reason: 'old request cannot unlock a newer one',
    );
    expect(
      find.byWidgetPredicate((w) => w is TermAction && w.label == '接入'),
      findsNothing,
    );
    core.delayedLists[1].complete(
      const CmdResult(ok: true, data: {'sessions': []}),
    );
    await tester.pump();
  });

  testWidgets('请求控制期间会话被结束，重新连接入口会恢复', (tester) async {
    final core = _RaceCore()..inputWait = Completer<CmdResult>();
    await openView(tester, core);
    await tester.tap(find.byKey(const ValueKey('remote-input-request')));
    await tester.pump();
    core.closed = true;
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    core.inputWait!.complete(CmdResult.error('closed', '会话已关闭'));
    await tester.pump();
    expect(
      tester
          .widget<TermAction>(find.byKey(const ValueKey('remote-view-open')))
          .onTap,
      isNotNull,
    );
  });

  testWidgets('释放输入期间切换设备，不会把旧关闭请求发到新节点', (tester) async {
    final core = _RaceCore()..inputEnabled = true;
    await openView(tester, core);
    await tester.tap(find.byKey(const ValueKey('remote-input-request')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-input-start')));
    await tester.pump();
    core.sendWait = Completer<CmdResult>();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    await tester.tap(
      find.byWidgetPredicate((w) => w is TermAction && w.label == '关闭画面'),
    );
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: Scaffold(
          body: LiveRemoteView(nodeId: 'b', operations: core),
        ),
      ),
    );
    await tester.pump();
    core.sendWait!.complete(const CmdResult(ok: true));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(core.closedNodes, ['node-a']);
    expect(
      tester
          .widget<TermAction>(find.byKey(const ValueKey('remote-view-open')))
          .onTap,
      isNotNull,
    );
  });

  testWidgets('截图交给系统保存接口，并显示实际保存位置', (tester) async {
    const media = MethodChannel('dev.cet.cet_app/remote_media');
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(media, (
      call,
    ) async {
      calls.add(call);
      return '/Pictures/cet-proof.png';
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        media,
        null,
      ),
    );
    await openView(tester, _ControlCore());
    await tester.tap(find.byTooltip('保存截图'));
    await tester.pump();
    expect(calls.map((c) => c.method), contains('saveScreenshot'));
    expect(find.textContaining('/Pictures/cet-proof.png'), findsOneWidget);
  });

  testWidgets('控制需要单独请求、宿主批准后才能开始，键鼠事件到达宿主', (tester) async {
    final core = _ControlCore();
    await openView(tester, core);
    expect(find.byKey(const ValueKey('remote-view-frame')), findsOneWidget);
    // Watching is not controlling: no start button, no banner, no input yet.
    expect(find.byKey(const ValueKey('remote-input-start')), findsNothing);
    expect(find.byKey(const ValueKey('remote-input-banner')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('remote-input-request')));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-input-waiting')), findsOneWidget);
    expect(find.byKey(const ValueKey('remote-input-start')), findsNothing);

    // The host approves; the next poll picks it up.
    core.inputEnabled = true;
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-input-start')), findsOneWidget);
    expect(core.received, isEmpty);

    await tester.tap(find.byKey(const ValueKey('remote-input-start')));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-input-banner')), findsOneWidget);

    final center = tester.getCenter(
      find.byKey(const ValueKey('remote-view-frame')),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(center);
    await mouse.down(center);
    await mouse.up();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }

    final types = core.received.map((e) => e['type']).toList();
    expect(types, contains('mouse_move'));
    final move = core.received.firstWhere((e) => e['type'] == 'mouse_move');
    expect(move['x'] as double, closeTo(0.5, 0.01));
    expect(move['y'] as double, closeTo(0.5, 0.01));
    final buttons = core.received
        .where((e) => e['type'] == 'mouse_button')
        .toList();
    expect(buttons.map((e) => e['pressed']), [true, false]);
    expect(buttons.every((e) => e['button'] == 'left'), isTrue);
    final keys = core.received.where((e) => e['type'] == 'key').toList();
    expect(keys.map((e) => '${e['key']}:${e['pressed']}'), [
      'a:true',
      'a:false',
    ]);

    // Releasing control stops everything at once.
    await tester.tap(find.byKey(const ValueKey('remote-input-stop')));
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-input-banner')), findsNothing);
    final before = core.received.length;
    await mouse.moveTo(center + const Offset(20, 20));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(core.received.length, before, reason: 'no input after release');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点到画面外的留黑区不会产生输入', (tester) async {
    final core = _ControlCore()..inputEnabled = true;
    await openView(tester, core);
    await tester.tap(find.byKey(const ValueKey('remote-input-request')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-input-start')));
    await tester.pump();
    final rect = tester.getRect(
      find.byKey(const ValueKey('remote-view-frame')),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    // The 1x1 frame is square, so the wide box leaves empty bands on both sides.
    final outside = Offset(rect.left + 2, rect.center.dy);
    await mouse.addPointer(location: outside);
    await mouse.moveTo(outside + const Offset(1, 0));
    await mouse.down(outside + const Offset(1, 0));
    await mouse.up();
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(core.received.where((e) => e['type'] == 'mouse_button'), isEmpty);
  });

  testWidgets('设备不支持被控制时不提供控制入口', (tester) async {
    final core = _ControlCore(canControl: false);
    await openView(tester, core);
    expect(find.byKey(const ValueKey('remote-view-frame')), findsOneWidget);
    expect(find.byKey(const ValueKey('remote-input-request')), findsNothing);
    expect(find.byKey(const ValueKey('remote-input-start')), findsNothing);
  });

  testWidgets('关闭画面前会先释放控制', (tester) async {
    final core = _ControlCore()..inputEnabled = true;
    await openView(tester, core);
    await tester.tap(find.byKey(const ValueKey('remote-input-request')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('remote-input-start')));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is TermAction && widget.label == '关闭画面',
      ),
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    final shift = core.received.where((e) => e['key'] == 'Shift').toList();
    expect(shift.map((e) => e['pressed']), [
      true,
      false,
    ], reason: 'a held modifier must be lifted before the session closes');
    expect(core.closed, isTrue);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  });

  testWidgets('应用进入后台停止抓帧和轮询，恢复后立即刷新', (tester) async {
    final core = _RaceCore();
    await openView(tester, core);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    final frames = core.frames;
    final lists = core.lists;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 600));
    }
    expect(core.frames, frames);
    expect(core.lists, lists);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(core.frames, greaterThan(frames));
    expect(core.lists, greaterThan(lists));
  });

  testWidgets('大帧在后台解码后仍能显示真实图片', (tester) async {
    final core = _LargeFrameCore();
    await tester.runAsync(() async {
      await openView(tester, core);
      for (var i = 0; i < 50; i++) {
        if (find
            .byKey(const ValueKey('remote-view-frame'))
            .evaluate()
            .isNotEmpty) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      }
    });
    await tester.pump();
    expect(find.byKey(const ValueKey('remote-view-frame')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
