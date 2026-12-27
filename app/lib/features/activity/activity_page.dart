import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../core/audit_operations.dart';
import '../../core/live_operations.dart';
import '../../data/models.dart';
import '../../design/format.dart';
import '../../design/tokens.dart';
import '../../design/widgets/approval_card.dart';
import '../../design/widgets/event_tile.dart';
import '../../design/widgets/layout.dart';
import '../../design/widgets/page_scaffold.dart';
import '../../design/widgets/term.dart';
import '../../shell/nav.dart';
import 'alerts_panel.dart';

/// 审计：待审批 + 全部事件日志（带哈希链防篡改）。
class ActivityPage extends StatefulWidget {
  const ActivityPage({super.key});

  @override
  State<ActivityPage> createState() => _ActivityPageState();
}

class _ActivityPageState extends State<ActivityPage> {
  EventKind? _kind;

  static const _filters = <(String, EventKind?)>[
    ('全部', null),
    ('审批', EventKind.approval),
    ('告警', EventKind.alert),
    ('任务', EventKind.job),
    ('连接', EventKind.connection),
    ('Pod', EventKind.pod),
    ('安全', EventKind.security),
  ];

  void _say(ScaffoldMessengerState messenger, String text) {
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  static String _short(String hash) =>
      hash.length <= 12 ? hash : '${hash.substring(0, 12)}…';

  Future<void> _verify(AuditOperations? audit) async {
    final messenger = ScaffoldMessenger.of(context);
    if (audit == null) {
      _say(messenger, '当前是演示数据，没有真实哈希链；连接真实核心后才能校验。');
      return;
    }
    try {
      final check = await audit.verifyAudit();
      final head = check.head;
      _say(
        messenger,
        check.verified
            ? '✓ 哈希链校验通过${head == null ? '' : '（链头 ${_short(head)}）'}'
            : '✗ 哈希链校验失败：记录可能被篡改或截断',
      );
    } on AuditFailure catch (error) {
      _say(messenger, error.message);
    } catch (error) {
      _say(messenger, '校验审计记录失败：$error');
    }
  }

  Future<void> _export(AuditOperations? audit) async {
    final messenger = ScaffoldMessenger.of(context);
    if (audit == null) {
      _say(messenger, '当前是演示数据，没有可导出的真实审计记录。');
      return;
    }
    try {
      final export = await audit.exportAudit();
      if (export.count == 0) {
        _say(messenger, '没有可导出的审计记录。');
        return;
      }
      await Clipboard.setData(ClipboardData(text: export.jsonl));
      _say(messenger, '已复制 ${export.count} 条审计记录（JSON Lines，含哈希链字段）');
    } on AuditFailure catch (error) {
      _say(messenger, error.message);
    } catch (error) {
      _say(messenger, '导出审计记录失败：$error');
    }
  }

  String _dayLabel(DateTime t) {
    final now = DateTime.now();
    final d0 = DateTime(now.year, now.month, now.day);
    final d1 = DateTime(t.year, t.month, t.day);
    final diff = d0.difference(d1).inDays;
    if (diff == 0) return '今天';
    if (diff == 1) return '昨天';
    return '${t.month} 月 ${t.day} 日';
  }

  /// 收起的待审批面板下面那行摘要：最急的一条是什么、多久后作废。
  static String _approvalHint(List<ApprovalRequest> approvals) {
    final first = approvals.reduce(
      (a, b) => a.expiresAt.isBefore(b.expiresAt) ? a : b,
    );
    final left = first.expiresAt.difference(DateTime.now());
    final tail = left.isNegative ? '已过期' : '${fmtClock(left)} 后自动拒绝';
    return '${first.who} → ${first.targetNode} · ${first.action}（$tail）';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.cet;
    // 手机上整页默认不铺开：两张审批卡就能占满第一屏，审计日志要滑很久
    // 才看得到。面板头保留数量与最急一条的摘要，点一下再展开。
    final compact = context.windowClass.isCompact;
    return MeshBuilder(
      builder: (context, repo) {
        // Keep the counters independent of the active filter.
        final events = repo.events;
        final counts = <EventKind, int>{};
        final groups = <String, List<ActivityEvent>>{};
        for (final e in events) {
          counts[e.kind] = (counts[e.kind] ?? 0) + 1;
          if (_kind == null || e.kind == _kind) {
            groups.putIfAbsent(_dayLabel(e.time), () => []).add(e);
          }
        }
        Widget filter((String, EventKind?) f) => TermChip(
          f.$1,
          count: f.$2 == null ? events.length : counts[f.$2] ?? 0,
          selected: _kind == f.$2,
          onTap: () => setState(() => _kind = f.$2),
        );
        final AuditOperations? audit = repo is AuditOperations
            ? repo as AuditOperations
            : null;

        final pending = <Widget>[
          if (repo.approvals.isNotEmpty) ...[
            TermPanel(
              title: 'PENDING APPROVALS',
              zh: '待审批',
              count: repo.approvals.length,
              accent: c.warning,
              collapsible: true,
              initiallyExpanded: !compact,
              collapsedHint: _approvalHint(repo.approvals),
              child: AdaptiveGrid(
                minItemWidth: 440,
                spacing: 12,
                children: [
                  for (final a in repo.approvals)
                    ApprovalCard(
                      key: ValueKey(a.id),
                      request: a,
                      initiallyCollapsed: !compact,
                      onApprove: () => repo.approve(a.id),
                      onReject: () => repo.reject(a.id),
                    ),
                ],
              ),
            ),
            const VGap(18),
          ],
          if (repo.alertOperations != null)
            // 空隙挂在面板自己身上：后端没有告警接口时整块不画，
            // 这里也不会留下一个空档。
            AlertsPanel(
              nodeId: repo.self.id,
              collapsible: compact,
              gapAfter: 18,
            ),
        ];
        final history = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 七个筛选在手机上折成两行，白占一条高度；让它横向滑动成一条，
            // 和「设备」页的筛选条是同一种做法。滚出视口的那个 chip 淡出，
            // 不再被硬切成半个字。
            if (compact)
              ScrollFade(
                child: Row(
                  children: [
                    for (final f in _filters)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: filter(f),
                      ),
                  ],
                ),
              )
            else
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [for (final f in _filters) filter(f)],
              ),
            const VGap(14),
            if (groups.isEmpty)
              TermPanel(
                title: 'AUDIT LOG',
                zh: '审计日志',
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        _kind == null
                            ? Icons.history_rounded
                            : Icons.filter_list_rounded,
                        size: 26,
                        color: c.textMuted,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        _kind == null ? '还没有审计记录' : '没有符合此筛选条件的事件',
                        textAlign: TextAlign.center,
                        style: context.text.titleMedium,
                      ),
                      const SizedBox(height: 6),
                      if (_kind == null)
                        Text(
                          '设备间的授权调用会显示在这里。',
                          textAlign: TextAlign.center,
                          style: context.text.bodySmall,
                        )
                      else
                        Center(
                          child: TermAction(
                            '查看全部事件',
                            icon: Icons.clear_all_rounded,
                            onTap: () => setState(() => _kind = null),
                          ),
                        ),
                    ],
                  ),
                ),
              )
            else
              for (final (index, entry) in groups.entries.indexed) ...[
                TermPanel(
                  title: entry.key,
                  leadingIcon: Icons.calendar_today_outlined,
                  zh: entry.key,
                  count: entry.value.length,
                  // 手机上只把最近一天铺开；更早的日期收起成一行标题，
                  // 需要翻旧记录时再点开，免得整页变成一条无限长的流水。
                  collapsible: compact && index > 0,
                  initiallyExpanded: index == 0,
                  collapsedHint: compact && index > 0
                      ? entry.value.first.title
                      : null,
                  child: Column(
                    children: [
                      for (var i = 0; i < entry.value.length; i++) ...[
                        if (i > 0)
                          Divider(
                            color: c.borderSubtle.withValues(alpha: 0.6),
                            height: 1,
                          ),
                        EventLine(
                          entry.value[i],
                          onTap: entry.value[i].nodeId == null
                              ? null
                              : () => context.nav.selectNode(
                                  entry.value[i].nodeId,
                                ),
                        ),
                      ],
                    ],
                  ),
                ),
                const VGap(16),
              ],
          ],
        );
        return PageScaffold(
          command:
              'cet audit tail${_kind == null ? '' : ' --kind ${_kind!.name}'}',
          title: '审计',
          subtitle: audit == null
              ? '演示数据，连接真实核心后可校验和导出记录。'
              : '查看授权请求，按类型筛选设备事件。',
          actions: [
            TermAction(
              '导出',
              icon: Icons.ios_share_rounded,
              onTap: () => _export(audit),
            ),
            TermAction(
              compact ? '校验' : '校验哈希链',
              icon: Icons.verified_user_outlined,
              onTap: () => _verify(audit),
            ),
          ],
          children: [
            if (pending.isEmpty)
              history
            else
              ResponsiveSplit(
                breakpoint: 1050,
                primaryFlex: 4,
                secondaryFlex: 7,
                primary: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: pending,
                ),
                secondary: history,
              ),
          ],
        );
      },
    );
  }
}
