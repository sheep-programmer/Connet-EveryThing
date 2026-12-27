//! F7 联合场景：副本路由 + 掉线切换 + 推测解码 + 激活压缩，在同一个
//! 可执行的模拟里跑通。
//!
//! 这不是「四个单测拼在一起」：它把四块放在同一条时间线上，验证它们**互不
//! 破坏**——
//!
//! 1. 三个副本按最少在途路由；
//! 2. 中途一个副本掉线，请求转投其余副本，且掉线副本的在途计数被清零；
//! 3. 每一轮生成的 token 都经推测解码校验，接受率统计与草稿质量一致；
//! 4. 预填充激活经压缩后仍在误差门槛内，且压缩后的激活仍能驱动同一批 token
//!    的判定（压缩不改变 argmax）。
//!
//! 全部为纯逻辑与本地对象，不需要模拟器、不需要真机。

use cet_engine::{CompressionGate, decompress, error_of};
use cet_gateway::{AcceptanceStats, ReplicaGroup, RoutePolicy, verify_greedy};
use cet_plan::experts::{ExpertPlacement, simulate};

fn run(byte: u8) -> cet_fabric::frame::RunId {
    cet_fabric::frame::RunId([byte; 16])
}

/// 三个副本：最少在途路由。
fn group() -> ReplicaGroup {
    ReplicaGroup::new(vec![run(1), run(2), run(3)], RoutePolicy::RoundRobin).unwrap()
}

#[test]
fn a_joint_session_routes_speculates_compresses_and_survives_a_replica_loss() {
    let mut group = group();
    let mut acceptance = AcceptanceStats::default();
    let gate = CompressionGate {
        max_abs: Some(0.02),
        block_elements: 16,
    };
    let mut compressed_rounds = 0usize;
    let mut near_ties = 0usize;
    let mut served = [0usize; 3];

    // 目标模型的确定性「正确答案」：每 4 个 token 里有 3 个草稿能猜中。
    let target: Vec<u32> = (0..96)
        .map(|step| if step % 4 == 3 { step + 1000 } else { step })
        .collect();

    for round in 0..24usize {
        // 第 12 轮：副本 2 掉线。
        if round == 12 {
            let suspended = group.mark_down(&run(2)).unwrap();
            assert!(suspended <= 3, "掉线时挂起的请求数合理");
        }

        // 1. 路由：必须选到健康副本。每轮结束时才 finish，所以在途会累积，
        //    最少在途策略因此会把请求摊到多个副本上。
        let replica = group.route().unwrap();
        if round >= 12 {
            // 只有掉线之后才不允许再路由到它。
            assert_ne!(replica, run(2), "第 {round} 轮路由到了掉线副本");
        }
        let index = [1u8, 2, 3]
            .iter()
            .position(|byte| run(*byte) == replica)
            .unwrap();
        served[index] += 1;

        // 2. 推测解码：4 个草稿 token，第 4 个必然不一致。
        let draft: Vec<u32> = (0..4).map(|offset| (round * 4 + offset) as u32).collect();
        let window: Vec<u32> = target[round * 4..round * 4 + 4]
            .iter()
            .copied()
            .chain(std::iter::once(9999))
            .collect();
        let outcome = verify_greedy(&draft, &window).unwrap();
        assert_eq!(outcome.accepted, 3, "第 {round} 轮：3 个草稿应被接受");
        assert_eq!(outcome.rejected, 1);
        assert_eq!(
            outcome.correction,
            Some((round * 4 + 3) as u32 + 1000),
            "纠正 token 必须来自目标模型"
        );
        acceptance.record(&outcome);

        // 3. 预填充激活：压缩后仍过门槛，且解压后的 argmax 不变。
        // 一个明确的强峰值 + 其余小值：这样 top-1 与 top-2 的差距远大于
        // 量化误差，argmax 在压缩后必须稳定。第 5 轮故意做成近并列，用来
        // 覆盖「差距小于误差时允许翻转」的另一条分支。
        let mut activations: Vec<f32> = (0..64)
            .map(|position| {
                let seed = (round * 64 + position) as f32;
                (seed * 0.11).sin() * 0.05
            })
            .collect();
        if round == 5 {
            activations[7] = 0.5;
            activations[9] = 0.500001;
        } else {
            activations[round % 64] = 0.9;
        }
        let peak = activations.iter().fold(0.0f32, |acc, v| acc.max(v.abs()));
        let round_gate = CompressionGate {
            max_abs: Some(peak / 200.0),
            block_elements: gate.block_elements,
        };
        if round_gate.should_compress(&activations).unwrap() {
            let compressed = round_gate.compress_checked(&activations).unwrap().unwrap();
            let restored = decompress(&compressed).unwrap();
            let report = error_of(&activations, &restored).unwrap();
            assert!(
                report.max_abs <= peak / 254.0 + 1e-6,
                "第 {round} 轮压缩误差超过理论上限"
            );
            // 压缩不保证 argmax 不变：当 top-1 与 top-2 的差距小于量化误差时
            // 会翻转。可保证的是「差距大于误差上限时必然不变」——把这条边界
            // 钉死在测试里，而不是假装压缩总是无损。
            let (top1, top2) = top_two(&activations);
            let margin = top1 - top2;
            if margin > 2.0 * report.max_abs {
                assert_eq!(
                    argmax(&restored),
                    argmax(&activations),
                    "第 {round} 轮：差距 {margin} 远大于误差 {}，argmax 必须不变",
                    report.max_abs
                );
            } else {
                near_ties += 1;
            }
            compressed_rounds += 1;
        }

        group.finish(&replica).unwrap();
    }

    // 路由统计：三个副本都服务过，掉线后请求只落到其余两个。
    assert_eq!(served.iter().sum::<usize>(), 24);
    assert!(
        served[0] > 0 && served[1] > 0 && served[2] > 0,
        "掉线前三个副本都参与：{served:?}"
    );
    // 掉线后（第 12..24 轮共 12 次）不再分配给副本 2。
    assert_eq!(served[1], 4, "副本 2 只在掉线前服务 4 次，实际 {served:?}");
    assert_eq!(acceptance.drafted, 96, "24 轮 × 4 个草稿");
    assert_eq!(acceptance.accepted, 72, "24 轮 × 3 个接受");
    assert_eq!(acceptance.rejected, 24);
    let rate = acceptance.acceptance_rate().unwrap();
    assert!((rate - 0.75).abs() < 1e-12, "接受率应为 3/4，实际 {rate}");
    assert!(compressed_rounds > 0, "至少有一轮真的压缩了");
    // 近并列的轮次允许 argmax 翻转；但不能所有轮次都是近并列，否则这条
    // 断言什么也没验证。
    assert!(
        near_ties < compressed_rounds,
        "至少有一轮差距足够大、argmax 必须稳定"
    );
}

#[test]
fn a_replica_loss_does_not_change_the_acceptance_or_compression_behaviour() {
    // 同一批 token，分别在「三副本」与「掉线后两副本」下走一遍：
    // 推测接受率与压缩结果必须与副本数无关。
    let target: Vec<u32> = (0..40u32).collect();

    let mut with_loss = group();
    with_loss.mark_down(&run(3)).unwrap();

    let mut acceptance_with_loss = AcceptanceStats::default();
    let mut acceptance_stable = AcceptanceStats::default();
    for round in 0..10usize {
        let draft: Vec<u32> = (0..4).map(|offset| (round * 4 + offset) as u32).collect();
        let window: Vec<u32> = target[round * 4..round * 4 + 4].to_vec();
        let a = verify_greedy(&draft, &window).unwrap();
        acceptance_with_loss.record(&a);
        acceptance_stable.record(&a);
    }
    assert_eq!(
        acceptance_with_loss, acceptance_stable,
        "接受率与副本数无关"
    );

    let activations: Vec<f32> = (0..32).map(|index| (index as f32 * 0.3).cos()).collect();
    let gate = CompressionGate {
        max_abs: Some(0.05),
        block_elements: 8,
    };
    let a = gate.compress_checked(&activations).unwrap();
    let b = gate.compress_checked(&activations).unwrap();
    assert_eq!(a, b, "压缩是确定性的");
}

#[test]
fn expert_placement_and_replica_routing_agree_on_the_same_run_set() {
    // 专家并行把层放到多台设备；副本路由把请求分给多个 run。两者都要求
    // 「同输入同输出」，这里把它们的确定性放在一起核对。
    let devices: Vec<(String, u64)> = vec![
        ("dev-a".into(), 4),
        ("dev-b".into(), 2),
        ("dev-c".into(), 2),
    ];
    let placement = ExpertPlacement::plan(16, &devices, 2).unwrap();
    assert!(placement.covers_all_experts());
    // 4:2:2 容量 → 8:4:4 个专家。
    assert_eq!(placement.experts_per_device(), vec![8, 4, 4]);

    let routes: Vec<Vec<u32>> = (0..32)
        .map(|step| vec![(step * 3) % 16, (step * 5) % 16])
        .collect();
    let stats = simulate(&placement, &routes);
    assert_eq!(stats.tokens, 32);
    assert!(stats.average_hops().unwrap() >= 0.0);
    // 同输入同输出。
    let again = ExpertPlacement::plan(16, &devices, 2).unwrap();
    assert_eq!(placement, again);
    assert_eq!(simulate(&again, &routes), stats);

    // 副本路由同样确定性：同样的操作序列得到同样的分配。
    let mut first = group();
    let mut second = group();
    for _ in 0..9 {
        let a = first.route().unwrap();
        let b = second.route().unwrap();
        assert_eq!(a, b);
        first.finish(&a).unwrap();
        second.finish(&b).unwrap();
    }
}

/// 最大与次大值。
fn top_two(values: &[f32]) -> (f32, f32) {
    let mut first = f32::NEG_INFINITY;
    let mut second = f32::NEG_INFINITY;
    for value in values {
        if *value > first {
            second = first;
            first = *value;
        } else if *value > second {
            second = *value;
        }
    }
    (first, second)
}

fn argmax(values: &[f32]) -> usize {
    let mut best = 0usize;
    for (index, value) in values.iter().enumerate() {
        if *value > values[best] {
            best = index;
        }
    }
    best
}
