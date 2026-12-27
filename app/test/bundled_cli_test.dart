import 'dart:io';

import 'package:cet_app/core/bundled_cli.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows 需要同目录的 CLI 和核心，拒绝残缺安装与外部链接', () {
    final dir = Directory.systemTemp.createTempSync('cet win 中文 ');
    addTearDown(() => dir.deleteSync(recursive: true));
    String resolve([String name = 'cet_app.exe']) =>
        defaultCetCliPath(executablePath: '${dir.path}/$name', windows: true);
    final cli = File('${dir.path}/cet.exe')..createSync();
    expect(resolve(), isEmpty);
    File('${dir.path}/cet_ffi.dll').createSync();
    expect(resolve('wrapper.exe'), isEmpty);
    expect(resolve(), cli.absolute.path);
    cli.deleteSync();
    expect(resolve(), isEmpty);
    if (!Platform.isWindows) {
      Link(cli.path).createSync('/bin/sh');
      expect(resolve(), isEmpty);
    }
  });
  test('Linux 随包 CLI 支持搬移和中文目录，拒绝残缺安装与外部链接', () {
    final root = Directory.systemTemp.createTempSync('cet linux ');
    addTearDown(() => root.deleteSync(recursive: true));
    var dir = Directory('${root.path}/Linux 设备')..createSync();
    String resolve() =>
        defaultCetCliPath(executablePath: '${dir.path}/cet_app', linux: true);
    File('${dir.path}/cet_app').createSync();
    final cli = File('${dir.path}/cet')..createSync();
    Process.runSync('chmod', ['755', cli.path]);
    expect(resolve(), isEmpty);
    File('${dir.path}/lib/libcet_ffi.so').createSync(recursive: true);
    expect(resolve(), cli.path);
    dir = dir.renameSync('${root.path}/移动后 CET');
    expect(resolve(), '${dir.path}/cet');
    final moved = File('${dir.path}/cet');
    Process.runSync('chmod', ['644', moved.path]);
    expect(resolve(), isEmpty);
    moved.deleteSync();
    Link(moved.path).createSync('/bin/sh');
    expect(resolve(), isEmpty);
    expect(
      defaultCetCliPath(linux: true, configuredPath: '/opt/cet'),
      '/opt/cet',
    );
  }, skip: Platform.isWindows);

  test(
    'Mac CLI follows a relocated app bundle, including spaces and Unicode',
    () {
      final root = Directory.systemTemp.createTempSync('cet bundle ');
      addTearDown(() => root.deleteSync(recursive: true));
      var bundle = Directory('${root.path}/CET 测试.app');
      final mac = Directory('${bundle.path}/Contents/MacOS')
        ..createSync(recursive: true);
      File('${mac.path}/cet_app').writeAsStringSync('application');
      final cli = File('${mac.path}/cet')
        ..writeAsStringSync('#!/bin/sh\nexit 0\n');
      Process.runSync('chmod', ['755', cli.path]);
      expect(
        defaultCetCliPath(executablePath: '${mac.path}/cet_app', macOS: true),
        cli.path,
      );
      bundle = bundle.renameSync('${root.path}/Moved CET.app');
      expect(
        defaultCetCliPath(
          executablePath: '${bundle.path}/Contents/MacOS/cet_app',
          macOS: true,
        ),
        '${bundle.path}/Contents/MacOS/cet',
      );
    },
  );

  test('explicit CLI overrides the bundle; missing or non-executable CLI is not invented', () {
    expect(
      defaultCetCliPath(configuredPath: ' /custom/cet ', macOS: true),
      '/custom/cet',
    );
    final root = Directory.systemTemp.createTempSync('cet cli ');
    addTearDown(() => root.deleteSync(recursive: true));
    final mac = Directory('${root.path}/CET.app/Contents/MacOS')
      ..createSync(recursive: true);
    final executable = '${mac.path}/cet_app';
    expect(defaultCetCliPath(executablePath: executable, macOS: true), isEmpty);
    final cli = File('${mac.path}/cet')..writeAsStringSync('not executable');
    Process.runSync('chmod', ['644', cli.path]);
    expect(defaultCetCliPath(executablePath: executable, macOS: true), isEmpty);
    expect(
      defaultCetCliPath(executablePath: '/usr/bin/dart', macOS: true),
      isEmpty,
    );
    expect(
      defaultCetCliPath(executablePath: executable, macOS: false),
      isEmpty,
    );
  });
}
