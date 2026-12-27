use std::hint::black_box;
use std::thread;
use std::time::{Duration, Instant};

#[cfg(test)]
pub(crate) static TEST_BENCH_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Take the benchmark test lock. A test that failed while holding it poisons the mutex, which
/// would fail every later test for a reason that has nothing to do with them, so poisoning is
/// ignored: the lock only serialises timing-sensitive tests.
#[cfg(test)]
pub(crate) fn bench_lock() -> std::sync::MutexGuard<'static, ()> {
    TEST_BENCH_LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn memory_bandwidth_gbps(budget: Duration, available_bytes: u64) -> Option<f64> {
    if budget.is_zero() {
        return None;
    }
    let buffer_bytes = (available_bytes / 8 / 3).min(32 * 1024 * 1024);
    if buffer_bytes < 1024 * 1024 {
        return None;
    }
    let len = usize::try_from(buffer_bytes / 4).ok()?;
    let started = Instant::now();
    let deadline = started.checked_add(budget)?;
    let mut a = allocate(len, 0.0, deadline)?;
    let b = allocate(len, 1.0, deadline)?;
    let c = allocate(len, 2.0, deadline)?;
    let threads = thread_count().min(len);
    let chunk = len.div_ceil(threads);
    let mut round = || {
        thread::scope(|scope| {
            let mut workers = Vec::new();
            for ((a, b), c) in a
                .chunks_mut(chunk)
                .zip(b.chunks(chunk))
                .zip(c.chunks(chunk))
            {
                if Instant::now() >= deadline {
                    return false;
                }
                workers.push(scope.spawn(move || {
                    for i in 0..a.len() {
                        if i % 1024 == 0 && Instant::now() >= deadline {
                            return false;
                        }
                        a[i] = b[i] + 1.0001 * c[i];
                    }
                    black_box(a);
                    true
                }));
            }
            workers
                .into_iter()
                .all(|worker| worker.join().unwrap_or(false))
        })
    };

    if !round() {
        return None;
    }
    if started.elapsed() >= budget {
        return None;
    }
    let mut samples = vec![];
    loop {
        let before = Instant::now();
        let completed = round();
        let seconds = before.elapsed().as_secs_f64();
        if completed && seconds > 0.0 {
            let bytes = len as f64 * 16.0;
            samples.push(bytes / seconds / 1e9);
        }
        if !completed || started.elapsed() >= budget {
            break;
        }
    }
    median(samples)
}

pub fn f32_gflops(budget: Duration) -> Option<f64> {
    if budget.is_zero() {
        return None;
    }
    let started = Instant::now();
    let threads = thread_count();
    const ITERATIONS: usize = 16 * 1024;
    let deadline = started + budget;
    let round = || {
        thread::scope(|scope| {
            let mut workers = Vec::new();
            for thread_index in 0..threads {
                if Instant::now() >= deadline {
                    return false;
                }
                workers.push(scope.spawn(move || {
                    let mut acc = [0.0f32; 8];
                    for (i, value) in acc.iter_mut().enumerate() {
                        *value = (thread_index + i) as f32 + 0.5;
                    }
                    let multiplier = black_box(1.000001f32);
                    let addend = black_box(0.000001f32);
                    for iteration in 0..ITERATIONS {
                        if iteration % 64 == 0 && Instant::now() >= deadline {
                            return false;
                        }
                        for value in &mut acc {
                            *value = value.mul_add(multiplier, addend);
                        }
                    }
                    black_box(acc);
                    true
                }));
            }
            workers
                .into_iter()
                .all(|worker| worker.join().unwrap_or(false))
        })
    };

    if !round() {
        return None;
    }
    if started.elapsed() >= budget {
        return None;
    }
    let mut samples = vec![];
    loop {
        let before = Instant::now();
        let completed = round();
        let seconds = before.elapsed().as_secs_f64();
        if completed && seconds > 0.0 {
            let operations = (threads * ITERATIONS * 8 * 2) as f64;
            samples.push(operations / seconds / 1e9);
        }
        if !completed || started.elapsed() >= budget {
            break;
        }
    }
    median(samples)
}

fn allocate(len: usize, initial: f32, deadline: Instant) -> Option<Vec<f32>> {
    if Instant::now() >= deadline {
        return None;
    }
    let mut values = Vec::new();
    values.try_reserve_exact(len).ok()?;
    // Check while touching pages. Even a small probe budget must cover setup,
    // including the first write to each of the three buffers.
    while values.len() < len {
        if Instant::now() >= deadline {
            return None;
        }
        values.resize((values.len() + 16 * 1024).min(len), initial);
    }
    Some(values)
}

fn thread_count() -> usize {
    thread::available_parallelism()
        .map_or(1, usize::from)
        .min(8)
}

fn median(mut samples: Vec<f64>) -> Option<f64> {
    if samples.is_empty() {
        return None;
    }
    samples.sort_by(f64::total_cmp);
    Some(samples[samples.len() / 2])
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn buffer_setup_observes_deadlines_and_initializes_the_tail() {
        assert!(allocate(32, 1.0, Instant::now()).is_none());
        let size = 16 * 1024 + 1;
        let data = allocate(size, 2.0, Instant::now() + Duration::from_secs(1)).unwrap();
        assert_eq!(data.len(), size);
        assert!(data.iter().all(|&value| value == 2.0));
    }

    #[test]
    fn a_budget_consumed_by_warmup_does_not_start_a_measured_round() {
        let _guard = bench_lock();
        assert_eq!(
            memory_bandwidth_gbps(Duration::from_nanos(1), 8 * (1u64 << 30)),
            None
        );
        assert_eq!(f32_gflops(Duration::from_nanos(1)), None);
    }

    #[test]
    fn bandwidth_is_positive_and_within_budget() {
        let _guard = bench_lock();
        // Wall-clock bounds are at the mercy of the scheduler on a busy machine, so a run may
        // overshoot once or twice. A benchmark that really ignores its budget overshoots every time.
        let mut took = Vec::new();
        for _ in 0..3 {
            let started = Instant::now();
            let result = memory_bandwidth_gbps(Duration::from_millis(600), 8 * (1u64 << 30));
            assert!(result.is_none_or(|x| x > 0.1 && x.is_finite()));
            took.push(started.elapsed());
            if started.elapsed() < Duration::from_millis(900) {
                return;
            }
        }
        panic!("benchmark exceeded its budget in every attempt: {took:?}");
    }

    #[test]
    fn tiny_memory_skips_the_benchmark_instead_of_allocating() {
        let _guard = bench_lock();
        let started = Instant::now();
        assert_eq!(
            memory_bandwidth_gbps(Duration::from_millis(600), 4 * 1024 * 1024),
            None
        );
        assert!(started.elapsed() < Duration::from_millis(50));
    }

    #[test]
    fn repeated_runs_agree_within_25_percent() {
        let _guard = bench_lock();
        // Other processes change memory bandwidth between two runs, so a pair that disagrees is
        // measured again. A benchmark that is really unstable disagrees in every attempt.
        let mut pairs = Vec::new();
        for _ in 0..3 {
            let Some(first) = memory_bandwidth_gbps(Duration::from_millis(600), 8 * (1u64 << 30))
            else {
                return;
            };
            let Some(second) = memory_bandwidth_gbps(Duration::from_millis(600), 8 * (1u64 << 30))
            else {
                return;
            };
            if (0.75..=1.33).contains(&(first / second)) {
                return;
            }
            pairs.push((first, second));
        }
        panic!("runs never agreed within 25%: {pairs:?}");
    }

    #[test]
    fn cpu_profile_has_threads_and_the_arch_baseline() {
        let _guard = bench_lock();
        let profile = crate::probe_cpu(Duration::from_millis(30));
        assert!(profile.logical_threads >= 1);
        #[cfg(target_arch = "x86_64")]
        assert!(profile.features.iter().any(|f| f == "sse2"));
        #[cfg(target_arch = "aarch64")]
        assert!(profile.features.iter().any(|f| f == "neon"));
    }

    #[test]
    fn probe_mem_reports_total_at_least_available() {
        let _guard = bench_lock();
        let profile = crate::probe_mem(Duration::from_millis(30));
        assert!(profile.total_bytes >= profile.available_bytes);
        assert!(profile.total_bytes > 0);
    }
}
