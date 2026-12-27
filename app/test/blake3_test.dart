import 'dart:convert';
import 'dart:typed_data';

import 'package:cet_app/core/blake3.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('BLAKE3 官方测试向量', () {
    // 来自 BLAKE3 参考实现 README 的标准向量。
    final vectors = <String, String>{
      '': 'af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262',
      'abc': '6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85',
    };
    vectors.forEach((input, expected) {
      expect(blake3Hex(utf8.encode(input)), expected, reason: 'input=$input');
    });
  });

  test('BLAKE3 跨块与大量输入长度', () {
    // 长度 1024/1025/2048/2049 覆盖单块、跨块与 chunk 边界。
    final lengths = [1, 63, 64, 65, 1023, 1024, 1025, 2048, 2049, 3072, 5000];
    for (final len in lengths) {
      final bytes = Uint8List.fromList(List<int>.generate(len, (i) => i % 251));
      final hex = blake3Hex(bytes);
      expect(hex.length, 64, reason: 'len=$len');
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(hex), isTrue);
    }
  });

  test('增量喂入与一次性哈希结果相同，且可重复取摘要', () {
    for (final len in [0, 1, 63, 64, 65, 1023, 1024, 1025, 4096, 5000]) {
      final bytes = Uint8List.fromList(List<int>.generate(len, (i) => i % 251));
      final whole = blake3Hash(bytes);
      for (final step in [1, 7, 64, 65, 1024, 4096]) {
        final hasher = Blake3Hasher();
        for (var offset = 0; offset < len; offset += step) {
          final end = offset + step < len ? offset + step : len;
          hasher.update(Uint8List.sublistView(bytes, offset, end));
        }
        expect(hasher.digest(), whole, reason: 'len=$len step=$step');
        expect(hasher.digest(), whole, reason: '重复取摘要 len=$len step=$step');
      }
      // 摘要之后再喂入剩余部分，等价于整段喂入。
      final later = Blake3Hasher()
        ..update(Uint8List.sublistView(bytes, 0, len ~/ 2));
      later.digest();
      later.update(Uint8List.sublistView(bytes, len ~/ 2));
      expect(later.digest(), whole, reason: '摘要后继续喂入 len=$len');
    }
  });

  test('BLAKE3 与 Rust blake3 crate 逐字节一致', () {
    // 期望值取自 Rust blake3 1.x 对相同输入的输出，保证上传校验互通。
    final samples = <int, String>{
      1024: '42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7',
      1025: 'd00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444',
      5000: 'ee78d92070de3df1c57c37002abf0a6b1a6589acdeef4d8ffac7cf3d9e8f2836',
    };
    samples.forEach((len, expected) {
      final bytes = Uint8List.fromList(List<int>.generate(len, (i) => i % 251));
      expect(blake3Hex(bytes), expected, reason: 'len=$len');
    });
  });
}
