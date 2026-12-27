import '../data/models.dart';

/// Invitation approval delivers a credential once. The ordinary approval API
/// returns only an error string, so it must never execute this command.
bool isPairInviteApproval(ApprovalRequest request) =>
    request.tool == 'create_pair_invite' ||
    request.action == 'create_pair_invite';

/// A capsule's one-time short code is returned only to the call that approves
/// it, so approving anywhere that cannot show it would lose the code.
bool isCapsuleApproval(ApprovalRequest request) =>
    request.tool == 'create_capsule' || request.action == 'create_capsule';

/// Approvals whose result carries a credential that must be shown exactly once.
bool isSecretDeliveryApproval(ApprovalRequest request) =>
    isPairInviteApproval(request) || isCapsuleApproval(request);

const capsuleApprovalNotice = '分享舱的一次性短码只在批准时出现一次。请在「分享舱」面板里批准，才能把短码显示给你。';

const pairInviteApprovalNotice =
    '邀请短码只在批准时出现一次。请在审批卡片里点「批准并显示邀请短码」；界面不会把短码写进日志。也可从「设备配对」面板重新签发邀请。';

/// Only retain public metadata from the owner-only pairings query. Never keep
/// the raw response, even if a future server adds credentials to it.
class PairingEntry {
  const PairingEntry({
    required this.id,
    required this.name,
    required this.peerId,
    required this.podId,
    required this.expiresAt,
    required this.revoked,
    required this.active,
    required this.grantId,
    required this.grantExpiresAt,
  });

  final String id, name, peerId;
  final String? podId, grantId;
  final DateTime expiresAt;
  final DateTime? grantExpiresAt;
  final bool revoked, active;

  factory PairingEntry.fromJson(Map value) => PairingEntry(
    id: value['id'] as String,
    name: value['name'] as String,
    peerId: value['peer_id'] as String,
    podId: value['pod_id'] as String?,
    expiresAt: DateTime.fromMillisecondsSinceEpoch(
      value['expires_at_ms'] as int,
      isUtc: true,
    ),
    revoked: value['revoked'] as bool,
    active: value['active'] as bool,
    grantId: value['grant_id'] as String?,
    grantExpiresAt: value['grant_expires_at_ms'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            value['grant_expires_at_ms'] as int,
            isUtc: true,
          ),
  );

  String get status {
    if (revoked) return '已撤销';
    final now = DateTime.now();
    if (grantId != null) {
      if (grantExpiresAt?.isAfter(now) == false) return '授权已过期';
      return active ? '有效' : '未激活';
    }
    return expiresAt.isAfter(now) ? '待配对' : '邀请已过期';
  }
}
