//! CET 引擎提供者进程（docs/18 §6.3、§8.4）。
//!
//! 由阶段运行时按需启动：绑定一个私有目录里的 Unix 域套接字，用自己的
//! 内容寻址库加载被指定的段，然后按 [`cet_engine::ProviderRequest`] 提供
//! probe/load/forward/kv/unload。权重不经过套接字，只有激活与 KV 过线。
//!
//! 退出码约定：0 正常；2 参数或平台不可用；1 启动失败（库打不开、套接字
//! 绑不上）。运行中单条连接出错只记 stderr 并继续接受下一条。

use std::process::ExitCode;

#[cfg(unix)]
use cet_engine::{PROVIDER_PROTOCOL, ProviderHost, ProviderListener, socket_path};

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("cet-provider: {error}");
            ExitCode::from(1)
        }
    }
}

#[cfg(not(unix))]
fn run() -> Result<(), String> {
    Err("引擎提供者当前只支持 Unix 域套接字（Linux/macOS）".into())
}

#[cfg(unix)]
fn run() -> Result<(), String> {
    use std::io::Write;

    let args = Args::parse()?;
    let store = cet_model::ModelStore::open(&args.store)
        .map_err(|error| format!("打开模型库失败：{error}"))?;
    let path = match args.socket {
        Some(path) => path,
        None => socket_path(&args.store, args.stage_id),
    };
    let listener = ProviderListener::bind(&path).map_err(|error| error.to_string())?;
    restrict_socket(&path)?;

    // 运行时读这一行判断「已就绪」，所以必须先刷新再进入循环。
    println!(
        "CET engine provider ready (protocol {PROVIDER_PROTOCOL}); socket {}",
        path.display()
    );
    let _ = std::io::stdout().flush();

    let mut host = ProviderHost::reference(store);
    loop {
        match listener.accept() {
            Ok(stream) => {
                if let Err(error) = ProviderListener::serve_stream(stream, |request, blob| {
                    host.handle(request, blob)
                }) {
                    eprintln!("cet-provider: 连接结束：{error}");
                }
            }
            Err(error) => {
                eprintln!("cet-provider: 接受连接失败：{error}");
                return Err("监听套接字不可用".into());
            }
        }
    }
}

#[cfg(unix)]
fn restrict_socket(path: &std::path::Path) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
        .map_err(|error| format!("无法收紧套接字权限：{error}"))
}

#[cfg(unix)]
struct Args {
    store: std::path::PathBuf,
    socket: Option<std::path::PathBuf>,
    stage_id: u64,
}

#[cfg(unix)]
impl Args {
    fn parse() -> Result<Self, String> {
        use clap::{Arg, Command};
        let matches = Command::new("cet-provider")
            .about("CET 引擎提供者：按需加载一段层并通过本机套接字前向")
            .arg(
                Arg::new("store")
                    .long("store")
                    .value_name("DIR")
                    .required(true)
                    .help("内容寻址模型库目录（提供者只读这份）"),
            )
            .arg(
                Arg::new("socket")
                    .long("socket")
                    .value_name("PATH")
                    .help("套接字路径；省略时由 --store 与 --stage-id 推导"),
            )
            .arg(
                Arg::new("stage-id")
                    .long("stage-id")
                    .value_name("N")
                    .default_value("0")
                    .help("仅用于推导默认套接字路径"),
            )
            .try_get_matches()
            .map_err(|error| error.to_string())?;
        let store = matches
            .get_one::<String>("store")
            .map(std::path::PathBuf::from)
            .ok_or("缺少 --store")?;
        let socket = matches
            .get_one::<String>("socket")
            .map(std::path::PathBuf::from);
        let stage_id = matches
            .get_one::<String>("stage-id")
            .and_then(|value| value.parse::<u64>().ok())
            .ok_or("--stage-id 必须是非负整数")?;
        Ok(Self {
            store,
            socket,
            stage_id,
        })
    }
}
