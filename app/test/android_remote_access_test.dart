import 'package:cet_app/design/theme.dart';
import 'package:cet_app/platform/android_remote_access.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('已启用控制提供明确的关闭入口', (tester) async {
    const channel = MethodChannel('dev.cet.cet_app/host');
    var enabled = true;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'disableRemoteControl') enabled = false;
      return {'screen': false, 'audio': false, 'input': enabled};
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const Scaffold(body: AndroidRemoteAccess()),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('关闭远程控制'));
    await tester.pump();
    expect(enabled, isFalse);
    expect(find.text('未启用'), findsOneWidget);
  });
  testWidgets('系统授权入口会调用平台，撤销后更新状态', (tester) async {
    const channel = MethodChannel('dev.cet.cet_app/host');
    var enabled = false;
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      if (call.method == 'requestScreenCapture') enabled = true;
      if (call.method == 'stopScreenCapture') enabled = false;
      return {'screen': enabled, 'audio': enabled, 'input': false};
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.dark),
        home: const Scaffold(body: AndroidRemoteAccess()),
      ),
    );
    await tester.pump();
    expect(find.text('未共享'), findsOneWidget);
    await tester.tap(find.text('共享屏幕与声音'));
    await tester.pump();
    expect(calls, contains('requestScreenCapture'));
    expect(find.text('共享中'), findsOneWidget);
    await tester.tap(find.text('开启远程控制'));
    await tester.pump();
    expect(calls, contains('openAccessibility'));
    await tester.tap(find.text('停止共享'));
    await tester.pump();
    expect(find.text('未共享'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
