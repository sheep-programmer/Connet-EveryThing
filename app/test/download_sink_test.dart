import 'dart:io';
import 'dart:typed_data';

import 'package:cet_app/features/compute/download_panel.dart';
import 'package:flutter_test/flutter_test.dart';

/// 本机接收端的真实文件行为：创建型发布、`.part` 续传、元数据辨识。
void main() {
  late Directory dir;
  late String target;

  final meta = <String, Object?>{
    'pod_id': 'host-a/files',
    'path': 'outputs/result.bin',
    'size_bytes': 8,
    'blake3': List.filled(64, 'a').join(),
  };

  Uint8List bytesOf(List<int> values) => Uint8List.fromList(values);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cet-download');
    addTearDown(() => dir.delete(recursive: true));
    target = '${dir.path}/result.bin';
  });

  test('写入后发布为目标文件，并清理 .part 与元数据', () async {
    final sink = await openLocalDownloadSink(target, meta);
    expect(sink.existing, 0);
    await sink.append(bytesOf([1, 2, 3]));
    await sink.publish();

    expect(await File(target).readAsBytes(), [1, 2, 3]);
    expect(await File('$target.part').exists(), isFalse);
    expect(await File('$target.part.meta').exists(), isFalse);
    await sink.close();
  });

  test('目标文件已存在时拒绝下载，不触碰已有内容', () async {
    await File(target).writeAsBytes([9, 9]);
    expect(
      () => openLocalDownloadSink(target, meta),
      throwsA(
        isA<DownloadTargetException>().having(
          (e) => e.message,
          'message',
          contains('不会覆盖'),
        ),
      ),
    );
    expect(await File(target).readAsBytes(), [9, 9]);
    expect(await File('$target.part').exists(), isFalse);
  });

  test('目标目录不存在时拒绝写 .part', () async {
    expect(
      () => openLocalDownloadSink('${dir.path}/missing/result.bin', meta),
      throwsA(isA<DownloadTargetException>()),
    );
  });

  test('元数据一致的 .part 可以续传，位置从已有字节开始', () async {
    final first = await openLocalDownloadSink(target, meta);
    await first.append(bytesOf([1, 2, 3]));
    await first.close();

    final resumed = await openLocalDownloadSink(target, meta);
    expect(resumed.existing, 3);
    expect(await resumed.readAt(0, 3), [1, 2, 3]);
    await resumed.append(bytesOf([4, 5, 6, 7, 8]));
    await resumed.publish();

    expect(await File(target).readAsBytes(), [1, 2, 3, 4, 5, 6, 7, 8]);
  });

  test('元数据不一致的 .part 不会被当成续传起点', () async {
    final first = await openLocalDownloadSink(target, meta);
    await first.append(bytesOf([1, 2, 3]));
    await first.close();

    expect(
      () =>
          openLocalDownloadSink(target, {...meta, 'path': 'outputs/other.bin'}),
      throwsA(
        isA<DownloadTargetException>().having(
          (e) => e.message,
          'message',
          contains('另一次下载'),
        ),
      ),
    );
  });

  test('.part 比远端文件还大时拒绝续传', () async {
    final first = await openLocalDownloadSink(target, meta);
    await first.append(bytesOf(List<int>.filled(20, 7)));
    await first.close();

    expect(
      () => openLocalDownloadSink(target, meta),
      throwsA(
        isA<DownloadTargetException>().having(
          (e) => e.message,
          'message',
          contains('比远端文件还大'),
        ),
      ),
    );
  });

  test('discard 同时删除 .part 与元数据', () async {
    final sink = await openLocalDownloadSink(target, meta);
    await sink.append(bytesOf([1, 2]));
    await sink.discard();

    expect(await File('$target.part').exists(), isFalse);
    expect(await File('$target.part.meta').exists(), isFalse);
    expect(await File(target).exists(), isFalse);
  });

  test('下载期间目标被创建时拒绝发布，.part 保留', () async {
    final sink = await openLocalDownloadSink(target, meta);
    await sink.append(bytesOf([1, 2, 3]));
    await File(target).writeAsBytes([4]);

    await expectLater(sink.publish(), throwsA(isA<DownloadTargetException>()));
    expect(await File(target).readAsBytes(), [4]);
    expect(await File('$target.part').exists(), isTrue);
  });
}
