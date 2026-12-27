/// Validated metadata from the Pod-scoped transfer API. Progress and terminal
/// status are independent: receiving every byte does not imply completion.
enum TransferStatus { uploading, completed, aborted, expired }

class TransferRecord {
  const TransferRecord({
    required this.id,
    required this.podId,
    required this.path,
    required this.sizeBytes,
    required this.receivedBytes,
    required this.blake3,
    required this.status,
    required this.createdAt,
    required this.expiresAt,
  });

  final String id, podId, path, blake3;
  final int sizeBytes, receivedBytes;
  final TransferStatus status;
  final DateTime createdAt, expiresAt;

  factory TransferRecord.fromJson(Object? value, {required String podId}) {
    if (value is! Map) throw const FormatException('Invalid transfer');
    final size = _integer(value, 'size_bytes');
    final received = _integer(value, 'received_bytes');
    if (value['pod_id'] != podId || received > size) {
      throw const FormatException('Invalid transfer scope or progress');
    }
    return TransferRecord(
      id: _string(value, 'id'),
      podId: podId,
      path: _string(value, 'path'),
      sizeBytes: size,
      receivedBytes: received,
      blake3: _string(value, 'blake3'),
      status: TransferStatus.values.byName(_string(value, 'status')),
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        _integer(value, 'created_at_ms'),
        isUtc: true,
      ),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        _integer(value, 'expires_at_ms'),
        isUtc: true,
      ),
    );
  }

  double get progress => sizeBytes == 0
      ? (status == TransferStatus.completed ? 1 : 0)
      : receivedBytes / sizeBytes;

  String get statusLabel => switch (status) {
    TransferStatus.uploading => '上传中',
    TransferStatus.completed => '已完成',
    TransferStatus.aborted => '已取消',
    TransferStatus.expired => '已过期',
  };
}

class TransferListing {
  const TransferListing(
    this.records,
    this.chunkBytes,
    this.maxFileBytes, [
    this.chunksPerRequest = 1,
    this.writeAheadBytes = 0,
  ]);

  final List<TransferRecord> records;
  final int chunkBytes, maxFileBytes;

  /// 一个请求可携带的分块数；旧后端不返回该字段，按单块请求处理。
  final int chunksPerRequest;

  /// 上传可越过已确认 offset 的字节数；0 表示对端只接受顺序写入。
  /// 旧后端不返回该字段，于是退化为等确认再发下一批的旧行为。
  final int writeAheadBytes;

  factory TransferListing.fromJson(Object? value, {required String podId}) {
    if (value is! Map || value['transfers'] is! List) {
      throw const FormatException('Invalid transfer listing');
    }
    final records = [
      for (final entry in value['transfers'] as List)
        TransferRecord.fromJson(entry, podId: podId),
    ];
    final chunkBytes = _integer(value, 'chunk_bytes');
    final maxFileBytes = _integer(value, 'max_file_bytes');
    final chunksPerRequest = _batchInteger(value, 'chunks_per_request');
    final writeAheadBytes = _optionalInteger(value, 'write_ahead_bytes');
    if (chunkBytes == 0 ||
        maxFileBytes == 0 ||
        records.map((entry) => entry.id).toSet().length != records.length) {
      throw const FormatException('Invalid transfer limits or IDs');
    }
    records.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return TransferListing(
      records,
      chunkBytes,
      maxFileBytes,
      chunksPerRequest,
      writeAheadBytes,
    );
  }
}

/// 缺省即单块请求：只有对端显式通告批量能力时才一次发送多块。
int _batchInteger(Map value, String key) {
  final number = value[key];
  if (number == null) return 1;
  if (number is! int || number < 1) throw FormatException('Invalid $key');
  return number;
}

/// 缺省即只接受顺序写入：只有对端显式通告写入窗口时才在途多批。
int _optionalInteger(Map value, String key) {
  final number = value[key];
  if (number == null) return 0;
  if (number is! int || number < 0) throw FormatException('Invalid $key');
  return number;
}

int _integer(Map value, String key) {
  final number = value[key];
  if (number is! int || number < 0) {
    throw FormatException('Invalid $key');
  }
  return number;
}

String _string(Map value, String key) {
  final text = value[key];
  if (text is! String || text.isEmpty) {
    throw FormatException('Invalid $key');
  }
  return text;
}

String transferBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KiB', 'MiB', 'GiB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value == value.roundToDouble() ? 0 : 1)} ${units[unit]}';
}
