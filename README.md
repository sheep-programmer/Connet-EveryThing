# Connet-EveryThing · CET

CET 用来连接自己的电脑、手机和服务器。在同一个工作区里开多个终端、传文件、查看设备负载，也可以只分享一个文件或一块受限的计算空间。

[快速运行](#快速运行) · [终端与文件](docs/21-终端与本机接入.md) · [临时分享](docs/20-临时分享与沙箱.md) · [Studio](docs/24-工作台连接与受控取件.md) · [构建与验签](docs/25-构建与验签.md)

![CET 设备工作区，使用演示节点](docs/images/workspace.png)

## 可以做什么

| 场景 | 入口与能力 |
| --- | --- |
| 连接设备 | 通过邀请配对，查看 QUIC 连接与中继状态，按设备查看或撤销已授权的访问。 |
| 远程终端 | SSH、跳板、代理、端口转发、串口和 Telnet。多标签和分屏可以并行使用，每个窗格单独管理输入与助手对话。 |
| 文件管理 | SFTP 双栏、传输队列、暂停和续传。临时取件可设置有效期、次数与逐次审批。 |
| 共享算力 | 将目录作为受限 Pod 共享，按宿主平台运行受限任务。支持 WASM，原生执行取决于宿主的隔离能力。 |
| 本机工作台 | 从浏览器查询只读数据库快照、查看 Docker 沙箱、配置工具授权、处理审批和审计。 |

![终端与助手，使用演示数据和本机测试接口](docs/images/terminal.png)

终端助手支持只发问题、附加选区或最近输出。使用外部模型服务前，请先检查发送范围。选择「独立对话」可以不附带设备信息和终端输出。文件读取、屏幕查看和输入控制都有各自的权限边界。平台支持情况见[运行指南](docs/16-后端实现与运行指南.md)。

## 快速运行

客户端使用 Flutter，后端为 Rust 工作区。需要 Rust 1.91 或更高版本。桌面应用还需要对应平台的编译工具。以下命令以 macOS 为例。

```sh
cd app
flutter pub get
flutter run -d macos
```

默认打开演示模式，用于浏览界面。接入本机核心时，从仓库根目录执行以下命令。

```sh
bash scripts/build-core.sh host
cd app
flutter run -d macos --dart-define=CET_CORE=rust
```

本机模式会创建独立的运行目录。启动失败时请查看错误提示，不会自动切回演示数据。Studio 是单独启动的本机服务，见[安装与使用](docs/24-工作台连接与受控取件.md)。

## 代码

| 路径 | 内容 |
|------|------|
| [`app/`](app/README.md) | Flutter 客户端；显式区分 LIVE / DEMO，真实模式失败不回退模拟 |
| `crates/cet-api` | 前端与核心之间的协议（命令、事件、数据类型，JSON） |
| `crates/cet-core` | 真实运行时：审批、Pod、任务、状态恢复、授权执行；单独保留 demo |
| `crates/cet-net` | iroh QUIC、公钥准入、独立配对 ALPN、可选自建中继、受限 loopback RPC |
| `crates/cet-hw` | 真实 CPU/内存微基准与分平台 GPU 探测，产出带来源的设备画像 |
| `crates/cet-fabric` | `cet/fabric/1` 帧、信用流控、链路探测、本地授权与回环 QUIC 服务 |
| `crates/cet-plan` | 无 I/O 的算力融合规划器：基线、动态规划分层、副本、信任过滤与校准 |
| `crates/cet-model` | 签名模型清单、BLAKE3 分片库、断点续传、pin/LRU 与显式映射的 Safetensors F32/F16 导入 |
| `crates/cet-engine` | 纯 Rust CPU 参考引擎：F32/Q8/Q4、GQA、MoE、KV 和任意层段前向；仅支持 `cet_decoder_v1` |
| `crates/cet-gateway` | 回环 HTTP 推理网关：两种聊天消息风格、作用域鉴权、连续批处理、前缀缓存、有界排队与流式输出 |
| `crates/cet-display` | macOS/Linux 有界屏幕帧采集；PNG/JPEG 校验、尺寸上限和系统工具 fail-closed |
| `crates/cet-input` | 键鼠注入边界：X11（xdotool，参数数组不经 shell）与 macOS（CGEvent，需辅助功能权限）；按键白名单、坐标比例化、`release_all`；不支持的平台与 Wayland 会话报告不可用 |
| `crates/cet-pod` / `cet-sandbox` | 相对目录文件 API、软配额；受限 WASM（仅声明的 `cet` ABI，无 WASI）；macOS Seatbelt / Linux bubblewrap 原生执行 |
| `crates/cet-pty` | Unix/macOS PTY 与 Windows ConPTY 会话库；已接入核心、QUIC、Flutter、CLI 与 MCP，打开需 L3 审批；Windows 部分仅交叉编译验证；Android、iOS fail-closed，非沙箱（宿主权限） |
| `crates/cet-auth` / `cet-audit` / `cet-storage` | 作用域令牌、撤销与过期、哈希链审计、SQLite 事务与进程锁 |
| `crates/cet-metrics` / `cet-mcp` | sysinfo 采样；MCP stdio 工具与 Resources 网关 |
| `crates/cet-ffi` | C ABI（JSON 进、JSON 出），供 Flutter 经 `dart:ffi` 在各平台加载 |
| `bins/cetd` / `bins/cet` | 守护进程；CLI / MCP 客户端 |
| `scripts/` / `.github/workflows/backend.yml` | 构建、真实进程烟雾测试、桌面三平台 CI 配置 |

## 后端与测试

```bash
cargo build --locked -p cet -p cetd -p cet-ffi -p cet-sandbox
./target/debug/cetd --data-dir .cet-state  # 保持这个终端运行
# 另一个终端，在仓库根目录：
./target/debug/cet --data-dir .cet-state info
./target/debug/cet --data-dir .cet-state create-pod compute --tier t1
# create-pod 返回 approval_id；用 cet approve <approval_id> 执行审批

cargo test --locked --workspace
cargo run --locked --offline -p cet-engine --example tiny_pipeline # 单段/两段参考前向，打印相同 BLAKE3
cargo test --locked -p cetd --test cluster -- --test-threads=1 # 三独立 runtime、认证 fabric、合批/前缀/恢复验收
python3 scripts/smoke-backend.py     # 临时目录内验证文件、计算、QUIC、MCP、授权、重启
python3 scripts/smoke-pairing.py     # 真实 daemon 邀请配对、重试、设备绑定、撤销与重启
python3 scripts/smoke-transfers.py   # 真实 daemon/CLI/QUIC 二进制传输、续传、校验与权限
python3 scripts/smoke-native-crash.py # macOS daemon SIGKILL 清理与重启不重放；其他平台明确跳过
python3 scripts/smoke-remote-apps.py # macOS：远端 QUIC 申请启动应用、按按钮，每次都要宿主机 owner 批准；远端读不到应用列表
CET_AI_ENDPOINT=http://127.0.0.1:3425/v1 CET_AI_MODEL=<支持 tool calling 的模型> python3 scripts/smoke-ai-agent.py # 真实模型经 MCP 驱动 CET，三个场景：批准后才启动、拒绝后不启动、密码类应用的界面读不到；未设置变量时跳过
cd app && flutter test              # 包括真正加载动态库的契约测试
```

每个 daemon 提供一个真实节点和 T0/T1 能力，桌面控制台可聚合 1–16 个授权节点。T2 已接入 macOS Seatbelt 与 Linux bubblewrap + seccomp，启动时真实探测，只有探测成功才开放；macOS 和 Linux（aarch64 容器：Debian bookworm、Ubuntu 24.04、Alpine/musl，root 与非特权用户）均已通过执行边界测试；x86_64、真实物理机以及宿主内核启用 AppArmor 用户命名空间限制的环境未验证（这些环境下探针失败，T2 会保持不可用）。原生任务须本机 owner 逐次审批，仅支持无网络的单进程计算，stdout/stderr 各限 64 KiB；RSS 与目录总量使用看门狗，不是硬内存/磁盘配额。屏幕帧查看已在 macOS 实机通过 QUIC 采集验证，Linux X11 已在容器 Xvfb 下验证采集与缩放（Wayland 未验证，真实桌面会话未验证）；输入注入、高帧率桌面编码、Windows/移动端 T2、T3、GPU 调度、扫码、公网自动发现、移动端 Rust/QUIC 后台宿主和真实多机算力融合验证仍待完成；Android 当前只有前台宿主生命周期骨架，iOS 当前只有控制端能力状态。公网可显式配置 iroh 兼容中继，运营商 NAT 穿透成功率尚未经过实网验证。各平台验证状态及原生进程生命周期边界见运行指南。

算力融合 F0–F4 已接入真实后端：三个独立 runtime 可通过认证 fabric 组成三阶段流水线，远程按段预拉模型，回环网关提供连续批处理、前缀缓存、有界排队与 SSE，并覆盖中段失败后的自动重规划、请求续写和 no-fit 明确失败。当前验收是回环/模拟拓扑；现版 daemon 默认只聚合本机硬件拓扑，三节点测试显式注入拓扑，真实多机与远程完整故障恢复尚未实测。F5 的集群界面与 MCP 工具已实现：控制台可勾选设备、看预测、启动（本机 owner 批准后）、看阶段与运行指标、停止/重新规划、测试对话；MCP 增加 6 个集群读工具、3 个集群写工具，以及模型库的 `model_manifest`、`model_shard` 读工具和 L4 的 `model_import`、`model_remove` 写工具。验收限于组件/交互测试与演示流程，视觉手感、三台真机的运行数据和手机端体验仍未验证；模型导入界面已接入（含待 owner 批准的提示），CLI、rpc-stdio 与 MCP 导入仍可用。F6 GPU 加速后端和 F7 进阶并行尚未实现，纯 Rust 参考引擎不承诺生产速度。操作边界见[算力融合架构](docs/18-算力融合架构.md)与[真机实测指南](docs/17-真机实测指南.md)。

两台设备可使用 `cet invite <name> --peer-id <client_public_key> [--pod <pod_id>]`、本机 `cet approve <approval_id> --save-invite <file>` 和客户端 `cet pair <file> --key <keyfile> --output <private_dir>` 配对，生成可直接用于 Flutter mesh 模式的 `connections.json`。也支持一次性短码配对：`invite` 审批后返回 `short_code`（如 `ABCD-EFGH`），客户端 `cet pair --code <CODE> --peer <公共地址文件> --key <keyfile> --output <private_dir>` 即可兑换，无需搬运邀请文件；短码只存摘要、一次性、绑定设备公钥、受配对限流保护。桌面控制台的「设备配对」面板可直接签发邀请：填写对方公钥、可选 Pod 与有效期，批准后一次性短码只显示在该对话框里，不写入日志。被邀请设备可在「设置 → 跨设备连接 → 用短码加入网格」里兑换短码；mesh 客户端模式可立即加载，不必重启。完整步骤、期限与安全重试要求见运行指南第 4 节；远端不能获得 owner 权限。

大文件传输已实现基线：CLI、MCP 与后端支持二进制上传和下载；上传可用 `cet upload <pod> <path> <file> --resume <transfer_id>` 续传。下载可用 `cet download <pod> <path> <file> --resume` 续传本地 `.part`，并用 `.part.meta` 绑定 Pod、路径、长度和 BLAKE3；续传前会重新哈希已有前缀，元数据不匹配、partial 为符号链接（Unix 上也拒绝硬链接）或目标已存在都会拒绝。下载只有在完整长度、BLAKE3 和远端文件信息再次核对成功后，才以创建型原子发布到目标；中断会保留 partial 及 sidecar 供 `--resume` 使用。Flutter LIVE 文件面板可直接发起真实上传：填写本机源文件绝对路径与 Pod 内目标相对路径后，客户端用纯 Dart BLAKE3 计算校验值、按后端分块大小逐块推送并显示真实进度，完成后由后端校验并创建型发布；目标已存在时拒绝，中途失败记录仍可由 CLI `cet upload --resume` 续传。CLI 仍可用 `cet upload` 发起与续传。MCP 默认提供 32 个只读工具，`--profile agent`/`full`（或旧参数 `--allow-writes`）后增加 27 个写工具；`agent` 的调用风险上限为 L2，`full` 为 L4。

应用接入（macOS 真机、Linux AT-SPI 容器验证、Windows UI Automation 仅编译）：设备详情的「应用」列出这台设备上已安装的应用，「打开」经本机 owner 审批后才由核心执行；「接入 AI」查看 AI 通过无障碍树能读到的结构。MCP 提供 `apps_list`、`app_front`、`app_ui_tree`、`app_logs`、`app_launch`、`app_ui_act`（可用 `find` 按角色与名称定位元素）：密码框的值永不返回，密码与钥匙串类应用被拒绝，`app_ui_act` 在界面已变化时拒绝执行。需要在系统设置的辅助功能中允许运行核心的程序；真机只验证了读取 Finder 的界面结构，按元素操作尚未在真机执行。Linux 的应用接入已在容器的 AT-SPI 会话里验证；Windows 的 UI Automation 驱动已实现但只完成了交叉编译，尚未在 Windows 上运行。

屏幕查看先请求 L4 审批：`cet --token-file <tenant> --peer ... screen-open` 返回 `approval_id`，宿主本机批准后客户端用 `screen-list` 发现 session_id，再以 `screen-frame <session_id>` 获取一帧有界 PNG/JPEG，最后 `screen-close`。Flutter 在设备详情显示“查看屏幕”，自动完成审批发现、帧轮询和关闭；未探测到采集驱动时不显示入口。`CET_SCREEN_TEST=1 python3 scripts/smoke-backend.py` 会额外执行真实屏幕图像采集，默认烟雾测试不读取用户屏幕。

同一个会话还能取声音：`screen-audio <session_id> --seconds N`（1..30，默认 3）返回一段有界 16 bit PCM 与 `sample_rate`/`channels`/`frames`/`peak`，不需要额外授权。驱动是平台自带的采集工具——Android `tinycap`、Linux `arecord`、macOS `ffmpeg avfoundation`；工具缺失、格式不符或录到 0 帧时明确失败，**不回退成静音数据**。Flutter 的远程会话页有「录 3 秒声音」，把 PCM 包成 WAV 落到系统临时目录并显示时长、大小与峰值（峰值 0 会直接写“宿主完全没有声音”）。Android 14 模拟器上验证过帧数与格式精确吻合，但模拟器不回环扬声器输出，**声音内容必须在真机上听**。

WASM T1 支持显式声明 Pod 相对路径输入和受限产物缓冲区。CLI 使用 `--input PATH=MAX_BYTES`（可重复）和 `--artifact-limit-bytes BYTES`；输入最多 16 个、单个最多 1 MiB、声明总量最多 4 MiB，产物最多 1 MiB。模块只能通过声明后启用的 `cet` ABI 读取输入或追加产物，默认仍无文件访问；没有 WASI 或宿主 shell。成功结果中的产物以 `artifact.size_bytes` 与 `artifact.data_base64` 返回。

MCP 客户端必须先完成 `initialize` 和 `notifications/initialized`，之后才能调用 Resources、Tools 与 Prompts 方法。成功初始化声明 `protocolVersion=2025-06-18`、`resources={subscribe:true, listChanged:false}`、`prompts.listChanged=false` 与 `tools.listChanged=false`；已有 3 个静态只读 Prompt 模板。资源订阅已实现：客户端 `resources/subscribe`/`resources/unsubscribe` 后，服务端在下一次读取请求前轮询核心审计事件，向订阅 URI 推送 `notifications/resources/updated`（stdio 无法主动唤醒，故为请求间推进，事件序号去重）。通用 MCP 工具仍使用 stdio。临时监控另有只读的 Streamable HTTP 入口，动态工具变更与 Tasks 仍未实现。

MCP Resources 在 stdio 下实现 `resources/list`、`resources/templates/list`、`resources/read`、`resources/subscribe` 与 `resources/unsubscribe`。固定 URI 使用 `cet://query/...`：`workspace`、`info`、`snapshot`、`pairings`、`metrics`、`events`、`audit`；模板覆盖指标、事件、审计、Pod 文件/文件元数据/分块、传输状态和任务输出。列表每页最多 4 项并使用游标，读取仍经过核心凭据和 Pod 作用域检查；文件、任务输出和传输元数据视为不可信数据。`smoke-backend.py` 已在真实 daemon 进程中验证初始化握手、Resources 发现、分页、工作区读取和 viewer 授权范围；Resources 的完整 Query 映射与 URI 边界由 `cet-mcp` 单元测试覆盖。资源订阅/退订与 `notifications/resources/updated` 由单元测试和 `smoke-backend.py` 在真实 daemon 进程中验证（订阅 `cet://query/events` 后产生审计事件，`ping` 前收到推送；退订后不再推送）。跨设备 Resources 转发、HTTP、TTL 缓存和 Tasks 尚未实现或实测；静态 Prompts 已由单元测试覆盖。

当前验证区分编译和设备运行：macOS universal FFI 动态库与 `cet-native-helper` 已完成 x86_64/arm64 架构检查，Web build 成功但仍是 DEMO；Android ABI/FFI、Windows/Linux CI 和平台编译不能替代真机、后台生命周期、权限、签名或安装包验证。完整 macOS `.app`、iOS/Android 真机与安装包运行仍待各平台工具链和实机验证，公网 NAT/Relay 也未纳入本机通过记录。

CI 已纳入 backend、pairing、transfer 与 crash smoke；macOS 在原生测试前显式构建 helper，crash smoke 在其他平台明确跳过。CI 配置本身不代表对应 runner 已运行通过。

连接正在运行的 daemon（从 `app/` 执行）：

```bash
flutter run -d macos --dart-define=CET_CORE=daemon \
  --dart-define=CET_DATA_DIR=/absolute/path/Connet-EveryThing/.cet-state
```

多节点使用 `CET_CORE=mesh` 和 `CET_CONNECTIONS=/absolute/path/connections.json`。配置样例见 [examples/connections.json](examples/connections.json)，公钥准入、令牌和路径说明见 [运行指南](docs/16-后端实现与运行指南.md)。Windows/Linux 使用对应 Flutter 目标；正式 macOS 应用仍需配置沙箱目录访问、随包 CLI 与 T2 所需的 `cet-native-helper`。helper 缺失或校验失败时不开放 T2。

## 文档目录

| # | 文档 | 内容 |
|---|------|------|
| 00 | [愿景、目标与核心概念](docs/00-愿景与核心概念.md) | 产品定位、设计原则、术语表、用户场景 |
| 01 | [开源项目调研](docs/01-开源调研.md) | 30+ 个相关项目的分析，以及各自值得借鉴的地方 |
| 02 | [总体架构](docs/02-总体架构.md) | 分层架构、进程模型、协议分层、数据流 |
| 03 | [网络连接与 NAT 穿透](docs/03-网络与NAT穿透.md) | 打洞策略阶梯、中继体系、多路径、移动端保活 |
| 04 | [身份、安全与权限](docs/04-身份安全与权限.md) | 威胁模型、配对、能力令牌、审计、高危操作审批 |
| 05 | [沙箱与算力共享](docs/05-沙箱与算力共享.md) | Pod 设计、四级隔离、高危目录规则、配额、稳定性、任务模型 |
| 06 | [远程操作](docs/06-远程操作.md) | 屏幕采集与编码、输入注入、语义化远控、各平台限制 |
| 07 | [监控与遥测](docs/07-监控与遥测.md) | 指标模型、采集、推送、存储、告警 |
| 08 | [MCP 接口设计](docs/08-MCP接口设计.md) | MCP 网关、完整工具清单、Schema 示例、AI 安全护栏 |
| 09 | [创新玩法](docs/09-创新玩法.md) | 让连接不只是连接：20+ 个扩展玩法 |
| 10 | [技术栈与工程结构](docs/10-技术栈与工程结构.md) | 选型理由、Monorepo 结构、构建与发布 |
| 11 | [路线图、测试与风险](docs/11-路线图测试与风险.md) | 里程碑与验收标准、测试体系、风险清单 |
| 12 | [UI 设计系统](docs/12-UI设计系统.md) | 设计理念、色彩与风险色阶、字体、间距、动效、核心组件、无障碍与国际化 |
| 13 | [各平台 UI 规范](docs/13-各平台UI规范.md) | Windows / macOS / Linux / Android / iOS / 折叠屏的导航、系统集成、被控指示器，以及远程会话界面、CLI/TUI、Web 控制台、引导流程 |
| 14 | [桌面应用风格规范](docs/14-控制台风格规范.md) | 侧边栏 + 工具栏的桌面应用外观、默认深色（石墨）：色彩与已核对的对比度、字体、控件、路由表、键盘、共享算力管理页（取代 12、13 中的视觉与导航部分） |
| 15 | [前端与 Rust 核心的接口](docs/15-前端与Rust核心接口.md) | LIVE / DEMO 分层、协议 v1、C ABI、命令与查询、各平台加载方式、真实 FFI 回归 |
| 16 | [后端实现与运行指南](docs/16-后端实现与运行指南.md) | 当前实现清单、启动与端到端操作、QUIC 配对、MCP 配置、安全边界、恢复与验证 |
| 17 | [真机实测指南](docs/17-真机实测指南.md) | 两台设备配对与传文件、跨网络（中继）、远程操作、三桌面算力融合的当前拓扑门槛与 API 核对清单、Android 真机步骤、结果回报模板 |
| 18 | [算力融合架构](docs/18-算力融合架构.md) | 把多台设备的 CPU / GPU 组成一个池：资源模型、规划器、融合传输、引擎面、模型分片库、网关、安全与隐私、故障恢复、分阶段验收（**F0–F4 已实现并有自动化验收；F5 界面与 MCP 已实现，视觉与真机运行未验证；F6–F7 待实现**） |
| 19 | [远程内存借用](docs/19-远程内存借用.md) | 远程块存储与回收 |
| 20 | [临时分享与沙箱](docs/20-临时分享与沙箱.md) | 只读监控、单次取件、授权、隔离脚本和跨端复测 |
| 21 | [终端与本机接入](docs/21-终端与本机接入.md) | 直连终端、文件、扩展与目录授权 |
| 22 | [本机工作台](docs/22-本机工作台.md) | 浏览器工作区、数据浏览和工具 |
| 23 | [终端审批与传输恢复](docs/23-终端审批与传输恢复.md) | 审批流程、连接恢复与续传 |
| 24 | [工作台连接与受控取件](docs/24-工作台连接与受控取件.md) | 数据源、沙箱、分享和授权 |
| 25 | [构建与验签](docs/25-构建与验签.md) | Android 发布签名、macOS 本地构建、Git 与分离签名验证 |
