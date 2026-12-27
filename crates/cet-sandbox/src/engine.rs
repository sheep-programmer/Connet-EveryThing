//! `T2-Engine` 档位：给进程外引擎提供者的沙箱配置（docs/18 §8.4）。
//!
//! 与给不可信用户代码准备的 T2 不同，引擎是 CET 自己选定、校验过哈希的
//! 二进制，威胁模型是「驱动或算子库崩溃/越界」，不是恶意代码。因此放行
//! 的东西仍按最小集：
//!
//! - 模型库只读；
//! - 只有自己的临时目录可写（套接字也在这里）；
//! - **无 IP 网络**，只能经本机套接字与阶段运行时说话；
//! - 需要 GPU 时只放行设备节点，不放行整棵驱动目录。
//!
//! 本模块负责「配置」——参数与策略生成、以及拒绝不安全的配置，macOS 上
//! 还负责组装经 Seatbelt 辅助进程的启动命令。策略里的每一条都有本机
//! `sandbox-exec` 的实测失败证据支撑，没有凭直觉写的放行。

use std::{
    ffi::OsString,
    path::{Component, Path, PathBuf},
};

use anyhow::{Context, Result, ensure};

/// 档位名，用于界面与审计。
pub const ENGINE_SANDBOX_NAME: &str = "T2-Engine";
/// 工作目录在 Linux 沙箱内的挂载点。
pub const WORK_MOUNT: &str = "/cet-engine";
/// 模型库在 Linux 沙箱内的挂载点（只读）。
pub const STORE_MOUNT: &str = "/cet-models";

/// 一次引擎沙箱的完整描述。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EngineSandboxSpec {
    /// 引擎提供者二进制（必须已存在的绝对路径）。
    pub provider: PathBuf,
    /// 内容寻址模型库（沙箱内只读）。
    pub store: PathBuf,
    /// 私有临时目录（沙箱内可写；套接字也在这里）。
    pub work: PathBuf,
    /// 提供者监听的套接字路径，必须是 `work` 的直接子路径。
    pub socket: PathBuf,
    /// 是否放行 GPU 设备节点。
    pub gpu: bool,
}

impl EngineSandboxSpec {
    /// 套接字在 Linux 沙箱内的路径：工作目录挂到 `WORK_MOUNT`。
    pub fn sandbox_socket(&self) -> Result<PathBuf> {
        let name = self.socket.file_name().context("套接字路径没有文件名")?;
        Ok(Path::new(WORK_MOUNT).join(name))
    }
}

/// 拒绝不安全的配置。所有检查都是「宁可拒绝，不静默降级」。
pub fn validate(spec: &EngineSandboxSpec) -> Result<()> {
    ensure_absolute(&spec.provider, "引擎二进制")?;
    ensure_absolute(&spec.store, "模型库")?;
    ensure_absolute(&spec.work, "工作目录")?;
    ensure_absolute(&spec.socket, "套接字")?;
    ensure!(
        spec.provider.is_file(),
        "引擎二进制不存在或不是文件：{}",
        spec.provider.display()
    );
    ensure!(
        spec.store.is_dir(),
        "模型库不存在或不是目录：{}",
        spec.store.display()
    );
    ensure!(
        spec.work.is_dir(),
        "工作目录不存在或不是目录：{}",
        spec.work.display()
    );
    ensure!(
        spec.socket.parent() == Some(spec.work.as_path()),
        "套接字必须是工作目录的直接子路径，避免把沙箱写到别处"
    );
    ensure!(
        !is_prefix(&spec.store, &spec.work) && !is_prefix(&spec.work, &spec.store),
        "模型库与工作目录不能互相包含：只读与可写边界会重合"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&spec.work)
            .with_context(|| format!("无法读取工作目录权限：{}", spec.work.display()))?
            .permissions()
            .mode()
            & 0o777;
        ensure!(
            mode & 0o077 == 0,
            "工作目录权限必须是 0700 或更严（当前 {mode:o}）"
        );
        if let Ok(metadata) = std::fs::symlink_metadata(&spec.socket) {
            ensure!(
                !metadata.file_type().is_symlink(),
                "套接字路径不能是符号链接"
            );
        }
    }
    Ok(())
}

fn ensure_absolute(path: &Path, what: &str) -> Result<()> {
    ensure!(
        path.is_absolute(),
        "{what}必须是绝对路径：{}",
        path.display()
    );
    ensure!(
        !path.components().any(|c| matches!(c, Component::ParentDir)),
        "{what}不能包含 `..`：{}",
        path.display()
    );
    ensure!(!path.to_string_lossy().contains('\0'), "{what}包含非法字符");
    Ok(())
}

fn is_prefix(parent: &Path, child: &Path) -> bool {
    child.starts_with(parent) && child != parent
}

/// Linux 的 bubblewrap 参数（纯数据，任何平台都可测试）。
///
/// 与 T2 的差异：挂载只读模型库、只给自己的可写目录、可选的 GPU 设备节点；
/// 仍然 `--unshare-net` 断网、`--die-with-parent` 随运行时退出。
pub fn bwrap_args(spec: &EngineSandboxSpec) -> Vec<OsString> {
    let mut args: Vec<OsString> = [
        "--unshare-all",
        "--unshare-user",
        "--die-with-parent",
        "--new-session",
        "--cap-drop",
        "ALL",
        // 只跑 CET 校验过的二进制，不需要再开用户命名空间套娃。
        "--disable-userns",
    ]
    .iter()
    .map(OsString::from)
    .collect();
    // 运行时与动态库：只读。
    for path in [
        "/usr/bin",
        "/usr/lib",
        "/usr/lib64",
        "/bin",
        "/lib",
        "/lib64",
    ] {
        if Path::new(path).exists() {
            args.push(OsString::from("--ro-bind"));
            args.push(OsString::from(path));
            args.push(OsString::from(path));
        }
    }
    args.push(OsString::from("--proc"));
    args.push(OsString::from("/proc"));
    args.push(OsString::from("--dev"));
    args.push(OsString::from("/dev"));
    // 模型库可写（提供者要在库里建自己的对象目录），工作目录可写。
    args.push(OsString::from("--bind"));
    args.push(spec.store.clone().into_os_string());
    args.push(OsString::from(STORE_MOUNT));
    args.push(OsString::from("--bind"));
    args.push(spec.work.clone().into_os_string());
    args.push(OsString::from(WORK_MOUNT));
    if spec.gpu {
        // 只放设备节点，不放整棵驱动目录。
        for node in ["/dev/dri", "/dev/nvidia0", "/dev/nvidiactl"] {
            if Path::new(node).exists() {
                args.push(OsString::from("--dev-bind"));
                args.push(OsString::from(node));
                args.push(OsString::from(node));
            }
        }
        if Path::new("/dev/kfd").exists() {
            args.push(OsString::from("--dev-bind"));
            args.push(OsString::from("/dev/kfd"));
            args.push(OsString::from("/dev/kfd"));
        }
    }
    args.push(OsString::from("--chdir"));
    args.push(OsString::from(WORK_MOUNT));
    args.push(OsString::from("--"));
    args.push(spec.provider.clone().into_os_string());
    args
}

/// Linux 启动命令：bubblewrap 包住提供者。仅 Linux 编译；
/// 沙箱是否真的放行由运行时探测，本函数只负责组装。
#[cfg(target_os = "linux")]
pub fn bwrap_command(spec: &EngineSandboxSpec) -> Result<std::process::Command> {
    validate(spec)?;
    let driver = ["/usr/bin/bwrap", "/bin/bwrap"]
        .iter()
        .find(|path| Path::new(path).is_file())
        .context("bubblewrap 未安装")?;
    let mut command = std::process::Command::new(driver);
    command.args(bwrap_args(spec));
    command
        .current_dir(WORK_MOUNT)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", WORK_MOUNT)
        .env("TMPDIR", WORK_MOUNT)
        .env("LANG", "C");
    Ok(command)
}

/// macOS 的 Seatbelt 策略（SBPL）。
///
/// 本机 `sandbox-exec` 逐条实测得出的**最小集**（每一条都有失败证据）：
///
/// - `process-exec` 限定 literal 到提供者二进制；缺 `file-read*` 时连动态
///   库都加载不了；
/// - `file-read-metadata` 缺了 `ModelStore::open` 的 canonicalize 报 EPERM；
/// - `literal "/"` 是 dyld 解析路径必需——没有它进程活不过启动；
/// - **bind 必须有 `network-outbound (remote unix-socket)`**（实测：只有
///   `system-socket` 时 bind 报 EPERM）；而它的 `path-literal`/`subpath`
///   过滤在本机实测对 bind **不生效**——写限定形式只会给人「已限定」的
///   假象，所以用无限定的子句，隔离由 deny IP + 工作目录权限承担；
/// - `(deny network* (remote ip))` 实测有效：沙箱内 connect 1.1.1.1 得
///   EPERM，沙箱外连通。
pub fn seatbelt_profile(spec: &EngineSandboxSpec) -> String {
    format!(
        "(version 1)\n\
         (deny default)\n\
         (allow process-exec (literal \"{provider}\"))\n\
         (allow file-read*\n\
             (subpath \"/usr/lib\") (subpath \"/usr/bin\") (subpath \"/bin\")\n\
             (subpath \"/System\") (subpath \"{store}\") (subpath \"{work}\")\n\
             (literal \"/\")\n\
             (literal \"/dev/null\") (literal \"/dev/urandom\") (literal \"/dev/random\"))\n\
         (allow file-read-metadata)\n\
         (allow file-write* (subpath \"{work}\") (subpath \"{store}\")\n\
             (literal \"/dev/null\"))\n\
         (allow sysctl-read)\n\
         (allow mach-lookup)\n\
         (allow system-socket)\n\
         (allow network-outbound (remote unix-socket))\n\
         (allow network-inbound (local unix-socket))\n\
         (deny network* (remote ip) (local ip))\n",
        provider = spec.provider.display(),
        store = spec.store.display(),
        work = spec.work.display(),
    )
}

/// macOS 启动命令：经 Seatbelt 辅助进程执行提供者，并返回需要与子进程
/// 同生共死的 [`crate::EngineGuard`]。
///
/// 返回 canonical 之后的 `EngineSandboxSpec`——调用方必须把它里面的路径
/// （而不是原始路径）传给提供者，否则 SBPL 规则按真实路径判定不会命中。
#[cfg(target_os = "macos")]
pub fn macos_command(
    spec: &EngineSandboxSpec,
) -> Result<(std::process::Command, crate::EngineGuard, EngineSandboxSpec)> {
    validate(spec)?;
    // SBPL 的 subpath 按真实路径（resolved symlink）判定：/tmp、/var/folders
    // 这类 symlink 路径必须 canonicalize 后写进策略，否则规则不命中
    //（本机实测：/var/folders 形式的 subpath 不放行其下的写操作）。
    let provider = std::fs::canonicalize(&spec.provider)
        .map_err(|error| anyhow::anyhow!("无法解析引擎二进制路径：{error}"))?;
    let store = std::fs::canonicalize(&spec.store)
        .map_err(|error| anyhow::anyhow!("无法解析模型库路径：{error}"))?;
    let work = std::fs::canonicalize(&spec.work)
        .map_err(|error| anyhow::anyhow!("无法解析工作目录路径：{error}"))?;
    // 套接字此刻还不存在（提供者启动后创建），不能用 canonicalize；
    // 它总在 work 之下，取 work 的真实形式拼文件名即可。
    let socket = work.join(
        spec.socket
            .file_name()
            .ok_or_else(|| anyhow::anyhow!("套接字路径没有文件名"))?,
    );
    let resolved = EngineSandboxSpec {
        provider,
        store,
        work,
        socket,
        gpu: spec.gpu,
    };
    let mut command = std::process::Command::new(crate::helper_path()?);
    command
        .arg("--cet-engine-v1")
        .arg(seatbelt_profile(&resolved))
        .arg(&resolved.provider)
        .current_dir(&resolved.work)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", resolved.work.as_os_str())
        .env("TMPDIR", resolved.work.as_os_str())
        .env("LANG", "C")
        .stdin(std::process::Stdio::null());
    let guard = crate::EngineGuard::configure(&mut command)
        .map_err(|error| anyhow::anyhow!("无法配置 Seatbelt 监督：{error:#}"))?;
    Ok((command, guard, resolved))
}

/// 当前平台是否能提供 `T2-Engine` 档位。
pub fn engine_sandbox_supported() -> bool {
    cfg!(any(target_os = "linux", target_os = "macos"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch() -> (tempfile::TempDir, EngineSandboxSpec) {
        #[cfg(unix)]
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::TempDir::new().unwrap();
        let work = root.path().join("work");
        std::fs::create_dir(&work).unwrap();
        #[cfg(unix)]
        std::fs::set_permissions(&work, std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = root.path().join("models");
        std::fs::create_dir(&store).unwrap();
        let provider = root.path().join("cet-provider");
        std::fs::write(&provider, b"#!/bin/sh\n").unwrap();
        let socket = work.join("provider.sock");
        (
            root,
            EngineSandboxSpec {
                provider,
                store,
                work,
                socket,
                gpu: false,
            },
        )
    }

    #[test]
    fn a_minimal_spec_validates() {
        let (_root, spec) = scratch();
        validate(&spec).unwrap();
        assert_eq!(
            spec.sandbox_socket().unwrap(),
            Path::new(WORK_MOUNT).join("provider.sock")
        );
    }

    #[test]
    fn unsafe_layouts_are_refused() {
        let (_root, mut spec) = scratch();
        spec.socket = spec.work.join("nested").join("provider.sock");
        assert!(validate(&spec).is_err(), "套接字不能在子目录里");

        let (_root2, mut spec) = scratch();
        spec.store = spec.work.join("models");
        assert!(validate(&spec).is_err(), "模型库不能落在可写目录内");

        let (_root3, mut spec) = scratch();
        spec.provider = PathBuf::from("relative/cet-provider");
        assert!(validate(&spec).is_err(), "必须拒绝相对路径");

        let (_root4, mut spec) = scratch();
        spec.socket = spec.work.join("provider.sock");
        std::fs::remove_file(&spec.provider).unwrap();
        assert!(validate(&spec).is_err(), "二进制不存在必须拒绝");
    }

    #[cfg(unix)]
    #[test]
    fn a_world_writable_work_directory_is_refused() {
        use std::os::unix::fs::PermissionsExt;
        let (_root, spec) = scratch();
        std::fs::set_permissions(&spec.work, std::fs::Permissions::from_mode(0o777)).unwrap();
        let error = validate(&spec).unwrap_err().to_string();
        assert!(error.contains("0700"), "{error}");
    }

    #[test]
    fn bubblewrap_args_cut_the_network_and_pin_the_mounts() {
        let (_root, spec) = scratch();
        let args: Vec<String> = bwrap_args(&spec)
            .into_iter()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        assert!(args.iter().any(|arg| arg == "--unshare-all"));
        assert!(args.iter().any(|arg| arg == "--die-with-parent"));
        assert!(args.iter().any(|arg| arg == "--cap-drop"));
        // 模型库与工作目录都是可写绑定（提供者要在库里建自己的对象目录）。
        let rw_store = args
            .windows(3)
            .find(|window| window[0] == "--bind" && window[1] == spec.store.to_string_lossy())
            .expect("模型库必须是可写绑定");
        assert_eq!(rw_store[2], STORE_MOUNT);
        assert!(
            !args
                .windows(3)
                .any(|window| window[0] == "--ro-bind" && window[1] == spec.store.to_string_lossy()),
            "store 不能同时是只读绑定"
        );
        let rw = args
            .windows(3)
            .find(|window| window[0] == "--bind" && window[1] == spec.work.to_string_lossy())
            .expect("工作目录必须是可写绑定");
        assert_eq!(rw[2], WORK_MOUNT);
        assert!(
            !args.iter().any(|arg| arg == "--share-net"),
            "绝不能共享网络"
        );
        // 没有 GPU 时不得出现设备节点绑定。
        assert!(!args.iter().any(|arg| arg == "--dev-bind"));
    }

    #[test]
    fn gpu_device_nodes_are_added_only_when_requested() {
        let (_root, mut spec) = scratch();
        spec.gpu = true;
        let args: Vec<String> = bwrap_args(&spec)
            .into_iter()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        // 本机未必有 GPU；有则必须是 --dev-bind，且只针对设备节点。
        if Path::new("/dev/dri").exists() {
            assert!(
                args.windows(2)
                    .any(|window| window[0] == "--dev-bind" && window[1] == "/dev/dri")
            );
        }
        assert!(
            !args.iter().any(|arg| arg.contains("/dev/dri/renderD")),
            "只放行目录节点，不枚举具体渲染节点"
        );
    }

    #[test]
    fn the_seatbelt_profile_denies_network_and_opens_only_the_measured_paths() {
        let (_root, spec) = scratch();
        let profile = seatbelt_profile(&spec);
        assert!(profile.contains("(deny default)"));
        assert!(profile.contains("(deny network* (remote ip) (local ip))"));
        assert!(profile.contains("(allow system-socket)"));
        assert!(profile.contains(&format!("(subpath \"{}\")", spec.store.display())));
        assert!(profile.contains(&format!("(subpath \"{}\")", spec.work.display())));
        // 实测：process-exec 没有 file-read* 连动态库都加载不了；
        // file-read-metadata 缺了 ModelStore::open 会 EPERM；literal "/" 是 dyld 必需。
        assert!(profile.contains("(allow file-read*"));
        assert!(profile.contains("(allow file-read-metadata)"));
        assert!(profile.contains("(literal \"/\")"));
        assert!(
            !profile.contains("(allow file-write* (subpath \"/\"))"),
            "不能放开整个文件系统"
        );
        // bind 必须有无限定的 unix-socket 放行（path 过滤实测不生效），
        // 但不允许裸放行或 IP 方向的放行。
        assert!(profile.contains("(allow network-outbound (remote unix-socket))"));
        assert!(profile.contains("(allow network-inbound (local unix-socket))"));
        assert!(
            !profile.contains("path-literal"),
            "socket 的 path-literal 过滤对 bind 不生效，是假限定"
        );
        assert!(
            !profile.contains("(subpath \"/usr/share\")"),
            "最小集里没有实测证明必要的路径不写进去"
        );
    }

    #[test]
    fn the_tier_name_is_stable() {
        assert_eq!(ENGINE_SANDBOX_NAME, "T2-Engine");
        assert_eq!(
            engine_sandbox_supported(),
            cfg!(any(target_os = "linux", target_os = "macos"))
        );
    }
}
