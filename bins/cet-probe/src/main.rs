//! 平台能力探针：打印本机屏幕采集与输入注入的真实状态，可选执行一次
//! 采集/注入，用于在真机上验证驱动是否真的可用。
//!
//! 只报告实测结果：探测失败就是失败，不打印「大概可用」。

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let display = cet_display::support();
    let input = cet_input::support();
    println!(
        "display: available={} driver={} reason={}",
        display.available, display.driver, display.reason
    );
    println!(
        "input:   available={} driver={} reason={}",
        input.available, input.driver, input.reason
    );

    let mut failed = false;
    if args.iter().any(|arg| arg == "--capture") {
        match cet_display::capture_frame(cet_display::DEFAULT_MAX_FRAME_BYTES) {
            Ok(frame) => println!(
                "capture: ok {}x{} {} {} bytes",
                frame.width,
                frame.height,
                frame.mime_type,
                frame.image.len()
            ),
            Err(error) => {
                println!("capture: failed {error:#}");
                failed = true;
            }
        }
    }
    // --tap 用屏幕中心；--tap-at X,Y 用归一化坐标（0..1）。
    let tap_at = args
        .iter()
        .position(|arg| arg == "--tap-at")
        .and_then(|index| args.get(index + 1))
        .and_then(|value| value.split_once(','))
        .and_then(|(x, y)| Some((x.parse::<f32>().ok()?, y.parse::<f32>().ok()?)));
    if tap_at.is_some() || args.iter().any(|arg| arg == "--tap") {
        let (x, y) = tap_at.unwrap_or((0.5, 0.5));
        let event = cet_api::InputEvent::MouseMove { x, y };
        match cet_input::inject(&[
            event,
            cet_api::InputEvent::MouseButton {
                button: cet_api::PointerButton::Left,
                pressed: true,
            },
        ]) {
            Ok(()) => println!("tap: ok at {x},{y}"),
            Err(error) => {
                println!("tap: failed {error:#}");
                failed = true;
            }
        }
    }
    if failed {
        return ExitCode::from(1);
    }
    ExitCode::SUCCESS
}
