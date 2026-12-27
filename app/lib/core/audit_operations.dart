/// 真实核心的审计能力。演示核心没有哈希链，界面据此如实提示，
/// 不把演示事件当成「校验通过」。
abstract interface class AuditOperations {
  /// 让核心按哈希链重算并校验全部本地记录。
  Future<AuditCheck> verifyAudit();

  /// 分页取出全部记录，拼成每行一条 JSON 的导出文本。
  Future<AuditExport> exportAudit();
}

class AuditCheck {
  const AuditCheck({required this.verified, this.head, this.records});

  final bool verified;

  /// 最后一条记录的摘要（链头）；没有记录时为空。
  final String? head;

  /// 核心当前保留的记录数；分页未取时不填。
  final int? records;
}

class AuditExport {
  const AuditExport({required this.jsonl, required this.count});

  /// 每行一条完整审计记录（含 previous_hash / hash 字段）。
  final String jsonl;
  final int count;
}

class AuditFailure implements Exception {
  const AuditFailure(this.message);
  final String message;

  @override
  String toString() => message;
}
