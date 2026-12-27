import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:cet_app/app/bootstrap.dart';
import 'package:cet_app/app/core_dir.dart';

void main() {
  test('真实本机模式没有任何可用运行目录时在加载动态库前拒绝', () async {
    await expectLater(
      openRepository(choice: 'local', fallbackDataDir: ''),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('本机自用默认使用应用私有的数据目录', () {
    final dir = defaultCoreDataDir();
    expect(dir, isNotNull);
    expect(
      dir,
      endsWith('${Platform.pathSeparator}cet${Platform.pathSeparator}core'),
    );
    expect(Directory(dir!).existsSync(), isTrue);
  });

  test('daemon 模式缺少连接来源时给出配置错误', () async {
    await expectLater(
      openRepository(choice: 'daemon'),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('启动错误提示不会泄漏动态库绝对路径', () {
    final text = startupErrorMessage(
      StateError('找不到 Rust 核心动态库：/private/user/secret/libcet_ffi.dylib'),
    );
    expect(text, contains('找不到当前平台的 Rust 核心动态库'));
    expect(text, isNot(contains('/private/user/secret')));
  });

  test('Web 真实核心错误提示指向原生客户端', () {
    expect(
      startupErrorMessage(UnsupportedError('浏览器不支持 daemon / QUIC')),
      contains('桌面/移动原生客户端'),
    );
  });
}
