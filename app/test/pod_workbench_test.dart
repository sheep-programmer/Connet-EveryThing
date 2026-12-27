import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cet_app/core/core_open_ffi.dart';
import 'package:cet_app/core/core_repository.dart';
import 'package:cet_app/design/theme.dart';
import 'package:cet_app/design/widgets/term.dart';
import 'package:cet_app/features/compute/pod_workbench.dart';
import 'package:cet_app/data/models.dart';

import 'ffi_core_test.dart' show findLibrary;
import 'helpers/native_io.dart';

void main() {
  final library = findLibrary();
  for (final width in [390.0, 1280.0]) {
    testWidgets(
      'native task requires approval before execution at width $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final temp = Directory.systemTemp.createTempSync('cet-native-ui-');
        late FfiCore core;
        late CoreRepository repo;
        String? podId;
        await tester.runAsync(() async {
          core = await openRustCore(
            libraryPath: library,
            mode: 'local',
            dataDir: temp.path,
            tickMs: 0,
          ) as FfiCore;
          final node = (await core.snapshot()).nodes.single;
          if (node.isolationTiers.contains(IsolationTier.t2)) {
            final pending = await core.dispatchJson({
              'type': 'create_pod',
              'node_id': node.id,
              'name': 'native-ui',
              'location': 'managed',
              'tier': 't2',
              'quota_gb': 1,
              'net': 'none',
            });
            expect(pending.ok, isTrue);
            final created = await core.dispatchJson({
              'type': 'approve',
              'id': (pending.data as Map)['approval_id'],
            });
            expect(created.ok, isTrue);
            podId = (created.data as Map)['pod_id'] as String;
          }
          repo = await CoreRepository.open(core);
        });
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await runNativeIo(tester, () async {
            repo.dispose();
            await core.dispose();
            temp.deleteSync(recursive: true);
          }, reason: 'disposing the native Pod fixture');
        });
        // Unsupported drivers must remain absent, including Windows/mobile.
        if (podId == null) {
          await tester.runAsync(() async {
            expect(
              (await core.snapshot()).nodes.single.isolationTiers,
              isNot(contains(IsolationTier.t2)),
            );
          });
          return;
        }
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.dark),
            home: Scaffold(
              body: SingleChildScrollView(
                child: PodWorkbench(
                  pod: repo.podById(podId!)!,
                  operations: repo,
                ),
              ),
            ),
          ),
        );
        await pumpNativeIoUntil(
          tester,
          () => find.textContaining('目录为空').evaluate().isNotEmpty,
          reason: 'the native Pod directory listing',
        );
        await tester.tap(
          find.byWidgetPredicate(
            (w) => w is TermAction && w.label == '请求 T2 原生任务',
          ),
        );
        final args = find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.labelText == '参数 · JSON 字符串数组',
        );
        await pumpNativeIoUntil(
          tester,
          () => args.hitTestable().evaluate().isNotEmpty,
          reason: 'the native task request dialog',
        );
        await tester.enterText(args, '[1]');
        await tester.tap(find.text('请求本机审批'));
        await pumpNativeIoUntil(
          tester,
          () => find.textContaining('参数必须是 JSON').evaluate().isNotEmpty,
          reason: 'rejection of non-string native task arguments',
        );
        expect(find.textContaining('参数必须是 JSON'), findsOneWidget);
        await runNativeIo(tester, () async {
          expect((await core.snapshot()).approvals, isEmpty);
        }, reason: 'checking that malformed arguments created no approval');
        await tester.enterText(args, '["real-native-ui"]');
        await tester.tap(find.text('请求本机审批'));
        await pumpNativeIoUntil(
          tester,
          () =>
              find.textContaining('等待目标设备本机审批').evaluate().isNotEmpty &&
              find.byType(AlertDialog).evaluate().isEmpty,
          reason: 'the real native task approval request',
        );
        expect(find.textContaining('等待目标设备本机审批'), findsOneWidget);
        final pending = await runNativeIo(
          tester,
          core.snapshot,
          reason: 'the native task approval snapshot',
        );
        expect(pending.jobs, isEmpty);
        expect(pending.approvals, hasLength(1));
        late String jobId;
        await runNativeIo(tester, () async {
          final approved = await core.dispatchJson({
            'type': 'approve',
            'id': pending.approvals.single.id,
          });
          expect(approved.ok, isTrue);
          jobId = (approved.data as Map)['job_id'] as String;
          core.tickForTest();
          core.pump();
          final result = await core.query({
            'type': 'job_output',
            'job_id': jobId,
          });
          expect(result.ok, isTrue);
          expect(
            ((result.data as Map)['output'] as Map)['stdout'],
            'real-native-ui\n',
          );
        }, reason: 'approving and executing the real native task');
        showJobOutput(tester.element(find.byType(PodWorkbench)), repo, jobId);
        await pumpNativeIoUntil(
          tester,
          () => find.textContaining('real-native-ui').evaluate().isNotEmpty,
          reason: 'the approved native process stdout',
        );
        expect(find.textContaining('real-native-ui'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('关闭'));
        await pumpNativeIoUntil(
          tester,
          () => find.byType(AlertDialog).evaluate().isEmpty,
          reason: 'closing the native task output dialog',
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
      skip: library == null,
    );

    testWidgets('live file workbench and WASM output at width $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final temp = Directory.systemTemp.createTempSync('cet-workbench-');
      late FfiCore core;
      late CoreRepository repo;
      late String podId;
      await tester.runAsync(() async {
        core = await openRustCore(
          libraryPath: library,
          mode: 'local',
          dataDir: temp.path,
          tickMs: 0,
        ) as FfiCore;
        final node = (await core.snapshot()).nodes.single.id;
        final pending = await core.dispatchJson({
          'type': 'create_pod',
          'node_id': node,
          'name': 'workbench',
          'location': 'managed',
          'tier': 't1',
          'quota_gb': 1,
          'net': 'none',
        });
        final created = await core.dispatchJson({
          'type': 'approve',
          'id': (pending.data as Map)['approval_id'],
        });
        podId = (created.data as Map)['pod_id'] as String;
        repo = await CoreRepository.open(core);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await runNativeIo(tester, () async {
          repo.dispose();
          await core.dispose();
          temp.deleteSync(recursive: true);
        }, reason: 'disposing the real workbench fixture');
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: PodWorkbench(pod: repo.podById(podId)!, operations: repo),
            ),
          ),
        ),
      );
      await pumpNativeIoUntil(
        tester,
        () => find.textContaining('目录为空').evaluate().isNotEmpty,
        reason: 'the live workbench directory listing',
      );
      expect(find.textContaining('目录为空'), findsOneWidget);
      await tester.tap(
        find.byWidgetPredicate((w) => w is TermAction && w.label == '新建文件夹'),
      );
      await pumpNativeIoUntil(
        tester,
        () => find.byType(TextField).hitTestable().evaluate().isNotEmpty,
        reason: 'the create-directory editor',
      );
      await tester.enterText(find.byType(TextField).first, 'inputs');
      await tester.tap(find.text('创建'));
      await pumpNativeIoUntil(
        tester,
        () =>
            find.text('inputs').evaluate().isNotEmpty &&
            find.byType(AlertDialog).evaluate().isEmpty,
        reason: 'the created directory in the real Pod',
      );
      await tester.tap(find.text('inputs'));
      final createFile = find.byWidgetPredicate(
        (w) => w is TermAction && w.label == '新建文本文件',
      );
      await pumpNativeIoUntil(
        tester,
        () =>
            find.text('pod://workbench/inputs/').evaluate().isNotEmpty &&
            tester.widget<TermAction>(createFile).onTap != null,
        reason: 'the loaded directory and enabled create-file action',
      );
      expect(find.text('pod://workbench/inputs/'), findsOneWidget);
      await tester.tap(createFile);
      await pumpNativeIoUntil(
        tester,
        () => find.byType(TextField).evaluate().length == 2,
        reason: 'the create-file editor',
      );
      await tester.enterText(find.byType(TextField).first, 'hello.txt');
      await tester.enterText(find.byType(TextField).last, '文件已经写入真实 Rust 沙箱');
      await tester.tap(find.text('创建'));
      await pumpNativeIoUntil(
        tester,
        () =>
            find.text('hello.txt').evaluate().isNotEmpty &&
            find.byType(AlertDialog).evaluate().isEmpty,
        reason: 'the created file in the real Pod',
      );
      await runNativeIo(tester, () async {
        final result = await core.query({
          'type': 'read_file',
          'pod_id': podId,
          'path': 'inputs/hello.txt',
        });
        expect((result.data as Map)['content'], '文件已经写入真实 Rust 沙箱');
      }, reason: 'reading the file created through the real workbench');
      await tester.tap(find.text('hello.txt'));
      await pumpNativeIoUntil(
        tester,
        () => find.text('文件已经写入真实 Rust 沙箱').evaluate().isNotEmpty,
        reason: 'the real file contents',
      );
      expect(find.text('文件已经写入真实 Rust 沙箱'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await pumpNativeIoUntil(
        tester,
        () => find.byType(AlertDialog).evaluate().isEmpty,
        reason: 'closing the real file viewer',
      );
      await tester.tap(
        find.byWidgetPredicate(
          (w) => w is TermAction && w.label == '提交 WASM 任务',
        ),
      );
      await pumpNativeIoUntil(
        tester,
        () => find.text('提交计算').hitTestable().evaluate().isNotEmpty,
        reason: 'the WASM job request dialog',
      );
      await tester.tap(find.text('提交计算'));
      await pumpNativeIoUntil(
        tester,
        () =>
            find.textContaining('任务已排队').evaluate().isNotEmpty &&
            find.byType(AlertDialog).evaluate().isEmpty,
        reason: 'the real queued WASM job',
      );
      expect(find.textContaining('任务已排队'), findsOneWidget);
      final jobs = await runNativeIo(tester, () async {
        core.tickForTest();
        core.pump();
        return (await core.snapshot()).jobs;
      }, reason: 'executing and listing the real WASM job');
      expect(jobs, hasLength(1));
      final ctx = tester.element(find.byType(PodWorkbench));
      // Dialog future completes when closed; do not await it before pumping.
      showJobOutput(ctx, repo, jobs.single.id);
      await pumpNativeIoUntil(
        tester,
        () => find.textContaining('"value": 42').evaluate().isNotEmpty,
        reason: 'the real WASM output value',
      );
      expect(find.textContaining('"value": 42'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('关闭'));
      await pumpNativeIoUntil(
        tester,
        () => find.byType(AlertDialog).evaluate().isEmpty,
        reason: 'closing the WASM output dialog',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }, skip: library == null);
  }
}
