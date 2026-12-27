import 'package:cet_app/features/devices/device_apps.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('each system names its own steps, and none names another system', () {
    final mac = accessibilityHint(TargetPlatform.macOS);
    final linux = accessibilityHint(TargetPlatform.linux);
    final windows = accessibilityHint(TargetPlatform.windows);
    expect(mac, contains('系统设置'));
    expect(linux, contains('AT-SPI'));
    expect(linux, isNot(contains('系统设置')));
    expect(windows, contains('UI Automation'));
    expect(windows, isNot(contains('系统设置')));
    expect(windows, isNot(contains('AT-SPI')));
  });
}
