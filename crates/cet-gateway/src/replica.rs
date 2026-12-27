//! 副本路由（docs/18 §13 F7）。
//!
//! 一个集群方案可以有多个副本；网关把请求分给可用的副本，副本掉线时把
//! 新请求转到其余副本，同时在后台重建。这里只做**选择与状态**，真正的
//! 重建由 Supervisor 负责——因此这段逻辑可以纯模拟测试。
//!
//! 两条规则是刻意的：
//!
//! - **未测量的东西不填 0**：没有可用副本时 `route` 返回 `None`，由调用方
//!   给出明确的失败，而不是随便挑一个「看起来在」的副本。
//! - **确定性**：同输入同输出，便于回归与审计；不使用随机数。

use crate::{GatewayError, Result};

/// 副本上限。超过就是配置错误，静默截断会让「哪些副本参与」变得不可见。
pub const MAX_REPLICAS: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoutePolicy {
    /// 轮流分配，忽略在途数。简单、可预测，适合长短请求混合度低的场景。
    RoundRobin,
    /// 选在途请求最少的；并列时取序号最小的，保证确定性。
    LeastInflight,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplicaSet {
    healthy: Vec<bool>,
    inflight: Vec<u32>,
    cursor: usize,
}

impl ReplicaSet {
    pub fn new(count: usize) -> Result<Self> {
        if count == 0 {
            return Err(GatewayError::Invalid("副本数必须大于零".into()));
        }
        if count > MAX_REPLICAS {
            return Err(GatewayError::Invalid(format!(
                "副本数 {count} 超过上限 {MAX_REPLICAS}"
            )));
        }
        Ok(Self {
            healthy: vec![true; count],
            inflight: vec![0; count],
            cursor: 0,
        })
    }

    pub fn len(&self) -> usize {
        self.healthy.len()
    }

    pub fn is_empty(&self) -> bool {
        self.healthy.is_empty()
    }

    pub fn healthy_count(&self) -> usize {
        self.healthy.iter().filter(|healthy| **healthy).count()
    }

    pub fn is_healthy(&self, index: usize) -> bool {
        self.healthy.get(index).copied().unwrap_or(false)
    }

    /// 选一个副本；全部不可用时返回 `None`（调用方必须给出明确失败）。
    pub fn route(&mut self, policy: RoutePolicy) -> Option<usize> {
        if self.healthy_count() == 0 {
            return None;
        }
        match policy {
            RoutePolicy::RoundRobin => {
                for _ in 0..self.len() {
                    let index = self.cursor % self.len();
                    self.cursor = (self.cursor + 1) % self.len();
                    if self.healthy[index] {
                        return Some(index);
                    }
                }
                None
            }
            RoutePolicy::LeastInflight => self
                .healthy
                .iter()
                .enumerate()
                .filter(|(_, healthy)| **healthy)
                .min_by_key(|(index, _)| (self.inflight[*index], *index))
                .map(|(index, _)| index),
        }
    }

    /// 记一个请求开始。索引越界或副本不健康都拒绝——说明路由出了 bug，
    /// 不能把计数记到错误的副本上。
    pub fn acquire(&mut self, index: usize) -> Result<()> {
        match self.healthy.get(index).copied() {
            None => Err(GatewayError::Internal(format!("副本序号越界：{index}"))),
            Some(false) => Err(GatewayError::Internal(format!(
                "副本 {index} 不健康，不能分配请求"
            ))),
            Some(true) => {
                self.inflight[index] = self.inflight[index].saturating_add(1);
                Ok(())
            }
        }
    }

    /// 记一个请求结束。重复释放只记一次（饱和到 0），不 panic。
    pub fn release(&mut self, index: usize) {
        if let Some(count) = self.inflight.get_mut(index) {
            *count = count.saturating_sub(1);
        }
    }

    pub fn inflight(&self, index: usize) -> Option<u32> {
        self.inflight.get(index).copied()
    }

    /// 标记副本掉线：从轮转中摘除，并清零它的在途计数（在途请求已经有
    /// 明确失败或转投其他副本的路径）。返回之前是否健康。
    pub fn mark_down(&mut self, index: usize) -> bool {
        match self.healthy.get_mut(index) {
            Some(healthy) if *healthy => {
                *healthy = false;
                self.inflight[index] = 0;
                true
            }
            _ => false,
        }
    }

    /// 在尾部追加一个健康副本（副本组的动态扩容用）。
    pub fn grow(&mut self) -> Result<()> {
        let next = self.healthy.len();
        if next >= MAX_REPLICAS {
            return Err(GatewayError::Invalid(format!(
                "副本数达到上限 {MAX_REPLICAS}"
            )));
        }
        self.healthy.push(true);
        self.inflight.push(0);
        Ok(())
    }

    /// 摘除第 `index` 个副本（副本组的动态缩容用）；其余副本的序号前移。
    /// 越界静默忽略——调用方在锁外可能已经摘过了。
    pub fn remove(&mut self, index: usize) {
        if index < self.healthy.len() {
            self.healthy.remove(index);
            self.inflight.remove(index);
            if self.cursor >= self.healthy.len() && !self.healthy.is_empty() {
                self.cursor %= self.healthy.len();
            }
        }
    }

    /// 标记副本恢复。
    pub fn mark_up(&mut self, index: usize) -> bool {
        match self.healthy.get_mut(index) {
            Some(healthy) if !*healthy => {
                *healthy = true;
                true
            }
            _ => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_robin_cycles_through_healthy_replicas_only() {
        let mut set = ReplicaSet::new(3).unwrap();
        assert_eq!(set.route(RoutePolicy::RoundRobin), Some(0));
        assert_eq!(set.route(RoutePolicy::RoundRobin), Some(1));
        set.mark_down(2);
        assert_eq!(set.route(RoutePolicy::RoundRobin), Some(0));
        assert_eq!(set.route(RoutePolicy::RoundRobin), Some(1));
        set.mark_up(2);
        assert_eq!(set.route(RoutePolicy::RoundRobin), Some(2));
    }

    #[test]
    fn least_inflight_spreads_load_and_breaks_ties_by_index() {
        let mut set = ReplicaSet::new(3).unwrap();
        assert_eq!(set.route(RoutePolicy::LeastInflight), Some(0));
        set.acquire(0).unwrap();
        assert_eq!(set.route(RoutePolicy::LeastInflight), Some(1));
        set.acquire(1).unwrap();
        assert_eq!(set.route(RoutePolicy::LeastInflight), Some(2));
        set.acquire(2).unwrap();
        set.release(2);
        assert_eq!(set.route(RoutePolicy::LeastInflight), Some(2));
    }

    #[test]
    fn a_dead_replica_is_skipped_and_its_inflight_is_cleared() {
        let mut set = ReplicaSet::new(2).unwrap();
        set.acquire(0).unwrap();
        set.acquire(0).unwrap();
        assert_eq!(set.inflight(0), Some(2));
        assert!(set.mark_down(0));
        assert_eq!(set.inflight(0), Some(0), "掉线副本的在途计数必须清零");
        assert!(!set.mark_down(0), "重复标记不算新事件");
        assert_eq!(set.route(RoutePolicy::RoundRobin), Some(1));
        assert_eq!(set.route(RoutePolicy::LeastInflight), Some(1));
    }

    #[test]
    fn with_every_replica_down_routing_reports_none_instead_of_guessing() {
        let mut set = ReplicaSet::new(2).unwrap();
        set.mark_down(0);
        set.mark_down(1);
        assert_eq!(set.healthy_count(), 0);
        assert_eq!(set.route(RoutePolicy::RoundRobin), None);
        assert_eq!(set.route(RoutePolicy::LeastInflight), None);
    }

    #[test]
    fn acquiring_on_a_dead_or_missing_replica_is_an_error() {
        let mut set = ReplicaSet::new(2).unwrap();
        set.mark_down(1);
        assert!(set.acquire(1).is_err());
        assert!(set.acquire(9).is_err());
        // 释放越界只忽略，不 panic：调用方可能已经放弃了这条路径。
        set.release(9);
    }

    #[test]
    fn replica_counts_are_bounded_and_nonzero() {
        assert!(ReplicaSet::new(0).is_err());
        let error = ReplicaSet::new(MAX_REPLICAS + 1).unwrap_err().to_string();
        assert!(error.contains("超过上限"), "{error}");
        assert_eq!(ReplicaSet::new(MAX_REPLICAS).unwrap().len(), MAX_REPLICAS);
    }

    #[test]
    fn a_simulated_replica_loss_keeps_serving_on_the_rest() {
        // 4 个副本、轮转分配 40 个请求，中途坏掉一个：其余三个继续服务，
        // 总请求数不变，且没有请求落到掉线副本上。
        let mut set = ReplicaSet::new(4).unwrap();
        let mut served = [0usize; 4];
        for round in 0..40 {
            if round == 20 {
                assert!(set.mark_down(2));
            }
            let index = set.route(RoutePolicy::RoundRobin).unwrap();
            set.acquire(index).unwrap();
            served[index] += 1;
            set.release(index);
        }
        assert_eq!(served[2], 5, "掉线前每轮 5 次；掉线后不再分配");
        assert_eq!(served.iter().sum::<usize>(), 40, "不能丢请求");
        for index in [0, 1, 3] {
            assert!(served[index] >= 10, "副本 {index} 分到 {}", served[index]);
        }
    }

    #[test]
    fn concurrent_requests_spread_across_replicas() {
        // 同时挂起 6 个请求：最少在途策略必须把它们摊到 3 个副本上，
        // 而不是全压在 0 号。
        let mut set = ReplicaSet::new(3).unwrap();
        for _ in 0..6 {
            let index = set.route(RoutePolicy::LeastInflight).unwrap();
            set.acquire(index).unwrap();
        }
        for index in 0..3 {
            assert_eq!(set.inflight(index), Some(2), "副本 {index}");
        }
    }
}
