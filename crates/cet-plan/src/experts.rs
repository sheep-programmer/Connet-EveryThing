//! 专家并行的放置与路由（docs/18 §13 F7）。
//!
//! 规划器只回答两个问题，且都是纯函数：
//!
//! 1. **专家放在哪台设备上**：按设备容量（可用内存）成比例分配，每个专家
//!    落在连续的专家区间里，便于定位与缓存；可选副本数让同一专家出现在
//!    多台设备上（容灾/热点分散）。
//! 2. **一个 token 的 top-k 专家要经过几台设备**：同设备为 0 跳，跨两台
//!    为 1 跳，以此类推。这是专家并行最直接的代价，也是规划器用来比较
//!    方案的可计算指标。
//!
//! 不做的事：不决定「哪些专家被激活」（那是模型自身的路由），不做 I/O，
//! 不估算收益。真实收益只能在真机上测。

use std::collections::{BTreeMap, BTreeSet};

use crate::model::PlanError;

/// 一个模型最多允许的专家数。
pub const MAX_EXPERTS: u32 = 4096;
/// 同一专家的副本上限。再高只会浪费内存，不会带来额外容灾收益。
pub const MAX_REPLICAS_PER_EXPERT: u32 = 4;

/// 专家放置结果：按设备顺序给出该设备负责的专家区间。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExpertPlacement {
    /// 主区间：与输入设备同序，每项是 `(lo, hi)` 半开区间，恰好覆盖全部专家。
    pub ranges: Vec<(u32, u32)>,
    /// 含副本后的实际持有集合：`assignments[i]` 是设备 i 上可用的专家。
    pub assignments: Vec<BTreeSet<u32>>,
    /// 设备 id，保持输入顺序，便于读结果。
    pub devices: Vec<String>,
    pub experts: u32,
    /// 每个专家的副本数（`ranges` 已按副本展开）。
    pub replicas: u32,
}

impl ExpertPlacement {
    /// 按容量成比例放置。容量为 0 的设备被跳过；余数按「小数部分大者优先、
    /// 并列看设备 id」分配，保证同输入同输出。
    pub fn plan(experts: u32, devices: &[(String, u64)], replicas: u32) -> Result<Self, PlanError> {
        if experts == 0 {
            return Err(invalid("专家数必须大于零"));
        }
        if experts > MAX_EXPERTS {
            return Err(invalid(format!("专家数超过上限 {MAX_EXPERTS}")));
        }
        if replicas == 0 || replicas > MAX_REPLICAS_PER_EXPERT {
            return Err(invalid(format!(
                "副本数必须在 1..={MAX_REPLICAS_PER_EXPERT}"
            )));
        }
        let usable: Vec<&(String, u64)> = devices.iter().filter(|(_, cap)| *cap > 0).collect();
        if usable.is_empty() {
            return Err(invalid("没有可用容量的设备"));
        }
        if (replicas as usize) > usable.len() {
            return Err(invalid("副本数不能超过可用设备数"));
        }

        // 1. 按容量分专家（最大余数法）。
        let total: u128 = usable.iter().map(|(_, cap)| *cap as u128).sum();
        let mut quotas: Vec<(usize, u32, f64)> = usable
            .iter()
            .enumerate()
            .map(|(index, (_, cap))| {
                let exact = experts as f64 * (*cap as f64) / (total as f64);
                (index, exact.floor() as u32, exact.fract())
            })
            .collect();
        let assigned: u32 = quotas.iter().map(|(_, floor, _)| *floor).sum();
        let mut remainder = experts - assigned;
        // 小数部分大者优先；并列按设备 id 字典序，保证确定性。
        quotas.sort_by(|a, b| {
            b.2.partial_cmp(&a.2)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| usable[a.0].0.cmp(&usable[b.0].0))
        });
        for quota in &mut quotas {
            if remainder == 0 {
                break;
            }
            quota.1 += 1;
            remainder -= 1;
        }
        // 恢复设备输入顺序。
        quotas.sort_by_key(|(index, _, _)| *index);

        // 2. 连续区间。
        let mut ranges = Vec::with_capacity(usable.len());
        let mut cursor = 0u32;
        for (_, count, _) in &quotas {
            ranges.push((cursor, cursor + count));
            cursor += count;
        }

        // 3. 副本：设备 i 在持有自己主区间之外，还持有前 `replicas-1` 台
        //    设备的主区间（环形）。于是每个专家恰好出现在 `replicas` 台设备
        //    上，且副本分布完全确定。
        let mut assignments = vec![BTreeSet::new(); ranges.len()];
        for (index, (lo, hi)) in ranges.iter().enumerate() {
            for replica in 0..replicas as usize {
                let holder = (index + ranges.len() - replica) % ranges.len();
                for expert in *lo..*hi {
                    assignments[holder].insert(expert);
                }
            }
        }
        let devices_out: Vec<String> = usable.iter().map(|(id, _)| id.clone()).collect();
        Ok(Self {
            ranges,
            assignments,
            devices: devices_out,
            experts,
            replicas,
        })
    }

    /// 某设备负责的主区间（不含副本）。
    pub fn primary_range(&self, device_index: usize) -> Option<(u32, u32)> {
        if device_index >= self.devices.len() {
            return None;
        }
        self.ranges.get(device_index).copied()
    }

    /// 覆盖校验：全部专家恰好被主区间覆盖一次。
    pub fn covers_all_experts(&self) -> bool {
        let mut seen = vec![false; self.experts as usize];
        for (lo, hi) in &self.ranges {
            for expert in *lo..*hi {
                match seen.get_mut(expert as usize) {
                    Some(slot) => *slot = true,
                    None => return false,
                }
            }
        }
        seen.iter().all(|covered| *covered)
    }

    /// 一个 token 的 top-k 专家需要经过几台设备（按主区间判断）。
    /// 同一台设备内的专家为 0 跳；跨 N 台设备为 N-1 跳。
    pub fn hops_for(&self, top_k: &[u32]) -> usize {
        let mut devices = BTreeSet::new();
        for expert in top_k {
            if let Some(index) = self.designated_device(*expert) {
                devices.insert(index);
            }
        }
        devices.len().saturating_sub(1)
    }

    /// 专家落在哪台设备（主区间）。
    pub fn designated_device(&self, expert: u32) -> Option<usize> {
        self.ranges
            .iter()
            .position(|(lo, hi)| *lo <= expert && expert < *hi)
    }

    /// 某个专家被哪些设备持有（含副本）。
    pub fn devices_holding(&self, expert: u32) -> Vec<usize> {
        self.assignments
            .iter()
            .enumerate()
            .filter(|(_, set)| set.contains(&expert))
            .map(|(index, _)| index)
            .collect()
    }

    /// 每台设备负责的专家数。
    pub fn experts_per_device(&self) -> Vec<u32> {
        self.ranges.iter().map(|(lo, hi)| hi - lo).collect()
    }

    /// 与「按容量应得份额」相比的最大偏差（专家数）。0 表示完全按比例。
    pub fn max_quota_deviation(&self, devices: &[(String, u64)]) -> u32 {
        let usable: Vec<&(String, u64)> = devices.iter().filter(|(_, cap)| *cap > 0).collect();
        let total: u128 = usable.iter().map(|(_, cap)| *cap as u128).sum();
        let mut worst = 0u32;
        for (index, (_, cap)) in usable.iter().enumerate() {
            let exact = self.experts as f64 * (*cap as f64) / (total as f64);
            let actual = self.experts_per_device().get(index).copied().unwrap_or(0) as f64;
            worst = worst.max((exact - actual).abs().ceil() as u32);
        }
        worst
    }
}

/// 一次模拟的统计量：token 数、总跳数、跨设备 token 数。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ExpertRouteStats {
    pub tokens: u64,
    pub hops: u64,
    pub cross_device_tokens: u64,
}

impl ExpertRouteStats {
    pub fn record(&mut self, hops: usize) {
        self.tokens += 1;
        self.hops += hops as u64;
        if hops > 0 {
            self.cross_device_tokens += 1;
        }
    }

    /// 平均每个 token 的跳数；没有 token 时为 `None`（未测量不填 0）。
    pub fn average_hops(&self) -> Option<f64> {
        if self.tokens == 0 {
            return None;
        }
        Some(self.hops as f64 / self.tokens as f64)
    }

    /// 跨设备 token 占比；没有 token 时为 `None`。
    pub fn cross_device_ratio(&self) -> Option<f64> {
        if self.tokens == 0 {
            return None;
        }
        Some(self.cross_device_tokens as f64 / self.tokens as f64)
    }
}

/// 模拟一段 token 的路由：`routes` 是每个 token 的 top-k 专家。
pub fn simulate(placement: &ExpertPlacement, routes: &[Vec<u32>]) -> ExpertRouteStats {
    let mut stats = ExpertRouteStats::default();
    for top_k in routes {
        stats.record(placement.hops_for(top_k));
    }
    stats
}

/// 每台设备按**主区间**承担了多少次「被 top-k 选中」（用于看热点是否集中）。
/// 副本不计入——它衡量的是主放置的均衡度，而不是总服务能力。
pub fn load_by_device(placement: &ExpertPlacement, routes: &[Vec<u32>]) -> BTreeMap<usize, u64> {
    let mut load: BTreeMap<usize, u64> = BTreeMap::new();
    for top_k in routes {
        let mut seen = BTreeSet::new();
        for expert in top_k {
            if let Some(index) = placement.designated_device(*expert) {
                seen.insert(index);
            }
        }
        for index in seen {
            *load.entry(index).or_default() += 1;
        }
    }
    load
}

fn invalid(message: impl Into<String>) -> PlanError {
    PlanError::InvalidInput(message.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn devices(caps: &[u64]) -> Vec<(String, u64)> {
        caps.iter()
            .enumerate()
            .map(|(index, cap)| (format!("dev-{index}"), *cap))
            .collect()
    }

    #[test]
    fn experts_are_split_proportionally_to_capacity() {
        let placement = ExpertPlacement::plan(16, &devices(&[1, 1, 2]), 1).unwrap();
        assert!(placement.covers_all_experts());
        assert_eq!(placement.experts_per_device(), vec![4, 4, 8]);
        assert_eq!(placement.max_quota_deviation(&devices(&[1, 1, 2])), 0);
    }

    #[test]
    fn the_remainder_goes_to_the_largest_fraction_and_ties_break_by_id() {
        // 10 个专家、三等分：3/3/3 余 1，按 id 序 dev-0 先得。
        let placement = ExpertPlacement::plan(10, &devices(&[1, 1, 1]), 1).unwrap();
        assert_eq!(placement.experts_per_device(), vec![4, 3, 3]);
        // 同输入必须同输出。
        let again = ExpertPlacement::plan(10, &devices(&[1, 1, 1]), 1).unwrap();
        assert_eq!(placement, again);
    }

    #[test]
    fn zero_capacity_devices_are_skipped_not_filled() {
        let placement = ExpertPlacement::plan(4, &devices(&[0, 1, 0, 1]), 1).unwrap();
        assert_eq!(placement.devices.len(), 2, "只保留有容量的设备");
        assert_eq!(placement.experts_per_device(), vec![2, 2]);
        assert!(placement.covers_all_experts());
    }

    #[test]
    fn invalid_inputs_are_refused() {
        assert!(ExpertPlacement::plan(0, &devices(&[1]), 1).is_err());
        assert!(ExpertPlacement::plan(MAX_EXPERTS + 1, &devices(&[1]), 1).is_err());
        assert!(ExpertPlacement::plan(4, &[], 1).is_err());
        assert!(ExpertPlacement::plan(4, &devices(&[0, 0]), 1).is_err());
        assert!(ExpertPlacement::plan(4, &devices(&[1]), 0).is_err());
        assert!(ExpertPlacement::plan(4, &devices(&[1]), MAX_REPLICAS_PER_EXPERT + 1).is_err());
        assert!(
            ExpertPlacement::plan(4, &devices(&[1, 1]), 3).is_err(),
            "副本数不能超过可用设备数"
        );
    }

    #[test]
    fn replicas_put_each_expert_on_exactly_r_devices() {
        let placement = ExpertPlacement::plan(8, &devices(&[1, 1, 1, 1]), 2).unwrap();
        assert_eq!(placement.ranges.len(), 4, "主区间只有每台设备一份");
        assert!(placement.covers_all_experts());
        assert_eq!(placement.primary_range(0), Some((0, 2)));
        // 每个专家恰好两台设备持有：自己的主区间 + 前一台设备的副本。
        for expert in 0..8 {
            let holders = placement.devices_holding(expert);
            assert_eq!(holders.len(), 2, "专家 {expert} 的副本数");
            assert_ne!(holders[0], holders[1]);
        }
        // 8 个专家、4 台设备、2 副本：每台设备持有 4 个专家。
        assert_eq!(
            placement
                .assignments
                .iter()
                .map(BTreeSet::len)
                .collect::<Vec<_>>(),
            vec![4, 4, 4, 4]
        );
    }

    #[test]
    fn with_n_replicas_on_n_devices_every_device_holds_every_expert() {
        let placement = ExpertPlacement::plan(6, &devices(&[1, 1, 1]), 3).unwrap();
        for expert in 0..6 {
            assert_eq!(placement.devices_holding(expert).len(), 3);
        }
        assert!(placement.assignments.iter().all(|set| set.len() == 6));
    }

    #[test]
    fn hops_count_the_devices_a_top_k_experts_touches() {
        // 4 台设备、各 2 个专家：dev0=[0,2) dev1=[2,4) dev2=[4,6) dev3=[6,8)
        let placement = ExpertPlacement::plan(8, &devices(&[1, 1, 1, 1]), 1).unwrap();
        assert_eq!(placement.hops_for(&[0, 1]), 0, "同一台设备");
        assert_eq!(placement.hops_for(&[1, 2]), 1, "跨两台设备");
        assert_eq!(placement.hops_for(&[0, 3, 5]), 2, "跨三台设备");
        assert_eq!(placement.hops_for(&[]), 0);
        assert_eq!(placement.hops_for(&[99]), 0, "未知专家不产生跳数");
    }

    #[test]
    fn a_skewed_token_stream_shows_where_the_hops_come_from() {
        let placement = ExpertPlacement::plan(8, &devices(&[1, 1, 1, 1]), 1).unwrap();
        // 20 个 token：10 个只用 dev0 的专家（0 跳），10 个跨 dev0/dev1（1 跳）。
        let mut routes = Vec::new();
        for _ in 0..10 {
            routes.push(vec![0, 1]);
        }
        for _ in 0..10 {
            routes.push(vec![1, 2]);
        }
        let stats = simulate(&placement, &routes);
        assert_eq!(stats.tokens, 20);
        assert_eq!(stats.hops, 10);
        assert_eq!(stats.cross_device_tokens, 10);
        assert_eq!(stats.average_hops(), Some(0.5));
        assert_eq!(stats.cross_device_ratio(), Some(0.5));

        // dev0 负责专家 [0,2)：两组 token 都用到它，共 20 次；
        // dev1 负责 [2,4)：只有第二组用到 expert 2，共 10 次。
        let load = load_by_device(&placement, &routes);
        assert_eq!(load.get(&0), Some(&20));
        assert_eq!(load.get(&1), Some(&10));
        assert_eq!(load.get(&2), None);
    }

    #[test]
    fn statistics_are_unmeasured_before_any_token() {
        let stats = ExpertRouteStats::default();
        assert_eq!(stats.average_hops(), None);
        assert_eq!(stats.cross_device_ratio(), None);
    }
}
