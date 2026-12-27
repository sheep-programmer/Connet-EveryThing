use anyhow::{Context, bail};
use std::io::Read;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

pub trait CommandRunner: Send + Sync {
    fn run(&self, program: &str, args: &[&str], timeout: Duration) -> anyhow::Result<String>;
}

pub struct SystemRunner {
    pub timeout: Duration,
    pub max_output: usize,
}

impl Default for SystemRunner {
    fn default() -> Self {
        Self {
            timeout: Duration::from_secs(3),
            max_output: 64 * 1024,
        }
    }
}

impl CommandRunner for SystemRunner {
    fn run(&self, program: &str, args: &[&str], timeout: Duration) -> anyhow::Result<String> {
        let timeout = self.timeout.min(timeout);
        let mut child = Command::new(program)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .with_context(|| format!("无法启动命令 {program}"))?;
        let stdout = child.stdout.take().context("无法读取命令输出")?;
        let limit = self.max_output;
        let (tx, rx) = mpsc::sync_channel(1);
        thread::spawn(move || {
            let mut bytes = Vec::with_capacity(limit.min(64 * 1024));
            let result = stdout.take(limit as u64).read_to_end(&mut bytes);
            let _ = tx.send(result.map(|_| bytes));
        });

        let deadline = Instant::now() + timeout;
        let mut output = None;
        loop {
            if output.is_none() {
                match rx.try_recv() {
                    Ok(Ok(bytes)) => {
                        let reached_limit = bytes.len() == limit;
                        if reached_limit {
                            if child.try_wait()?.is_none() {
                                child.kill()?;
                                child.wait()?;
                            }
                            return Ok(truncate_utf8(bytes, limit));
                        }
                        output = Some(bytes);
                    }
                    Ok(Err(error)) => {
                        let _ = child.kill();
                        let _ = child.wait();
                        return Err(error).context("读取命令输出失败");
                    }
                    Err(mpsc::TryRecvError::Disconnected) => {
                        let _ = child.kill();
                        let _ = child.wait();
                        bail!("命令输出读取线程意外退出");
                    }
                    Err(mpsc::TryRecvError::Empty) => {}
                }
            }

            if let Some(status) = child.try_wait()? {
                if let Some(bytes) = output {
                    if !status.success() {
                        bail!("命令 {program} 退出失败：{status}");
                    }
                    return Ok(truncate_utf8(bytes, limit));
                }
                let remaining = deadline.saturating_duration_since(Instant::now());
                match rx.recv_timeout(remaining.min(Duration::from_millis(50))) {
                    // Reaching the limit is our own doing: the reader closed the pipe and the child
                    // may have stopped on SIGPIPE before the result arrived. That is not a failure.
                    Ok(Ok(bytes)) if status.success() || bytes.len() == limit => {
                        return Ok(truncate_utf8(bytes, limit));
                    }
                    Ok(Err(error)) => return Err(error).context("读取命令输出失败"),
                    _ if !status.success() => bail!("命令 {program} 退出失败：{status}"),
                    _ => {}
                }
            }

            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                bail!("命令 {program} 超过 {:?} 未结束", timeout);
            }
            thread::sleep(Duration::from_millis(5));
        }
    }
}

fn truncate_utf8(bytes: Vec<u8>, limit: usize) -> String {
    let mut text = String::from_utf8_lossy(&bytes).into_owned();
    if text.len() > limit {
        let mut end = limit;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    #[cfg(unix)]
    use std::time::Instant;

    #[cfg(unix)]
    #[test]
    fn captures_stdout() {
        let output = SystemRunner::default()
            .run("/bin/echo", &["hi"], Duration::from_secs(3))
            .unwrap();
        assert_eq!(output, "hi\n");
    }

    #[test]
    fn missing_program_is_an_error() {
        let result =
            SystemRunner::default().run("/definitely/not/a/program", &[], Duration::from_secs(3));
        assert!(result.is_err());
    }

    #[cfg(unix)]
    #[test]
    fn a_hanging_command_is_killed_at_the_timeout() {
        let runner = SystemRunner {
            timeout: Duration::from_millis(200),
            max_output: 64 * 1024,
        };
        let started = Instant::now();
        let result = runner.run("/bin/sleep", &["30"], Duration::from_secs(3));
        assert!(result.is_err());
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[cfg(unix)]
    #[test]
    fn huge_output_is_truncated_not_buffered_without_bound() {
        let runner = SystemRunner {
            timeout: Duration::from_secs(2),
            max_output: 1024,
        };
        let started = Instant::now();
        let output = runner
            .run("/usr/bin/yes", &[], Duration::from_secs(3))
            .unwrap();
        assert!(started.elapsed() < Duration::from_secs(2));
        assert!(output.len() <= 1024);
        assert_eq!(output.len(), 1024);
    }

    #[cfg(unix)]
    #[test]
    fn nonzero_exit_is_an_error() {
        assert!(
            SystemRunner::default()
                .run("/usr/bin/false", &[], Duration::from_secs(3))
                .is_err()
        );
    }
}
