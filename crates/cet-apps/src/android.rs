//! Android driver: installed apps from `pm`, launch through `am start`, the
//! accessibility tree from `uiautomator dump`, and actions through `input`.
//!
//! 与 macOS/Linux 的区别要说清楚：`uiautomator dump` 是**测试工具**，它把
//! 当前窗口序列化成 XML，不是无障碍服务的实时树。因此：
//!
//! - 它只能看到**当前前台**窗口，`ui_tree(bundle)` 会核对前台包名，不匹配
//!   就明确报错，而不是把别的应用的树当成目标应用；
//! - 元素的 `id` 是 XML 里的路径（`0.2.1`），与 macOS 的索引路径同构，所以
//!   共享的「角色/名字变了就不许操作」规则照常生效；
//! - 需要 root 或 shell 身份（`uiautomator` 与 `input` 都是系统工具）。
//!
//! 普通应用要走 AccessibilityService：那是 App 内 API，需要用户在系统设置
//! 里手动开启，不属于这个命令行驱动——这里如实报告不可用，不假装。

// 非 Android 目标下这个模块只为 `test` 编译：XML 编号与坐标解析是纯函数，
// 要在开发机上就能回归；调用系统命令的那部分只在设备上有意义。
#![cfg_attr(not(target_os = "android"), allow(dead_code))]

use crate::{AppEntry, AppInventory, UiAction, UiElement, UiTarget, UiTree};
use anyhow::{Context, Result, bail, ensure};
use std::{
    io::Read,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

/// 单条系统命令的上限。`dumpsys window` 在真机上可能十几秒（窗口很多），
/// 而 `uiautomator dump` 本身也要 2-3 秒，所以给到 20 秒。
const COMMAND_DEADLINE: Duration = Duration::from_secs(20);
/// 一次 dump 的 XML 上限，防止异常输出撑爆内存。
const MAX_DUMP_BYTES: usize = 4 * 1024 * 1024;
/// 读日志时最多看缓冲区最后这么多行。`logcat -d` 全量常有几 MB，既慢又
/// 撞输出上限，而调用方本来只要最近的若干条。
const LOG_TAIL_LINES: usize = 4000;

fn run(args: &[&str]) -> Result<String> {
    let mut child = Command::new(args[0])
        .args(&args[1..])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .with_context(|| format!("start {}", args.join(" ")))?;
    // **必须并发读 stdout**：管道缓冲区只有约 64 KB，边等进程退出边不读，
    // 输出一多子进程就卡在写管道上永远不退出，最后变成「超时」——而它其实
    // 只是在等我们读走数据（`logcat -d` 一次能有几 MB）。
    let mut stdout = child.stdout.take().context("capture stdout")?;
    let reader = std::thread::spawn(move || {
        let mut buffer = Vec::new();
        let mut total = 0usize;
        let mut chunk = [0u8; 32 * 1024];
        loop {
            match stdout.read(&mut chunk) {
                Ok(0) => break,
                Ok(read) => {
                    total += read;
                    // 只保留上限内的内容，但**必须继续读**：中途关闭管道会让
                    // 子进程收到 SIGPIPE 而失败（`logcat` 会直接报 signal 13）。
                    if buffer.len() < MAX_DUMP_BYTES {
                        let keep = (MAX_DUMP_BYTES - buffer.len()).min(read);
                        buffer.extend_from_slice(&chunk[..keep]);
                    }
                }
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        (buffer, total)
    });
    let deadline = Instant::now() + COMMAND_DEADLINE;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            // 读线程会因管道关闭而结束；join 以免泄漏。
            let _ = reader.join();
            bail!("{} timed out", args.join(" "));
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    let (output, total) = reader.join().unwrap_or_default();
    ensure!(status.success(), "{} exited with {status}", args.join(" "));
    ensure!(
        total <= MAX_DUMP_BYTES,
        "{} output too large ({} bytes)",
        args.join(" "),
        total
    );
    Ok(String::from_utf8_lossy(&output).into_owned())
}

pub(super) fn inventory() -> AppInventory {
    // 只列用户安装的应用：系统应用几百个，对「让 AI 操作某个应用」没有帮助。
    match run(&["pm", "list", "packages", "-3"]) {
        Ok(text) => {
            let mut apps: Vec<AppEntry> = text
                .lines()
                .filter_map(|line| line.trim().strip_prefix("package:"))
                .map(|id| AppEntry {
                    bundle_id: id.to_owned(),
                    name: id.to_owned(),
                    version: String::new(),
                    path: String::new(),
                })
                .take(crate::MAX_APPS)
                .collect();
            apps.sort_by(|a, b| a.bundle_id.cmp(&b.bundle_id));
            AppInventory {
                supported: true,
                reason: "通过 pm 列出已安装应用；名称使用包名".into(),
                accessibility_trusted: true,
                apps,
            }
        }
        Err(error) => AppInventory {
            supported: false,
            reason: format!("无法读取应用清单：{error:#}"),
            accessibility_trusted: false,
            apps: Vec::new(),
        },
    }
}

pub(super) fn launch(bundle_id: &str) -> Result<()> {
    crate::validate_bundle_id(bundle_id)?;
    // 先解析启动 Activity，再用 `am start` 启动。
    // 不用 `monkey`：它在正常完成时也返回 251，无法区分成功与失败。
    let resolved = run(&["cmd", "package", "resolve-activity", "--brief", bundle_id])?;
    let activity = resolved
        .lines()
        .map(str::trim)
        .rfind(|line| line.contains('/'))
        .with_context(|| format!("应用 {bundle_id} 没有可启动的入口"))?;
    ensure!(
        activity.starts_with(bundle_id),
        "解析到的 Activity 不属于目标应用：{activity}"
    );
    run(&["am", "start", "-n", activity])?;
    Ok(())
}

pub(super) fn front_app() -> Result<super::FrontApp> {
    // `dumpsys window` 的 mCurrentFocus 行形如
    //   mCurrentFocus=Window{9eeb3c6 u0 com.mobilegh/com.mobilegh.MainActivity}
    // `dumpsys window` 是全量窗口状态，`dumpsys window windows` 反而不含
    // mCurrentFocus；用 shell 侧 grep 把输出压到一行，避免把几 MB 文本搬回进程。
    let output = run(&["sh", "-c", "dumpsys window | grep -m1 mCurrentFocus"])?;
    let line = output
        .lines()
        .find(|line| line.contains("mCurrentFocus="))
        .context("dumpsys 没有报告前台窗口")?;
    let window = line
        .split("mCurrentFocus=")
        .nth(1)
        .context("前台窗口格式异常")?
        .trim()
        .to_owned();
    // 形如 `Window{165116 u0 dev.cet.cet_app/dev.cet.cet_app.MainActivity}`：
    // 包名是**最后一个** `/` 之前那段（前面还有窗口哈希与用户 id）。
    let package = window
        .split('/')
        .next()
        .and_then(|head| head.split_whitespace().next_back())
        .context("前台窗口里没有包名")?
        .trim()
        .to_owned();
    ensure!(!package.is_empty(), "前台包名为空");
    let sensitive = crate::is_sensitive(&package);
    Ok(super::FrontApp {
        bundle_id: package.clone(),
        name: package,
        sensitive,
    })
}

/// dump 一次当前窗口，返回 XML 文本。
fn dump() -> Result<String> {
    let path = "/data/local/tmp/cet-ui-dump.xml";
    run(&["uiautomator", "dump", path])?;
    run(&["cat", path])
}

pub(super) fn ui_tree(bundle_id: &str) -> Result<UiTree> {
    crate::validate_bundle_id(bundle_id)?;
    let front = front_app()?;
    // dump 只能拿到前台窗口：目标应用不在前台时必须报错，不能把别人的树
    // 当成它的交出去。
    ensure!(
        front.bundle_id == bundle_id,
        "目标应用 {bundle_id} 不在前台（当前是 {}）；请先启动它",
        front.bundle_id
    );
    let xml = dump()?;
    let elements = parse_dump(&xml, crate::MAX_TREE_NODES)?;
    Ok(UiTree {
        bundle_id: bundle_id.to_owned(),
        window: Some(front.name),
        truncated: elements.len() >= crate::MAX_TREE_NODES,
        elements,
    })
}

/// 遍历 uiautomator 的 XML，按**节点索引路径**逐个交出 `(path, tag)`。
///
/// 编号规则只有这一处，`parse_dump` 与 `center_in` 都用它，两者不会各算一套。
///
/// 关键点：兄弟序号必须在节点**关闭之后**才递增。早先的实现在打开节点时就
/// 递增父层的计数，于是子节点的路径前缀指向了**下一个**兄弟——界面上
/// 「Battery」这一行被报成了 `…1.5`（其实是 Storage 的槽位），按 Battery
/// 实际点开的是 Storage。路径必须嵌套在父节点的路径之下，`a.b.c` 的父路径
/// 才真的是 `a.b`。
///
/// `<hierarchy>` 只是 XML 外壳，不算一层：它的第一个子节点（根窗口）路径
/// 固定为 `0`，与 macOS/Linux 驱动的「根窗口 = 0」约定一致，也满足校验器
/// 「路径以 0 开头」的要求。根窗口没有兄弟，不参与兄弟计数。
fn walk(xml: &str) -> impl Iterator<Item = (String, &str)> {
    // 当前打开节点的索引路径。
    let mut path: Vec<usize> = Vec::new();
    // `next[d]` = 深度 d 上下一个兄弟要用的序号。
    let mut next: Vec<usize> = Vec::new();
    let mut offset = 0usize;
    std::iter::from_fn(move || {
        while let Some(start) = xml[offset..].find('<') {
            let begin = offset + start;
            let end = xml[begin..].find('>')?;
            let tag = &xml[begin + 1..begin + end];
            offset = begin + end + 1;
            // XML 声明与注释：`?>`/`-->` 里的 `>` 属于它们自己。
            if tag.starts_with('?') || tag.starts_with('!') {
                continue;
            }
            if tag.starts_with('/') {
                // 关闭节点：这时它才算「走过一个兄弟」。
                let Some(depth) = path.len().checked_sub(1) else {
                    // `</hierarchy>`：外壳不算一层，栈本来就空。
                    continue;
                };
                path.pop();
                if depth >= 1 {
                    if next.len() <= depth {
                        next.resize(depth + 1, 0);
                    }
                    next[depth] += 1;
                }
                continue;
            }
            if tag.starts_with("hierarchy") {
                continue;
            }
            let depth = path.len();
            let index = if depth == 0 {
                0
            } else {
                next.get(depth).copied().unwrap_or(0)
            };
            path.push(index);
            // 路径要在**关闭之前**算：自闭合节点同样有它自己的路径。
            let text = path
                .iter()
                .map(usize::to_string)
                .collect::<Vec<_>>()
                .join(".");
            if tag.ends_with('/') {
                // 自闭合节点没有子节点，立刻关闭。
                path.pop();
                if depth >= 1 {
                    if next.len() <= depth {
                        next.resize(depth + 1, 0);
                    }
                    next[depth] += 1;
                }
            } else {
                // 进入新父节点：它的第一个孩子必须从 0 开始。不重置的话，
                // 子序号会从上一次同深度的兄弟沿用下来（真实 dump 里会直接
                // 错位到另一行）。
                if next.len() <= depth + 1 {
                    next.resize(depth + 2, 0);
                }
                next[depth + 1] = 0;
            }
            return Some((text, tag));
        }
        None
    })
}

/// 把 uiautomator 的 XML 摊平成元素列表，`id` 是**节点索引路径**。
///
/// 路径按 XML 里每个节点的子序号编号（无论该节点是否被输出为元素），这样
/// 同一个 id 唯一对应一个节点，`ui_act` 才能靠它找回坐标。
fn parse_dump(xml: &str, limit: usize) -> Result<Vec<UiElement>> {
    let mut elements = Vec::new();
    for (path, tag) in walk(xml) {
        if let Some(element) = element_from_tag(tag, &path)
            && elements.len() < limit
        {
            elements.push(element);
        }
    }
    Ok(elements)
}

fn attribute<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
    let needle = format!("{name}=\"");
    let start = tag.find(&needle)? + needle.len();
    let end = tag[start..].find('"')? + start;
    Some(&tag[start..end])
}

fn element_from_tag(tag: &str, path: &str) -> Option<UiElement> {
    let class = attribute(tag, "class")?;
    // 容器节点（FrameLayout 等）没有文字也没有点击语义，保留它们只会让树
    // 变得又长又没用；但它们的子节点仍然要按路径可达，所以路径照常编号。
    let text = attribute(tag, "text").unwrap_or("");
    let desc = attribute(tag, "content-desc").unwrap_or("");
    let clickable = attribute(tag, "clickable").unwrap_or("false") == "true";
    let checkable = attribute(tag, "checkable").unwrap_or("false") == "true";
    let editable = class.contains("EditText") || class.contains("AutoCompleteTextView");
    if text.is_empty() && desc.is_empty() && !clickable && !editable && !checkable {
        return None;
    }
    let password = attribute(tag, "password").unwrap_or("false") == "true";
    let role = if editable {
        "AXTextField"
    } else if clickable {
        "AXButton"
    } else if checkable {
        "AXCheckBox"
    } else {
        "AXStaticText"
    };
    let name = if !desc.is_empty() {
        Some(desc.to_owned())
    } else if !text.is_empty() {
        Some(text.to_owned())
    } else {
        None
    };
    Some(UiElement {
        id: path.to_owned(),
        role: role.to_owned(),
        name: name.map(|n| n.chars().take(crate::MAX_TEXT_CHARS).collect()),
        // 密码框永远不给值，与其它平台一致。
        value: if password || text.is_empty() {
            None
        } else {
            Some(text.chars().take(crate::MAX_TEXT_CHARS).collect())
        },
        secure: password,
        actions: if clickable {
            vec!["AXPress".to_owned()]
        } else {
            Vec::new()
        },
    })
}

pub(super) fn ui_act(target: &UiTarget, action: &UiAction) -> Result<()> {
    crate::validate_bundle_id(&target.bundle_id)?;
    let front = front_app()?;
    ensure!(
        front.bundle_id == target.bundle_id,
        "目标应用 {} 不在前台（当前是 {}）；请先启动它",
        target.bundle_id,
        front.bundle_id
    );
    // **只 dump 一次**：坐标与角色/名字必须来自同一份快照。分两次 dump 会
    // 让校验通过的元素和实际点击的坐标来自不同时刻的界面——中间只要界面
    // 变了，就会点到别的地方。
    let xml = dump()?;
    let elements = parse_dump(&xml, crate::MAX_TREE_NODES)?;
    let element = elements
        .iter()
        .find(|element| element.id == target.element)
        .context("元素已不在当前界面")?;
    ensure!(
        element.role == target.expect_role,
        "元素角色已变化（期望 {}，实际 {}）",
        target.expect_role,
        element.role
    );
    if let Some(expected) = &target.expect_name {
        ensure!(
            element.name.as_deref() == Some(expected.as_str()),
            "元素名称已变化"
        );
    }
    let (x, y) = center_in(&xml, &element.id)?;
    match action {
        UiAction::Press => {
            run(&["input", "tap", &x.to_string(), &y.to_string()])?;
            Ok(())
        }
        UiAction::SetText { text } => {
            ensure!(!element.secure, "不能写入密码框");
            run(&["input", "tap", &x.to_string(), &y.to_string()])?;
            run(&["input", "text", &text.replace(' ', "%s")])?;
            Ok(())
        }
    }
}

/// 元素中心点：按索引路径找到那个节点，读它的 `bounds="[x1,y1][x2,y2]"`。
///
/// 编号规则必须与 [`parse_dump`] 完全一致：`<hierarchy>` 不算一层，只有
/// 会输出成元素的节点才占用兄弟序号。
fn center_in(xml: &str, path: &str) -> Result<(u32, u32)> {
    // 路径必须能解析成索引序列，避免把 `1.x` 之类当成合法路径。
    ensure!(
        !path.is_empty()
            && path
                .split('.')
                .all(|part| !part.is_empty() && part.chars().all(|c| c.is_ascii_digit())),
        "元素路径格式无效"
    );
    for (current, tag) in walk(xml) {
        if current != path {
            continue;
        }
        let bounds = attribute(tag, "bounds").context("元素没有 bounds")?;
        let numbers: Vec<u32> = bounds
            .split(|c: char| !c.is_ascii_digit())
            .filter(|part| !part.is_empty())
            .filter_map(|part| part.parse().ok())
            .collect();
        ensure!(numbers.len() == 4, "bounds 格式异常：{bounds}");
        return Ok(((numbers[0] + numbers[2]) / 2, (numbers[1] + numbers[3]) / 2));
    }
    bail!("找不到元素的坐标")
}

pub(super) fn app_logs(bundle_id: &str, options: &super::LogOptions) -> Result<super::AppLogs> {
    crate::validate_bundle_id(bundle_id)?;
    // 不能直接 `logcat -d` 全量导：设备上的环形缓冲区常有几 MB，既慢又会撞上
    // 输出上限。有 pid 就按 pid 过滤（精确到进程），否则只读缓冲区尾部；
    // 两种情况都用 `-t` 限制行数，输出规模与耗时都可预期。
    let pid = run(&["pidof", bundle_id])
        .ok()
        .map(|text| text.trim().to_owned())
        .filter(|text| {
            !text.is_empty() && text.split_whitespace().all(|p| p.parse::<u32>().is_ok())
        });
    let tail = LOG_TAIL_LINES.to_string();
    let raw = match pid {
        Some(pid) => run(&["logcat", "-d", "-v", "time", "-t", &tail, "--pid", &pid])?,
        None => run(&["logcat", "-d", "-v", "time", "-t", &tail])?,
    };
    // 再按包名过一遍：`-t` 尾部里可能混着同进程组之外的输出。
    let filtered: String = raw
        .lines()
        .filter(|line| line.contains(bundle_id))
        .collect::<Vec<_>>()
        .join("\n");
    let (lines, truncated) = crate::logs::finish(&filtered, options);
    Ok(super::AppLogs {
        source: "android-logcat".into(),
        executable: bundle_id.to_owned(),
        lines,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const DUMP: &str = r#"<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" class="android.widget.FrameLayout" package="a.b" content-desc="" clickable="false" password="false"><node index="0" text="" class="android.widget.LinearLayout" content-desc="" clickable="false" password="false"><node index="0" text="核心启动失败" class="android.widget.TextView" content-desc="" clickable="false" password="false" bounds="[0,0][100,50]"/><node index="1" text="重试" class="android.widget.Button" content-desc="" clickable="true" password="false" bounds="[10,60][110,110]"/></node></node></hierarchy>"#;

    #[test]
    fn paths_start_at_zero_and_are_unique() {
        let elements = parse_dump(DUMP, 400).unwrap();
        assert!(!elements.is_empty());
        for element in &elements {
            assert!(
                element.id.starts_with('0'),
                "路径必须以 0 开头（校验器要求）：{}",
                element.id
            );
        }
        let mut ids: Vec<&str> = elements.iter().map(|e| e.id.as_str()).collect();
        ids.sort_unstable();
        let before = ids.len();
        ids.dedup();
        assert_eq!(before, ids.len(), "元素路径必须唯一");
    }

    #[test]
    fn password_fields_never_expose_a_value() {
        let xml = r#"<hierarchy rotation="0"><node text="secret" class="android.widget.EditText" content-desc="" clickable="false" password="true" bounds="[0,0][10,10]"/></hierarchy>"#;
        let elements = parse_dump(xml, 10).unwrap();
        let field = elements.iter().find(|e| e.role == "AXTextField").unwrap();
        assert!(field.secure);
        assert_eq!(field.value, None, "密码框不能返回值");
    }

    #[test]
    fn real_dump_paths_are_unique_and_start_at_zero() {
        // 设备上跑时读真实 dump；没有文件就跳过（本机测试不依赖设备）。
        let Ok(xml) = std::fs::read_to_string("/data/local/tmp/x.xml") else {
            return;
        };
        let elements = parse_dump(&xml, 400).unwrap();
        assert!(!elements.is_empty());
        for element in &elements {
            assert!(
                element.id.starts_with('0'),
                "真实 dump 的路径必须以 0 开头：{}",
                element.id
            );
        }
        let mut ids: Vec<&str> = elements.iter().map(|e| e.id.as_str()).collect();
        ids.sort_unstable();
        let before = ids.len();
        ids.dedup();
        assert_eq!(before, ids.len(), "真实 dump 的元素路径必须唯一");
    }

    /// 设置首页的结构：一个可点击行里放「标题 / 摘要」两行文字。相邻两行
    /// 的标题与摘要必须各归各的行——早先的编号在打开节点时就递增兄弟序号，
    /// 于是第 5 行的子节点被算到了第 6 行下面，按「Battery」点开的是
    /// 「Storage」。这里同时校验路径嵌套与坐标落点。
    const ROWS: &str = r#"<hierarchy rotation="0"><node index="0" class="android.widget.FrameLayout" text="" clickable="false" bounds="[0,0][1080,2400]"><node index="0" class="android.widget.LinearLayout" text="" clickable="false" bounds="[0,0][1080,2400]"><node index="0" class="android.widget.LinearLayout" text="" clickable="true" bounds="[0,1694][1080,1925]"><node index="0" class="android.widget.RelativeLayout" text="" clickable="false" bounds="[147,1706][1080,1912]"><node index="0" class="android.widget.TextView" text="Battery" clickable="false" bounds="[189,1748][357,1819]"/><node index="1" class="android.widget.TextView" text="100%" clickable="false" bounds="[189,1830][300,1900]"/></node></node><node index="1" class="android.widget.LinearLayout" text="" clickable="true" bounds="[0,1925][1080,2156]"><node index="0" class="android.widget.RelativeLayout" text="" clickable="false" bounds="[147,1937][1080,2143]"><node index="0" class="android.widget.TextView" text="Storage" clickable="false" bounds="[189,1979][371,2050]"/><node index="1" class="android.widget.TextView" text="48% used" clickable="false" bounds="[189,2061][300,2131]"/></node></node></node></node></hierarchy>"#;

    #[test]
    fn each_row_keeps_its_own_title_and_its_own_coordinates() {
        let elements = parse_dump(ROWS, 400).unwrap();
        let battery = elements
            .iter()
            .find(|element| element.name.as_deref() == Some("Battery"))
            .expect("Battery 行必须出现在树里");
        let storage = elements
            .iter()
            .find(|element| element.name.as_deref() == Some("Storage"))
            .expect("Storage 行必须出现在树里");

        // 标题的父路径就是它所在的那一行：两条路径必须在不同行下。
        let row_of = |path: &str| path.rsplit_once('.').unwrap().0.to_owned();
        assert_ne!(
            row_of(&battery.id),
            row_of(&storage.id),
            "Battery 与 Storage 不能挂在同一行下：{} / {}",
            battery.id,
            storage.id
        );

        // 坐标必须落在各自标题的 bounds 里。Battery 标题在 y≈1748..1819，
        // Storage 标题在 y≈1979..2050。
        let (_, battery_y) = center_in(ROWS, &battery.id).unwrap();
        let (_, storage_y) = center_in(ROWS, &storage.id).unwrap();
        assert!(
            (1748..=1819).contains(&battery_y),
            "Battery 的坐标必须落在 Battery 标题上，实际 y={battery_y}"
        );
        assert!(
            (1979..=2050).contains(&storage_y),
            "Storage 的坐标必须落在 Storage 标题上，实际 y={storage_y}"
        );
        assert!(battery_y < storage_y, "Battery 在 Storage 上方，坐标不能反");
    }

    #[test]
    fn a_new_parent_restarts_its_children_at_zero() {
        // 两个父节点各有子节点时，第二个父节点的第一个孩子必须是 `x.0`。
        // 兄弟序号不重置的话，它会从上一次同深度的值继续，路径就会错位。
        let elements = parse_dump(ROWS, 400).unwrap();
        let second_row = elements
            .iter()
            .find(|element| element.name.as_deref() == Some("Storage"))
            .expect("Storage 行必须出现在树里");
        let first_row = elements
            .iter()
            .find(|element| element.name.as_deref() == Some("Battery"))
            .expect("Battery 行必须出现在树里");
        // 两行的结构完全一样，所以它们的路径长度与末两段必须同形。
        assert_eq!(
            first_row.id.split('.').count(),
            second_row.id.split('.').count(),
            "结构相同的两行路径长度必须一致：{} / {}",
            first_row.id,
            second_row.id
        );
        // 标题都是「text_frame 的第 0 个孩子」。
        assert!(
            first_row.id.ends_with(".0.0") && second_row.id.ends_with(".0.0"),
            "标题都是 text_frame 的第 0 个孩子，路径必须以 .0.0 结尾：{} / {}",
            first_row.id,
            second_row.id
        );
        // 两行唯一的差别是行号（倒数第三段）：0 与 1。
        let first: Vec<&str> = first_row.id.split('.').collect();
        let second: Vec<&str> = second_row.id.split('.').collect();
        let differ: Vec<usize> = first
            .iter()
            .zip(&second)
            .enumerate()
            .filter(|(_, (a, b))| a != b)
            .map(|(index, _)| index)
            .collect();
        assert_eq!(
            differ,
            vec![first.len() - 3],
            "两行只应在行号那一段不同：{} / {}",
            first_row.id,
            second_row.id
        );
    }

    #[test]
    fn a_child_path_is_prefixed_by_its_parent_path() {
        // 父路径必须是子路径的前缀，否则「按 id 找节点」会落到别的分支。
        let elements = parse_dump(ROWS, 400).unwrap();
        for element in &elements {
            let Some((parent, _)) = element.id.rsplit_once('.') else {
                continue; // 根窗口
            };
            assert!(
                elements.iter().any(|other| other.id == parent)
                    || walk(ROWS).any(|(path, _)| path == parent),
                "{} 的父路径 {parent} 必须在树里存在",
                element.id
            );
        }
    }
}
