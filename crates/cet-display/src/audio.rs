//! 声音采集（docs/06 §7）。
//!
//! 与屏幕帧同构：返回一段**有边界的音频片段**，不建立持续编码器，也不做
//! 实时推流。系统工具不可用、缺少授权或输出格式不符合预期时明确失败，不回退
//! 到静音数据——静音看起来像「成功但没声音」，比直接报错难查得多。
//!
//! 平台差异要说清楚：
//!
//! - **Android**：`tinycap` 直接走 ALSA 录音（需要 root 或 shell 身份）；
//!   普通应用应改用 `AudioRecord` / `MediaProjection`，那是 App 内 API，
//!   需要用户在系统对话框里显式授权，不属于这个命令行驱动。
//! - **macOS 13+**：ScreenCaptureKit 系统播放音频，要求已有屏幕录制授权。
//!   不打开输入设备；较早的 macOS 明确不支持系统播放采集。
//! - **Linux**：`arecord`（alsa-utils）。
//!
//! macOS 不采集麦克风，也不回退到输入设备或生成静音占位。

use anyhow::Result;
#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "android")))]
use anyhow::bail;
#[cfg(any(target_os = "linux", target_os = "android", test))]
use anyhow::{Context, bail, ensure};
#[cfg(any(target_os = "linux", target_os = "android"))]
use std::{
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

/// 单次采集的默认时长上限（秒）。再长会让请求占住运行时锁。
pub const MAX_SECONDS: u32 = 30;
/// 单次采集允许的最大字节数（30 秒 48kHz 立体声 16bit 约 5.5 MB）。
pub const MAX_AUDIO_BYTES: usize = 8 * 1024 * 1024;
/// 采集命令的宽限时间：请求时长 + 这么多秒仍未结束就杀掉。
#[cfg(any(target_os = "linux", target_os = "android"))]
const COMMAND_GRACE: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioSupport {
    pub available: bool,
    pub driver: String,
    pub reason: String,
}

/// 一段 PCM 音频。格式固定为 16 bit 小端、交错立体声——这是所有驱动都能
/// 直接产出的最小公共格式，调用方不需要按平台解析不同的容器。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioClip {
    pub sample_rate: u32,
    pub channels: u16,
    pub seconds: u32,
    /// little-endian 16-bit PCM，交错。
    pub pcm: Vec<u8>,
}

impl AudioClip {
    pub fn frames(&self) -> usize {
        let frame_bytes = usize::from(self.channels) * 2;
        self.pcm.len().checked_div(frame_bytes).unwrap_or(0)
    }

    /// 峰值绝对值（0..=32768）。用于「这段到底有没有声音」的判断。
    pub fn peak(&self) -> u32 {
        self.pcm
            .chunks_exact(2)
            .map(|pair| u32::from(i16::from_le_bytes([pair[0], pair[1]]).unsigned_abs()))
            .max()
            .unwrap_or(0)
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn command_in_path(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH")?
        .as_os_str()
        .to_str()?
        .split(if cfg!(windows) { ';' } else { ':' })
        .map(|dir| PathBuf::from(dir).join(name))
        .find(|path| path.is_file())
}

pub fn support() -> AudioSupport {
    if let Some(driver) = crate::platform::capture_driver() {
        return driver.audio_support();
    }
    #[cfg(target_os = "android")]
    {
        if command_in_path("tinycap").is_some() {
            return AudioSupport {
                available: true,
                driver: "android-tinycap".into(),
                reason:
                    "tinycap 需要 root 或 shell 身份；普通应用应改用 AudioRecord 或 MediaProjection"
                        .into(),
            };
        }
    }
    #[cfg(target_os = "linux")]
    {
        if command_in_path("arecord").is_some() {
            return AudioSupport {
                available: true,
                driver: "linux-arecord".into(),
                reason: "需要 PulseAudio/PipeWire 或 ALSA 的采集权限".into(),
            };
        }
    }
    #[cfg(target_os = "macos")]
    {
        macos_support()
    }
    #[cfg(not(target_os = "macos"))]
    AudioSupport {
        available: false,
        driver: "unavailable".into(),
        reason: "当前平台没有已验证的声音采集驱动".into(),
    }
}

pub fn capture(seconds: u32) -> Result<AudioClip> {
    anyhow::ensure!(
        (1..=MAX_SECONDS).contains(&seconds),
        "invalid audio duration"
    );
    if let Some(driver) = crate::platform::capture_driver() {
        let clip = driver.capture_audio(seconds)?;
        anyhow::ensure!(
            (8000..=192000).contains(&clip.sample_rate) && (1..=2).contains(&clip.channels),
            "invalid PCM format"
        );
        anyhow::ensure!(
            !clip.pcm.is_empty()
                && clip.pcm.len() <= MAX_AUDIO_BYTES
                && clip.pcm.len() % (usize::from(clip.channels) * 2) == 0,
            "invalid PCM length"
        );
        return Ok(clip);
    }
    native_capture(seconds)
}

/// 从一段 WAV 里取出 PCM 数据与格式。WAV 头可以是任意标准块顺序，
/// 这里只找 `fmt ` 与 `data` 两块——够用且不引入解析库。
#[cfg(any(target_os = "linux", target_os = "android", test))]
fn parse_wav(bytes: &[u8]) -> Result<(u32, u16, Vec<u8>)> {
    ensure!(
        bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WAVE",
        "录音输出不是 WAV"
    );
    let mut offset = 12usize;
    let mut format: Option<(u32, u16)> = None;
    while offset + 8 <= bytes.len() {
        let id = &bytes[offset..offset + 4];
        let size = u32::from_le_bytes([
            bytes[offset + 4],
            bytes[offset + 5],
            bytes[offset + 6],
            bytes[offset + 7],
        ]) as usize;
        let body = offset + 8;
        ensure!(
            body.checked_add(size).is_some_and(|end| end <= bytes.len()),
            "WAV 块长度越界"
        );
        match id {
            b"fmt " => {
                ensure!(size >= 16, "WAV fmt 块过短");
                let channels = u16::from_le_bytes([bytes[body + 2], bytes[body + 3]]);
                let rate = u32::from_le_bytes([
                    bytes[body + 4],
                    bytes[body + 5],
                    bytes[body + 6],
                    bytes[body + 7],
                ]);
                let bits = u16::from_le_bytes([bytes[body + 14], bytes[body + 15]]);
                ensure!(bits == 16, "只支持 16 bit PCM，实际 {bits} bit");
                ensure!(channels == 1 || channels == 2, "只支持 1 或 2 声道");
                ensure!((8000..=192_000).contains(&rate), "采样率超出范围");
                format = Some((rate, channels));
            }
            b"data" => {
                let (rate, channels) = format.context("WAV 的 data 块出现在 fmt 之前")?;
                let pcm = bytes[body..body + size].to_vec();
                return Ok((rate, channels, pcm));
            }
            _ => {}
        }
        // 块按偶数对齐。
        offset = body + size + (size & 1);
    }
    bail!("WAV 里没有 data 块")
}

#[cfg(target_os = "android")]
fn native_capture(seconds: u32) -> Result<AudioClip> {
    ensure!(
        (1..=MAX_SECONDS).contains(&seconds),
        "时长必须在 1..={MAX_SECONDS} 秒"
    );
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("capture.wav");
    let mut child = Command::new("tinycap")
        .arg(&path)
        .args(["-D", "0", "-d", "0", "-c", "2", "-r", "44100", "-b", "16"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("start tinycap")?;
    // tinycap 没有时长参数：录够时间就发 **SIGINT** 让它把 data 块长度补完。
    // 用 SIGKILL（`Child::kill`）会留下 44 字节的空 WAV——头在，数据长度是 0。
    let deadline = Instant::now() + Duration::from_secs(u64::from(seconds)) + COMMAND_GRACE;
    thread::sleep(Duration::from_secs(u64::from(seconds)));
    // 再等数据真正落盘：刚启动时 WAV 头已写、PCM 还没开始，这时发信号会得到
    // 一段 0 帧的「成功」录音。首次打开 ALSA 设备可能要一两秒，给到 5 秒。
    let settle = Instant::now() + Duration::from_secs(5);
    while Instant::now() < settle {
        if std::fs::metadata(&path)
            .map(|m| m.len() > 4096)
            .unwrap_or(false)
        {
            break;
        }
        thread::sleep(Duration::from_millis(50));
    }
    // 用系统的 `kill` 发 SIGINT（不引入 libc 依赖；Android/Linux/macOS 都有）。
    let _ = Command::new("kill")
        .args(["-INT", &child.id().to_string()])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    // 给它 2 秒收尾；仍不退出才强杀。
    let graceful = Instant::now() + Duration::from_secs(2);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < graceful => {
                thread::sleep(Duration::from_millis(20));
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break;
            }
        }
    }
    // 轮询等文件出现并稳定（tinycap 收到信号后才写尾部）。
    let mut last = 0u64;
    loop {
        let size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        if size > 44 && size == last {
            break;
        }
        last = size;
        if Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(50));
    }
    let bytes = std::fs::read(&path).context("read tinycap output")?;
    ensure!(!bytes.is_empty(), "tinycap 没有产出数据");
    ensure!(
        bytes.len() <= MAX_AUDIO_BYTES,
        "录音 {} 字节，超过上限 {MAX_AUDIO_BYTES}",
        bytes.len()
    );
    let (sample_rate, channels, pcm) = parse_wav(&bytes)?;
    ensure!(
        !pcm.is_empty(),
        "录音得到 0 帧：tinycap 还没开始采集就被停止了"
    );
    Ok(AudioClip {
        sample_rate,
        channels,
        seconds,
        pcm,
    })
}

#[cfg(target_os = "linux")]
fn native_capture(seconds: u32) -> Result<AudioClip> {
    ensure!(
        (1..=MAX_SECONDS).contains(&seconds),
        "时长必须在 1..={MAX_SECONDS} 秒"
    );
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("capture.wav");
    let mut child = Command::new("arecord")
        .args(["-q", "-f", "S16_LE", "-c", "2", "-r", "44100", "-d"])
        .arg(seconds.to_string())
        .arg(&path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("start arecord")?;
    let deadline = Instant::now() + Duration::from_secs(u64::from(seconds)) + COMMAND_GRACE;
    loop {
        if let Some(status) = child.try_wait()? {
            ensure!(status.success(), "arecord 退出状态 {status}");
            break;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("arecord 超时");
        }
        thread::sleep(Duration::from_millis(20));
    }
    let bytes = std::fs::read(&path).context("read arecord output")?;
    ensure!(!bytes.is_empty(), "arecord 没有产出数据");
    ensure!(
        bytes.len() <= MAX_AUDIO_BYTES,
        "录音 {} 字节，超过上限 {MAX_AUDIO_BYTES}",
        bytes.len()
    );
    let (sample_rate, channels, pcm) = parse_wav(&bytes)?;
    Ok(AudioClip {
        sample_rate,
        channels,
        seconds,
        pcm,
    })
}

#[cfg(target_os = "macos")]
fn native_capture(seconds: u32) -> Result<AudioClip> {
    anyhow::ensure!(
        (1..=MAX_SECONDS).contains(&seconds),
        "invalid audio duration"
    );
    let limit = (seconds as usize * 48_000 * 2 * 2).min(MAX_AUDIO_BYTES);
    let mut pcm = vec![0_u8; limit];
    let mut written = 0_usize;
    // Swift owns its async state, synchronously stops/detaches the output before
    // return, and copies bytes only on success. It never retains these pointers.
    let status = unsafe {
        cet_macos_audio_capture(
            seconds,
            pcm.as_mut_ptr(),
            pcm.len(),
            &mut written,
            (seconds + 5) * 1000,
        )
    };
    anyhow::ensure!(status == 0, "{}", macos_status_reason(status));
    anyhow::ensure!(
        written > 0 && written <= limit && written.is_multiple_of(4),
        "invalid macOS system PCM length"
    );
    anyhow::ensure!(crate::macos_screen_authorized(), "屏幕录制授权已撤销");
    pcm.truncate(written);
    Ok(AudioClip {
        sample_rate: 48_000,
        channels: 2,
        seconds,
        pcm,
    })
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn cet_macos_audio_support(reserved_timeout_ms: u32) -> i32;
    fn cet_macos_audio_capture(
        seconds: u32,
        output: *mut u8,
        capacity: usize,
        written: *mut usize,
        timeout_ms: u32,
    ) -> i32;
}

#[cfg(target_os = "macos")]
fn macos_support() -> AudioSupport {
    // Fast and thread-independent: version, current authorization, active displays.
    // SCK source discovery is deferred to capture. Do not cache permission results.
    // The native argument remains for ABI compatibility and is ignored.
    let status = unsafe { cet_macos_audio_support(0) };
    AudioSupport {
        available: status == 0,
        driver: "macos-screencapturekit".into(),
        reason: macos_status_reason(status).into(),
    }
}

#[cfg(target_os = "macos")]
fn macos_status_reason(status: i32) -> &'static str {
    match status {
        0 => "系统播放声音采集前置检查通过；实际采集时验证 ScreenCaptureKit 系统源",
        1 => "系统播放声音采集需要 macOS 13 或更新版本",
        2 => "系统播放声音采集未获屏幕录制授权或授权已撤销",
        3 => "没有活动显示器、可共享显示源或系统音频样本",
        4 => "ScreenCaptureKit 系统音频操作超时，已停止接收并请求停止采集",
        6 => "ScreenCaptureKit 同步采集必须在后台线程执行",
        7 => "无效的系统音频采集参数",
        8 => "ScreenCaptureKit 返回无效或不支持的 PCM",
        _ => "ScreenCaptureKit 系统音频源不可用",
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "android")))]
fn native_capture(_seconds: u32) -> Result<AudioClip> {
    bail!("声音采集在当前平台不可用")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_audio_never_advertises_an_input_device_as_system_playback() {
        let support = macos_support();
        assert!(
            !support.available || support.driver == "macos-screencapturekit",
            "available system playback must use ScreenCaptureKit: {support:?}"
        );
        assert!(!support.reason.contains("麦克风"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    #[ignore = "requires an authorized macOS 13+ worker and known system playback; parent owns acceptance"]
    fn macos_captures_real_system_playback_as_bounded_stereo_pcm() {
        let support = macos_support();
        assert!(support.available, "{}", support.reason);
        let clip = native_capture(1).expect("capture known system playback");
        assert_eq!(
            (clip.sample_rate, clip.channels, clip.seconds),
            (48_000, 2, 1)
        );
        assert!(clip.frames() > 0 && clip.frames() <= 48_000);
        assert_eq!(clip.pcm.len() % 4, 0);
        assert!(clip.pcm.len() <= MAX_AUDIO_BYTES);
        eprintln!(
            "MAC SYSTEM AUDIO: {} frames, peak {}",
            clip.frames(),
            clip.peak()
        );
        assert!(
            clip.peak() > 0,
            "play a known system signal during this test"
        );
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
    fn wav(rate: u32, channels: u16, samples: &[i16]) -> Vec<u8> {
        let data: Vec<u8> = samples.iter().flat_map(|s| s.to_le_bytes()).collect();
        let mut out = Vec::new();
        out.extend_from_slice(b"RIFF");
        out.extend_from_slice(&((36 + data.len()) as u32).to_le_bytes());
        out.extend_from_slice(b"WAVE");
        out.extend_from_slice(b"fmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&rate.to_le_bytes());
        out.extend_from_slice(&(rate * u32::from(channels) * 2).to_le_bytes());
        out.extend_from_slice(&(channels * 2).to_le_bytes());
        out.extend_from_slice(&16u16.to_le_bytes());
        out.extend_from_slice(b"data");
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&data);
        out
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
    #[test]
    fn a_valid_wav_yields_format_and_pcm() {
        let bytes = wav(44100, 2, &[0, 100, -100, 32767]);
        let (rate, channels, pcm) = parse_wav(&bytes).unwrap();
        assert_eq!((rate, channels), (44100, 2));
        assert_eq!(pcm.len(), 8);
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
    #[test]
    fn malformed_wav_is_refused_not_silently_emptied() {
        assert!(parse_wav(b"not a wav at all").is_err());
        assert!(
            parse_wav(b"RIFF\x00\x00\x00\x00WAVE").is_err(),
            "没有 data 块"
        );
        // 声明了超出实际长度的 data 块。
        let mut bytes = wav(44100, 1, &[0, 1]);
        let len = bytes.len();
        bytes[len - 8..len - 4].copy_from_slice(&9999u32.to_le_bytes());
        assert!(parse_wav(&bytes).is_err());
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "android"))]
    #[test]
    fn only_sixteen_bit_pcm_is_accepted() {
        let mut bytes = wav(44100, 2, &[0, 0]);
        // bits per sample 在 fmt 块偏移 22。
        bytes[22..24].copy_from_slice(&8u16.to_le_bytes());
        assert!(parse_wav(&bytes).is_err(), "8 bit 必须拒绝");
    }

    #[test]
    fn peak_reports_silence_and_signal_honestly() {
        let silent = AudioClip {
            sample_rate: 44100,
            channels: 2,
            seconds: 1,
            pcm: vec![0; 16],
        };
        assert_eq!(silent.peak(), 0);
        assert_eq!(silent.frames(), 4);
        let loud = AudioClip {
            sample_rate: 44100,
            channels: 2,
            seconds: 1,
            pcm: 0i16
                .to_le_bytes()
                .into_iter()
                .chain((-32768i16).to_le_bytes())
                .collect(),
        };
        assert_eq!(loud.peak(), 32768);
    }

    #[test]
    fn the_seconds_bound_is_enforced_before_spawning() {
        // 0 秒与超过上限都必须在启动子进程之前被拒。
        assert!(capture(0).is_err());
        assert!(capture(MAX_SECONDS + 1).is_err());
    }
}
