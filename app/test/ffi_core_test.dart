import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/app/cet_app.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/session/live_terminal.dart';
import 'package:cet_app/shell/nav.dart';

import 'helpers/native_io.dart';

import 'package:cet_app/core/core_open_ffi.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/core/protocol.dart';
import 'package:cet_app/data/models.dart';

/// 契约测试：真的加载 Rust 动态库，走完整的 FFI → JSON → 解码 → 仓库 链路。
/// 需要先编译核心：`cargo build -p cet-ffi`（或 scripts/build-core.sh）。
String? findLibrary() {
  final name = Platform.isWindows
      ? 'cet_ffi.dll'
      : (Platform.isMacOS ? 'libcet_ffi.dylib' : 'libcet_ffi.so');
  final env = Platform.environment['CET_FFI_LIB'];
  if (env != null && File(env).existsSync()) return env;
  var dir = Directory.current;
  for (var i = 0; i < 5; i++) {
    for (final profile in const ['debug', 'release']) {
      final f = File('${dir.path}/target/$profile/$name');
      if (f.existsSync()) return f.path;
    }
    dir = dir.parent;
  }
  return null;
}

void main() {
  final lib = findLibrary();
  final skip = lib == null ? '没有找到 Rust 动态库：先运行 cargo build -p cet-ffi' : null;

  test('动态库候选路径符合各平台应用包布局', () {
    final name = Platform.isWindows
        ? 'cet_ffi.dll'
        : (Platform.isMacOS || Platform.isIOS
              ? 'libcet_ffi.dylib'
              : 'libcet_ffi.so');
    final candidates = rustCoreLibraryCandidates(
      executablePath: '/opt/CET.app/Contents/MacOS/cet_app',
    );
    expect(candidates, contains(name));
    if (Platform.isMacOS) {
      expect(candidates, contains('/opt/CET.app/Contents/Frameworks/$name'));
    } else if (Platform.isLinux) {
      expect(candidates, contains('/opt/CET.app/Contents/MacOS/lib/$name'));
      expect(candidates, contains('/opt/CET.app/Contents/MacOS/$name'));
    }
  });

  Future<(FfiCore, CoreRepository)> open() async {
    final core = await openRustCore(
      libraryPath: lib,
      tickMs: 0,
      mode: 'demo',
    ) as FfiCore;
    return (core, await CoreRepository.open(core));
  }

  group('Rust 核心（FFI）', () {
    test('真实模式：单节点、审批、持久文件、WASM 输出和重启恢复', () async {
      final dir = Directory.systemTemp.createTempSync('cet-dart-live-');
      FfiCore? active;
      try {
        final core = await openRustCore(
          libraryPath: lib,
          mode: 'local',
          dataDir: dir.path,
          tickMs: 0,
        ) as FfiCore;
        active = core;
        expect(core.info.mode, 'local');
        expect(core.info.isLive, isTrue);
        final snapshot = await core.snapshot();
        expect(snapshot.nodes, hasLength(1));
        expect(snapshot.nodes.single.canBeControlled, isFalse);
        final info = await core.query({'type': 'info'});
        expect(info.ok, isTrue);
        expect((info.data as Map)['file_write_mode'], 'create_only');
        final pending = await core.dispatchJson({
          'type': 'create_pod',
          'node_id': snapshot.nodes.single.id,
          'name': 'ffi-test',
          'location': 'managed',
          'tier': 't1',
          'quota_gb': 1,
          'net': 'none',
        });
        expect(pending.ok, isTrue, reason: pending.errorMessage);
        expect((await core.snapshot()).nodes.single.pods, isEmpty);
        final created = await core.dispatchJson({
          'type': 'approve',
          'id': (pending.data as Map)['approval_id'],
        });
        expect(created.ok, isTrue, reason: created.errorMessage);
        final pod = (created.data as Map)['pod_id'];
        final written = await core.dispatchJson({
          'type': 'write_file',
          'pod_id': pod,
          'path': 'hello.txt',
          'content': '真实 FFI 文件',
        });
        expect(written.ok, isTrue, reason: written.errorMessage);
        final submitted = await core.dispatchJson({
          'type': 'submit_job',
          'pod_id': pod,
          'name': 'answer',
          'spec': {
            'module':
                '(module (func (export "run") (result i64) i64.const 42))',
            'export': 'run',
            'fuel': 10000,
            'memory_mb': 1,
          },
        });
        expect(submitted.ok, isTrue, reason: submitted.errorMessage);
        core.tickForTest();
        final output = await core.query({
          'type': 'job_output',
          'job_id': (submitted.data as Map)['job_id'],
        });
        expect(((output.data as Map)['output'] as Map)['value'], 42);
        await core.dispose();
        active = await openRustCore(
          libraryPath: lib,
          mode: 'local',
          dataDir: dir.path,
          tickMs: 0,
        ) as FfiCore;
        final read = await active.query({
          'type': 'read_file',
          'pod_id': pod,
          'path': 'hello.txt',
        });
        expect((read.data as Map)['content'], '真实 FFI 文件');
      } finally {
        await active?.dispose();
        dir.deleteSync(recursive: true);
      }
    }, skip: skip);

    test('核心信息：后端、协议版本、平台能力', () async {
      final core = await openRustCore(
        libraryPath: lib,
        tickMs: 0,
        mode: 'demo',
      );
      expect(core.info.backend, 'rust');
      expect(core.info.isRust, isTrue);
      expect(core.info.protocolVersion, kProtocolVersion);
      expect(core.info.abiVersion, kAbiVersion);
      expect(core.info.capabilities.isolationTiers, contains(IsolationTier.t0));
      await core.dispose();
    }, skip: skip);

    test('快照能完整解码，并带上各平台的能力差异', () async {
      final (core, repo) = await open();
      expect(repo.nodes.length, 6);
      expect(repo.allPods.length, 4);
      expect(repo.approvals.length, 2);
      expect(repo.jobs.length, 6);
      expect(repo.endpoints.length, 3);
      expect(repo.self.id, 'air');

      final pad = repo.nodeById('pad')!;
      expect(pad.canBeControlled, isFalse, reason: 'iPadOS 不能被远程控制');
      expect(pad.isolationTiers, [IsolationTier.t0, IsolationTier.t1]);
      expect(repo.nodeById('desk')!.hasGpu, isTrue);
      expect(repo.nodeById('mini')!.online, isFalse);
      expect(repo.nodeById('nas')!.path.whyNotDirect, isNotNull);

      final approval = repo.approvals.first;
      expect(approval.risk, Risk.l3);
      expect(approval.expiresAt.isAfter(DateTime.now()), isTrue);
      repo.dispose();
    }, skip: skip);

    test('指标帧经 FFI 到达，曲线推进', () async {
      final (core, repo) = await open();
      final before = repo.nodeById('desk')!.cpuHistory.value.length;
      core.tickForTest();
      core.tickForTest();
      core.pump();
      expect(repo.nodeById('desk')!.cpuHistory.value.length, before + 2);
      expect(
        repo.nodeById('mini')!.cpuHistory.value,
        isEmpty,
        reason: '离线设备没有指标',
      );
      repo.dispose();
    }, skip: skip);

    test('批准审批：命令发给 Rust，快照事件回来后状态更新', () async {
      final (_, repo) = await open();
      expect(await repo.approve('req-77c1'), isNull);
      expect(repo.approvals.length, 1);
      expect(repo.events.first.title, contains('已批准'));
      expect(
        await repo.approve('req-77c1'),
        contains('找不到'),
        reason: '重复批准应当报错',
      );
      repo.dispose();
    }, skip: skip);

    test('收回与恢复算力', () async {
      final (_, repo) = await open();
      expect(await repo.recallAll(), isNull);
      expect(repo.sharingEnabled, isFalse);
      expect(repo.allPods.every((p) => p.state == PodState.paused), isTrue);
      expect(await repo.resumeSharing(), isNull);
      expect(repo.sharingEnabled, isTrue);
      repo.dispose();
    }, skip: skip);

    test('创建 Pod：权威校验在 Rust 里（高危目录、隔离级别、重名、配额）', () async {
      final (_, repo) = await open();
      Future<String?> create(
        String node,
        String name,
        String loc,
        IsolationTier tier, {
        double quota = 20,
      }) => repo.createPod(
        nodeId: node,
        name: name,
        location: loc,
        tier: tier,
        quotaGb: quota,
        net: NetPolicy.none,
      );

      expect(
        await create('desk', 'x', '/etc', IsolationTier.t1),
        contains('系统与程序目录'),
      );
      expect(
        await create('desk', 'x', '~/.ssh', IsolationTier.t1),
        contains('高危目录'),
      );
      expect(
        await create('pad', 'x', '~/CET-Pods', IsolationTier.t2),
        contains('不支持'),
      );
      expect(
        await create('desk', 'ml', '~/CET-Pods', IsolationTier.t1),
        contains('已经有'),
      );
      expect(
        await create('desk', 'x', '~/CET-Pods', IsolationTier.t1, quota: 0),
        contains('配额'),
      );
      expect(
        await create('mini', 'x', '~/CET-Pods', IsolationTier.t1),
        contains('离线'),
      );

      final before = repo.allPods.length;
      expect(
        await create('desk', 'sandbox', '~/CET-Pods', IsolationTier.t1),
        isNull,
      );
      expect(repo.allPods.length, before + 1);
      expect(repo.podById('desk/sandbox')!.tier, IsolationTier.t1);
      repo.dispose();
    }, skip: skip);

    test('取消任务、撤销与延长授权、调整配额、快照、销毁', () async {
      final (_, repo) = await open();
      expect(await repo.cancelJob('job-125'), isNull);
      expect(
        repo.jobs.firstWhere((j) => j.id == 'job-125').state,
        JobState.cancelled,
      );
      expect(await repo.cancelJob('job-125'), contains('已经结束'));

      final before = repo.podById('desk/friend-tmp')!.tenants.single.expires!;
      expect(
        await repo.extendTenant(
          'desk/friend-tmp',
          '朋友 Lin',
          const Duration(hours: 1),
        ),
        isNull,
      );
      expect(
        repo.podById('desk/friend-tmp')!.tenants.single.expires,
        before + const Duration(hours: 1),
      );
      expect(await repo.revokeTenant('desk/friend-tmp', '朋友 Lin'), isNull);
      expect(repo.podById('desk/friend-tmp')!.tenants, isEmpty);

      expect(await repo.resizePod('nas/backup', 100), contains('不能小于'));
      expect(await repo.resizePod('nas/backup', 600), isNull);
      expect(repo.podById('nas/backup')!.quotaGb, 600);

      final snaps = repo.podById('desk/ml')!.snapshots;
      expect(await repo.snapshotPod('desk/ml'), isNull);
      expect(repo.podById('desk/ml')!.snapshots, snaps + 1);

      expect(await repo.destroyPod('desk/friend-tmp'), isNull);
      expect(repo.podById('desk/friend-tmp'), isNull);
      expect(await repo.destroyPod('desk/friend-tmp'), contains('找不到'));
      repo.dispose();
    }, skip: skip);

    testWidgets('整个应用跑在 Rust 核心上：状态栏显示后端，批准后审批消失', (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // FFI 调用是真实的同步调用，放进 runAsync 里避免和假时钟互相等待
      late final CoreRepository repo;
      await tester.runAsync(() async {
        final core = await openRustCore(
          libraryPath: lib,
          tickMs: 0,
          mode: 'demo',
        );
        repo = await CoreRepository.open(core);
      });
      addTearDown(repo.dispose);

      await tester.pumpWidget(CetApp(repo: repo, initialPath: '/overview'));
      await tester.pump(const Duration(milliseconds: 500));

      expect(
        find.textContaining('DEMO · rust', findRichText: true),
        findsOneWidget,
      );
      expect(find.textContaining('工作站 desk'), findsWidgets);

      final nav =
          (tester.element(find.byType(NavScope)).widget as NavScope).notifier!;
      nav.go(Dest.compute);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('friend-tmp'), findsWidgets);

      expect(repo.approvals.length, 2);
      await tester.runAsync(() => repo.reject('req-77c1'));
      await tester.pump();
      expect(repo.approvals.length, 1);
      // 回到总览，待审批面板反映的是核心的新状态
      nav.go(Dest.overview);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('req-77c1'), findsNothing);
      expect(find.byType(TermPanel), findsWidgets);
    }, skip: skip != null);

    testWidgets('真实控制台显示 LIVE，设置页不显示模拟证书和 NAT', (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = Directory.systemTemp.createTempSync('cet-live-widget-');
      late final FfiCore core;
      late final CoreRepository repo;
      await tester.runAsync(() async {
        core = await openRustCore(
          libraryPath: lib,
          mode: 'local',
          dataDir: dir.path,
          tickMs: 0,
        ) as FfiCore;
        repo = await CoreRepository.open(core);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await runNativeIo(tester, () async {
          repo.dispose();
          await core.dispose();
          dir.deleteSync(recursive: true);
        }, reason: 'disposing the real console fixture');
      });
      await tester.pumpWidget(CetApp(repo: repo, initialPath: '/overview'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('LIVE · rust'), findsWidgets);
      expect(find.text('尚未分配'), findsOneWidget);
      // 没有 Pod 时不显示「0 / 0G」——分母为 0 的比值没有意义。
      expect(find.textContaining('/ 0G'), findsNothing);
      expect(tester.takeException(), isNull);
      final nav =
          (tester.element(find.byType(NavScope)).widget as NavScope).notifier!;
      nav.go(Dest.compute);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('尚未分配'), findsOneWidget);
      expect(find.text('一次性分享舱'), findsNothing);
      expect(tester.takeException(), isNull);
      nav.go(Dest.settings);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('真实运行时'), findsOneWidget);
      expect(find.text('设备证书'), findsNothing);
      expect(find.text('NAT 类型'), findsNothing);
      expect(find.textContaining('cet --data-dir'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, skip: skip != null);

    testWidgets('真实终端完成审批、会话发现、输入输出和关闭', (tester) async {
      tester.view.physicalSize = const Size(1100, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dir = Directory.systemTemp.createTempSync('cet-terminal-widget-');
      late final FfiCore core;
      late final CoreRepository repo;
      await tester.runAsync(() async {
        core = await openRustCore(
          libraryPath: lib,
          mode: 'local',
          dataDir: dir.path,
          tickMs: 0,
        ) as FfiCore;
        repo = await CoreRepository.open(core);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await runNativeIo(tester, () async {
          repo.dispose();
          await core.dispose();
          dir.deleteSync(recursive: true);
        }, reason: 'disposing the real terminal fixture');
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: LiveTerminal(nodeId: repo.nodes.single.id, operations: repo),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('terminal-open')));
      await pumpNativeIoUntil(
        tester,
        () => find.textContaining('审批 ID：approval-').evaluate().isNotEmpty,
        reason: 'the real terminal approval request',
      );
      expect(find.textContaining('审批 ID：approval-'), findsOneWidget);
      expect(repo.approvals, hasLength(1));
      await runNativeIo(tester, () async {
        expect(await repo.approve(repo.approvals.single.id), isNull);
        expect(
          repo.approvals,
          isEmpty,
          reason: 'Awaited approval must publish its snapshot before returning',
        );
      }, reason: 'approving the real terminal with its snapshot barrier');
      await pumpNativeIoUntil(
        tester,
        () =>
            find.byKey(const ValueKey('terminal-input')).evaluate().isNotEmpty,
        reason: 'discovery of the approved real terminal session',
      );
      expect(find.byKey(const ValueKey('terminal-input')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('terminal-input')),
        'echo ffi-ui-ok',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpNativeIoUntil(
        tester,
        () => find.textContaining('ffi-ui-ok').evaluate().isNotEmpty,
        reason: 'output from the real terminal process',
      );
      expect(find.textContaining('ffi-ui-ok'), findsWidgets);

      await tester.tap(
        find.byWidgetPredicate(
          (widget) => widget is TermAction && widget.label == '关闭',
        ),
      );
      await pumpNativeIoUntil(
        tester,
        () => find.byKey(const ValueKey('terminal-open')).evaluate().isNotEmpty,
        reason: 'the terminal close response',
      );
      expect(find.byKey(const ValueKey('terminal-open')), findsOneWidget);
      await runNativeIo(tester, () async {
        final sessions = await core.query({'type': 'terminal_list'});
        expect((sessions.data as Map)['sessions'], isEmpty);
      }, reason: 'checking that the real terminal session was closed');
      expect(tester.takeException(), isNull);
    }, skip: skip != null);

    test('库路径不存在时给出清楚的错误', () async {
      await expectLater(
        openRustCore(libraryPath: '/nonexistent/libcet_ffi.dylib'),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('关闭后命令返回错误而不是崩溃', () async {
      final core = await openRustCore(
        libraryPath: lib,
        tickMs: 0,
        mode: 'demo',
      );
      await core.dispose();
      final r = await core.dispatch(const RecallAll());
      expect(r.ok, isFalse);
      expect(r.errorCode, 'closed');
    }, skip: skip);
  });
}
