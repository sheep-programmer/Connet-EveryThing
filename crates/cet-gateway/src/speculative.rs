//! 推测解码的接受逻辑（docs/18 §13 F7）。
//!
//! 本模块只做**判定与统计**，不做推理：草稿模型给出 `draft`，目标模型在同样
//! 位置给出 `target`，判定接受多少、第一个不一致处用什么纠正。这样这段
//! 逻辑可以脱离任何后端做穷举式模拟测试——F7 的验收项就是「接受率逻辑的
//! 模拟测试」。
//!
//! 贪心解码的判定是确定的：逐 token 比较，遇到第一个不同就停，并在那里
//! 用目标模型的 token 纠正；草稿全部命中时，目标模型位置足够则再取一个
//! token 作为本轮产出。

use crate::{GatewayError, Result};

/// 一轮允许的最大草稿长度。越长越省时间，但校验与回滚成本也越高。
pub const MAX_DRAFT_TOKENS: usize = 8;

/// 一轮推测的判定结果。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SpeculationOutcome {
    /// 被接受的草稿 token 数（连续的、与目标一致的个数）。
    pub accepted: usize,
    /// 第一个不一致处应使用的目标 token（目标模型没给出时为 None）。
    pub correction: Option<u32>,
    /// 因不一致而被丢弃的草稿 token 数。
    pub rejected: usize,
}

impl SpeculationOutcome {
    /// 本轮实际产出的 token 数：接受的草稿 + 纠正 token。
    pub fn emitted(&self) -> usize {
        self.accepted + usize::from(self.correction.is_some())
    }
}

/// 贪心解码下的一轮校验。`target` 至少要覆盖 `draft` 的长度才能判定
/// 全部命中（需要多一位时由调用方多给一位）。
pub fn verify_greedy(draft: &[u32], target: &[u32]) -> Result<SpeculationOutcome> {
    if draft.is_empty() {
        return Err(GatewayError::Invalid("草稿不能为空".into()));
    }
    if draft.len() > MAX_DRAFT_TOKENS {
        return Err(GatewayError::Invalid(format!(
            "草稿长度 {} 超过上限 {MAX_DRAFT_TOKENS}",
            draft.len()
        )));
    }
    if target.is_empty() {
        return Err(GatewayError::Invalid("目标模型没有给出 token".into()));
    }
    let mut accepted = 0usize;
    for (position, drafted) in draft.iter().enumerate() {
        match target.get(position) {
            Some(target) if target == drafted => accepted += 1,
            Some(target) => {
                return Ok(SpeculationOutcome {
                    accepted,
                    correction: Some(*target),
                    rejected: draft.len() - accepted,
                });
            }
            None => {
                // 目标模型没有在这个位置给出 token：已接受的部分作数，
                // 不凭空补一个纠正 token。
                return Ok(SpeculationOutcome {
                    accepted,
                    correction: None,
                    rejected: draft.len() - accepted,
                });
            }
        }
    }
    // 草稿全部命中：多取一位（目标模型恰好给到时）。
    Ok(SpeculationOutcome {
        accepted,
        correction: target.get(draft.len()).copied(),
        rejected: 0,
    })
}

/// 接受率统计。累计值来自真实运行，未测量时是 `None` 而不是 0。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct AcceptanceStats {
    pub drafted: u64,
    pub accepted: u64,
    /// 因不一致丢弃的草稿数。
    pub rejected: u64,
}

impl AcceptanceStats {
    pub fn record(&mut self, outcome: &SpeculationOutcome) {
        self.drafted += (outcome.accepted + outcome.rejected) as u64;
        self.accepted += outcome.accepted as u64;
        self.rejected += outcome.rejected as u64;
    }

    /// 接受率；一轮都没跑过时返回 `None`（界面显示「未测量」）。
    pub fn acceptance_rate(&self) -> Option<f64> {
        if self.drafted == 0 {
            return None;
        }
        Some(self.accepted as f64 / self.drafted as f64)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_full_hit_takes_one_more_token_from_the_target() {
        let outcome = verify_greedy(&[1, 2, 3], &[1, 2, 3, 9]).unwrap();
        assert_eq!(
            outcome,
            SpeculationOutcome {
                accepted: 3,
                correction: Some(9),
                rejected: 0
            }
        );
        assert_eq!(outcome.emitted(), 4);
    }

    #[test]
    fn a_full_hit_without_a_following_token_still_counts_the_draft() {
        let outcome = verify_greedy(&[1, 2], &[1, 2]).unwrap();
        assert_eq!(outcome.accepted, 2);
        assert_eq!(outcome.correction, None);
        assert_eq!(outcome.emitted(), 2);
    }

    #[test]
    fn the_first_mismatch_stops_and_is_corrected() {
        let outcome = verify_greedy(&[1, 2, 3, 4], &[1, 2, 7, 8]).unwrap();
        assert_eq!(outcome.accepted, 2);
        assert_eq!(outcome.correction, Some(7));
        assert_eq!(outcome.rejected, 2);
        // 草稿越往后不一致，浪费越多；这里把「浪费」写死成可回归的数字。
        assert_eq!(outcome.emitted(), 3);
    }

    #[test]
    fn an_immediate_mismatch_costs_only_one_token() {
        let outcome = verify_greedy(&[5, 6], &[9, 5]).unwrap();
        assert_eq!(outcome.accepted, 0);
        assert_eq!(outcome.correction, Some(9));
        assert_eq!(outcome.rejected, 2);
    }

    #[test]
    fn a_short_target_accepts_what_it_can_and_does_not_invent() {
        let outcome = verify_greedy(&[1, 2, 3], &[1, 2]).unwrap();
        assert_eq!(outcome.accepted, 2);
        assert_eq!(outcome.correction, None);
        assert_eq!(outcome.rejected, 1);
    }

    #[test]
    fn invalid_inputs_are_refused() {
        assert!(verify_greedy(&[], &[1]).is_err());
        assert!(verify_greedy(&[1], &[]).is_err());
        let too_long = vec![0u32; MAX_DRAFT_TOKENS + 1];
        let error = verify_greedy(&too_long, &too_long).unwrap_err().to_string();
        assert!(error.contains("超过上限"), "{error}");
    }

    #[test]
    fn the_acceptance_rate_is_unmeasured_before_any_round() {
        let mut stats = AcceptanceStats::default();
        assert_eq!(stats.acceptance_rate(), None, "没跑过就是未测量，不是 0");
        stats.record(&verify_greedy(&[1, 2], &[1, 9]).unwrap());
        stats.record(&verify_greedy(&[3], &[3, 4]).unwrap());
        // 第一轮：接受 1、丢弃 1；第二轮：接受 1、丢弃 0。
        assert_eq!(stats.drafted, 3);
        assert_eq!(stats.accepted, 2);
        assert_eq!(stats.rejected, 1);
        let rate = stats.acceptance_rate().unwrap();
        assert!((rate - 2.0 / 3.0).abs() < 1e-12);
    }

    #[test]
    fn a_simulated_session_stays_consistent_with_the_draft_it_was_given() {
        // 模拟一段确定性「草稿质量」：草稿每 3 个 token 对 2 个。
        let mut stats = AcceptanceStats::default();
        let mut target = Vec::new();
        for step in 0..24u32 {
            if step % 3 == 2 {
                target.push(step + 100);
            } else {
                target.push(step);
            }
        }
        for round in 0..8usize {
            let draft: Vec<u32> = (0..3).map(|offset| (round * 3 + offset) as u32).collect();
            let window: Vec<u32> = target[round * 3..round * 3 + 3]
                .iter()
                .copied()
                .chain(std::iter::once(255))
                .collect();
            let outcome = verify_greedy(&draft, &window).unwrap();
            stats.record(&outcome);
            // 每轮至多浪费 1 个草稿 token：第 3 个必然不一致。
            assert_eq!(outcome.accepted, 2);
            assert_eq!(outcome.rejected, 1);
            assert_eq!(outcome.correction, Some((round * 3 + 2) as u32 + 100));
        }
        let rate = stats.acceptance_rate().unwrap();
        assert!((rate - 2.0 / 3.0).abs() < 1e-12);
        assert_eq!(stats.drafted, 24);
    }
}
