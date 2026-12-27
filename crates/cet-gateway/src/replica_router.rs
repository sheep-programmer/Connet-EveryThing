//! 副本组与调度的接线（docs/18 §9、§13 F7）。
//!
//! `Scheduler` 的失败/恢复路径都是「单运行」的：掉线 → 暂停 → 重建 →
//! `recover_current`。`ReplicaGroup` 把一组运行编成一个副本组：请求按策略
//! 路由到一个健康运行，掉线的运行被摘除（其排队请求转投其余副本或在
//! 全部不可用时明确失败），恢复后重新参与路由。
//!
//! 这里只做**选择与转投决策**，不直接调 Scheduler——转投动作由调用方执行
//! （它持有 Scheduler 与重建流程）。因此这段逻辑可以纯模拟测试。

use cet_fabric::frame::RunId;

use crate::{GatewayError, MAX_REPLICAS, ReplicaSet, Result, RoutePolicy};

/// 一个副本组：N 个运行、一种策略、一份统计。`Clone` 产生独立副本
/// （目录读出一份给请求路径用，不影响注册表里的那份）。
#[derive(Debug, Clone)]
pub struct ReplicaGroup {
    runs: Vec<RunId>,
    replicas: ReplicaSet,
    policy: RoutePolicy,
    /// 每个副本「转投」掉请求的累计次数；掉线清零，用于运行视图。
    rerouted: Vec<u64>,
}

impl ReplicaGroup {
    pub fn new(runs: Vec<RunId>, policy: RoutePolicy) -> Result<Self> {
        if runs.is_empty() {
            return Err(GatewayError::Invalid("副本组不能为空".into()));
        }
        if runs.iter().any(|run| run.0 == [0u8; 16]) {
            return Err(GatewayError::Invalid("副本组里不能有零值运行 ID".into()));
        }
        let count = runs.len();
        let replicas = ReplicaSet::new(count)?;
        Ok(Self {
            runs,
            replicas,
            policy,
            rerouted: vec![0; count],
        })
    }

    pub fn len(&self) -> usize {
        self.runs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.runs.is_empty()
    }

    pub fn runs(&self) -> &[RunId] {
        &self.runs
    }

    pub fn policy(&self) -> RoutePolicy {
        self.policy
    }

    pub fn healthy_count(&self) -> usize {
        self.replicas.healthy_count()
    }

    /// 路由一个新请求：返回健康副本的运行 ID。
    /// 全部不可用时给出可读错误（调用方决定是否重试/失败）。
    pub fn route(&mut self) -> Result<RunId> {
        let index = self
            .replicas
            .route(self.policy)
            .ok_or_else(|| GatewayError::Retryable("所有副本都不可用，请稍后重试".into()))?;
        self.replicas.acquire(index)?;
        Ok(self.runs[index])
    }

    /// 一个请求结束（成功、失败或取消都算）。
    pub fn finish(&mut self, run: &RunId) -> Result<()> {
        let index = self.index_of(run)?;
        self.replicas.release(index);
        Ok(())
    }

    /// 副本掉线：摘除路由，返回它当时挂起的请求数（调用方负责转投）。
    /// 已掉线的副本重复报告不算新事件。
    pub fn mark_down(&mut self, run: &RunId) -> Result<usize> {
        let index = self.index_of(run)?;
        let suspended = self.replicas.inflight(index).unwrap_or(0) as usize;
        if self.replicas.mark_down(index) {
            self.rerouted[index] += suspended as u64;
        }
        Ok(if self.replicas.is_healthy(index) {
            0
        } else {
            suspended
        })
    }

    /// 副本恢复（重建完成）：重新参与路由。
    pub fn mark_up(&mut self, run: &RunId) -> Result<()> {
        let index = self.index_of(run)?;
        self.replicas.mark_up(index);
        Ok(())
    }

    /// 转投：把 `count` 个请求记到目标副本的在途计数上（用于把掉线副本的
    /// 排队请求平摊给其余副本之后，让最少在途策略继续平衡）。
    pub fn absorb(&mut self, run: &RunId, count: usize) -> Result<()> {
        let index = self.index_of(run)?;
        for _ in 0..count {
            self.replicas.acquire(index)?;
        }
        Ok(())
    }

    /// 累计转投数（运行视图用；掉线清零后从新事件重新累计）。
    pub fn rerouted(&self, run: &RunId) -> Result<u64> {
        Ok(self.rerouted[self.index_of(run)?])
    }

    /// 这个运行是否在组里（无论健康与否）。
    pub fn contains(&self, run: &RunId) -> bool {
        self.runs.iter().any(|item| item == run)
    }

    /// 加入一个新副本（publish 第二次调用同一模型时）。已存在时返回
    /// `false` 而不是报错——publish 幂等是合理预期。
    pub fn add_replica(&mut self, run: RunId) -> Result<bool> {
        if self.contains(&run) {
            return Ok(false);
        }
        if self.runs.len() >= MAX_REPLICAS {
            return Err(GatewayError::Invalid(format!(
                "副本数达到上限 {MAX_REPLICAS}"
            )));
        }
        self.runs.push(run);
        self.replicas.grow()?;
        self.rerouted.push(0);
        Ok(true)
    }

    /// 摘出一个副本（unpublish）。返回组里是否还有副本——调用方用它决定
    /// 是否清掉整个目录项。未知运行返回 `false`。
    pub fn remove_replica(&mut self, run: &RunId) -> bool {
        let Some(index) = self.runs.iter().position(|item| item == run) else {
            return false;
        };
        self.replicas.remove(index);
        self.runs.remove(index);
        self.rerouted.remove(index);
        !self.runs.is_empty()
    }

    fn index_of(&self, run: &RunId) -> Result<usize> {
        self.runs
            .iter()
            .position(|item| item == run)
            .ok_or_else(|| GatewayError::Invalid("运行不属于这个副本组".into()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(byte: u8) -> RunId {
        RunId([byte; 16])
    }

    #[test]
    fn routing_round_trips_between_the_replicas() {
        let mut group =
            ReplicaGroup::new(vec![run(1), run(2), run(3)], RoutePolicy::RoundRobin).unwrap();
        let first = group.route().unwrap();
        let second = group.route().unwrap();
        assert_ne!(first, second);
        group.finish(&first).unwrap();
        group.finish(&second).unwrap();
    }

    #[test]
    fn a_downed_replica_reports_its_suspended_requests_and_stops_receiving() {
        let mut group =
            ReplicaGroup::new(vec![run(1), run(2)], RoutePolicy::LeastInflight).unwrap();
        let a = group.route().unwrap();
        group.route().unwrap();
        let suspended = group.mark_down(&a).unwrap();
        assert_eq!(suspended, 1, "掉线时它挂着 1 个请求");
        // 掉线后路由只给另一个；a 的挂起计数已被清零。
        assert_ne!(group.route().unwrap(), a);
        assert_eq!(group.mark_down(&a).unwrap(), 0, "重复报告不算新事件");
        assert!(group.mark_up(&a).is_ok());
    }

    #[test]
    fn with_all_replicas_down_the_error_is_retryable_and_readable() {
        let mut group = ReplicaGroup::new(vec![run(1)], RoutePolicy::RoundRobin).unwrap();
        group.mark_down(&run(1)).unwrap();
        let error = group.route().unwrap_err().to_string();
        assert!(error.contains("所有副本都不可用"), "{error}");
    }

    #[test]
    fn rerouted_counts_are_reported_per_replica() {
        let mut group =
            ReplicaGroup::new(vec![run(1), run(2)], RoutePolicy::LeastInflight).unwrap();
        group.route().unwrap();
        group.route().unwrap();
        group.mark_down(&run(1)).unwrap();
        assert_eq!(group.rerouted(&run(1)).unwrap(), 1);
        assert_eq!(group.rerouted(&run(2)).unwrap(), 0);
    }

    #[test]
    fn absorb_moves_the_suspended_load_onto_survivors() {
        let mut group =
            ReplicaGroup::new(vec![run(1), run(2), run(3)], RoutePolicy::LeastInflight).unwrap();
        // 副本 1 掉线时挂着 2 个请求；平摊 1 个给副本 2。
        group.route().unwrap();
        group.route().unwrap();
        group.mark_down(&run(1)).unwrap();
        group.absorb(&run(2), 1).unwrap();
        assert_eq!(
            group.route().unwrap(),
            run(3),
            "副本 2 已多 1 个在途，应选 3"
        );
    }

    #[test]
    fn unknown_runs_and_empty_groups_are_refused() {
        let mut group = ReplicaGroup::new(vec![run(1)], RoutePolicy::RoundRobin).unwrap();
        assert!(group.finish(&run(9)).is_err());
        assert!(group.mark_down(&run(9)).is_err());
        assert!(ReplicaGroup::new(Vec::new(), RoutePolicy::RoundRobin).is_err());
        assert!(ReplicaGroup::new(vec![RunId([0; 16])], RoutePolicy::RoundRobin).is_err());
    }

    #[test]
    fn a_full_outage_and_recovery_cycle_keeps_serving() {
        let mut group = ReplicaGroup::new(vec![run(1), run(2)], RoutePolicy::RoundRobin).unwrap();
        // 全掉线 → 全恢复 → 继续轮流服务。
        group.mark_down(&run(1)).unwrap();
        group.mark_down(&run(2)).unwrap();
        assert!(group.route().is_err());
        group.mark_up(&run(1)).unwrap();
        group.mark_up(&run(2)).unwrap();
        assert!(group.route().is_ok());
    }
}
