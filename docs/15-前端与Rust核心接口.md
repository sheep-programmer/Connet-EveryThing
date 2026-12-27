# 15 · 前端与 Rust 核心的接口

当前 Flutter 已接入真实本机 Rust 运行时、独立 daemon 和桌面多节点 QUIC，并单独保留演示模式。后端运行、远程连接、权限与限制见 [16 · 后端实现与运行指南](16-后端实现与运行指南.md)。本文件描述 Flutter / Rust 传输与 C ABI 边界。

## 1. 分层与模式

```text
Flutter features / shell / design
        ↓ MeshRepository + LiveOperations
        ├── MockMeshRepository：纯 Dart 演示
        └── CoreRepository
               ↓ CetCore / JsonCore
               ├── FfiCore → cet-ffi → Engine::Local / Demo
               └── RemoteMeshCore：按身份聚合工作区、路由命令与重连
                      ├── LocalRpcTransport → loopback TCP → cetd
                      └── StdioRpcTransport → cet rpc-stdio → iroh QUIC → cetd

cetd / Engine::Local → LocalRuntime → SQLite / 文件 / WASM / T2 / sysinfo
```

`MeshRepository` 保留同步读取、异步命令和变更通知；业务页面无需知道 Rust 指针。`cet-api` 定义权威协议，`protocol.dart` 负责 Dart 解码。选择 C ABI + JSON 使桌面、Android 与 iOS 共享同一组导出函数，不依赖桥接代码生成。

`cetd` 与 FFI 复用同一运行时实现。FFI 模式内嵌实例，不能与 daemon 同时打开同一数据目录；daemon/mesh 模式仅通过 RPC 连接现有实例，可与 CLI/MCP 同时使用。`JsonCore` 提供 `query`、`dispatchJson`、`accessFor` 与 `connections`；`LiveOperations` 将这些能力交给界面，工作区组件无需判断 FFI 或网络。

## 2. 启动方式

| `CET_CORE` | 行为 |
|---|---|
| `demo`（默认） | 优先加载 Rust 演示核心，缺库时回退 Dart 演示，显示原因 |
| `rust` / `local` | 真实 Rust 本机核心；必须设置 `CET_DATA_DIR`，失败显示错误，不回退模拟 |
| `daemon` | 通过 loopback 连接已有 cetd；设置 `CET_DATA_DIR` 或 `CET_CONNECTIONS` |
| `mesh` | 按 `CET_CONNECTIONS` 聚合 1–16 个 daemon / 桌面 QUIC 连接 |
| `mock` | 纯 Dart 演示 |

Web 不支持 `dart:ffi`；请求真实模式会报不支持，演示模式仍可使用。未知模式（包括旧值 `auto`）直接报错，避免拼写错误意外进入演示。

```bash
scripts/build-core.sh host
cd app
flutter run -d macos \
  --dart-define=CET_CORE=rust \
  --dart-define=CET_DATA_DIR=/absolute/private/cet-ui
```

`CET_DATA_DIR` 使用专用空目录，或先前由 CET 创建的运行目录。移动端应由原生宿主提供应用私有路径；开发期的 `dart-define` 不是完整移动端路径/权限方案。macOS Runner 也需要其 App Sandbox 允许访问的目录，随意指定沙箱外路径可能被系统拒绝。

状态徽标明确区分 `LIVE · rust` 和 `DEMO · rust/mock`；加载了 Rust 库并不自动代表数据是真实的。每个真实运行时提供一个本机节点，客户端可聚合多个授权视图；T0/T1 可用，T2 仅在 macOS/Linux 驱动真实探测成功后开放。macOS 已有执行验证，Linux aarch64 交叉 Clippy 通过不代表 Linux 执行验证。未知或缺失能力默认不支持；Windows/移动端 T2、屏幕采集、输入注入、远程终端、GPU、T3 仍不可用。

网络模式的连接配置、路径与权限见 [docs/16](16-后端实现与运行指南.md)。连接面板显示实际在线状态、角色和最近成功同步时间。离线保留历史状态、禁用操作并退避重连；不会重放写请求。共享开关只控制 owner 节点，离线节点的共享状态标为未知；有节点未确认时不宣称已全部收回。当前仅标注 QUIC 加密传输，不伪造 RTT、直连/中继路径或 NAT 类型。

CLI 邀请配对已实现：本机 owner 批准公钥绑定邀请，客户端 `cet pair <invite.json> --key <endpoint.key> --output <private_dir>` 生成 `connections.json`、`host-address.json`、`worker.token` 和重试状态，Flutter 通过 `CET_CONNECTIONS` 直接加载。配对走 `cet/pair/1`，业务仍走 `cet/control/1`；配对安全重试要求保留同一令牌和输出目录。此外支持一次性短码配对：`cet pair --code <CODE> --peer <公共地址文件> --key <endpoint.key> --output <private_dir>`（`invite` 审批后返回 `short_code`）。桌面 GUI 已有短码加入向导（`features/pairing/join_with_code_dialog.dart`，经 `core/pair_join.dart` 调用 `cet` 子进程，与 QUIC 桥接同一方式），移动端明确不可用；daemon/QUIC 聚合客户端可经 `ConnectionJoiner`/`RemoteMeshCore.addConnections` 免重启加载新配对节点；GUI 内扫码/SAS 与邀请文件导入仍未实现；`connections.json` 的 `"lan": true` 会让桥接进程带 `--lan` 做局域网发现，演示配对入口不代表真实后端流程。

真实节点详情已接入「设备配对」面板：在线 owner 可查看公开元数据、刷新与撤销，并打开 CLI 配对说明；viewer/tenant 不读取配对记录。「有效」只表示授权有效，不表示设备在线。界面不保留原始秘密响应，切换节点、权限或在线状态时清除旧记录；新增 FFI 回归的当前结果见 docs/16。

大文件传输已接入后端、CLI、MCP 与 GUI 基线。上传每块最多 64 KiB，支持用 transfer ID 续传，完成时校验 BLAKE3；下载分块读取，按 `.part` 与元数据本地续传，完整校验后才创建型发布。Flutter LIVE 文件面板自己发起上传与下载，并展示真实传输记录、进度、详情、刷新和取消确认；两条路径都只要求输入路径，尚未接入系统原生文件选择对话框。Web DEMO 不请求真实传输数据。

## 3. 协议 v1

- 字段、枚举使用 `snake_case`；时间戳是 Unix 毫秒，时长字段使用 `_s`。
- `Command`、`Query` 和 `CoreEvent` 使用 `type` 标签。
- ABI 和协议版本仍为 1；新增 `CoreInfo.mode`、查询入口、新命令属于增量扩展。新界面需要重编动态库以包含 `cet_core_query`。
- Dart 对未知事件类型忽略，对可选字段提供默认值。后端拒绝未知命令/查询字段。
- `CmdResult` 成功为 `{"ok":true,"data":...}`，失败为 `{"ok":false,"error":{"code":"...","message":"..."}}`。
- 真实后端错误码和边界以 docs/16 为准；演示核心的错误分类不完全相同，不能硬编码解析错误消息。

### 命令与审批

保留原 `approve`、`reject`、`recall_all`、`resume_sharing`、`set_pod_paused`、`create_pod`、`cancel_job`、`revoke_tenant`、`resize_pod`、`destroy_pod`、`check_location`。

新增 `create_directory`、`write_file`、`delete_file`、`rename_file`、`submit_job`、`submit_native_job`、`issue_token`、`revoke_token`、`create_pair_invite`、`revoke_pair_invite`、`alert_set`、`alert_remove`。`alert_set` 接收完整 `AlertRule`（`id`、`name`、`metric`、可选 `target`、`threshold`、`for_s`、`cooldown_s`、`enabled`），按 `id` 新增或替换，最多 64 条；`alert_remove` 删除不存在的规则会报错。两者均为 L2，仅本机 owner 可执行。完整参数以 `crates/cet-api` 的 `Command` 定义为准。`delete_file` 只删除单文件或空目录（拒绝递归），`rename_file` 在同卷内移动且拒绝覆盖已有目标；两者都是 L1、受 Pod 归属/租户作用域约束。Dart 的 `JsonCore.dispatchJson(Map)` 可调用增量命令；既有 `CetCore` 类型化接口保持兼容。邀请创建/撤销限本机 owner，兑换在独立配对传输中完成；FFI 内嵌模式不提供 QUIC 配对监听。

二进制上传命令为 `begin_upload`、`write_upload_chunk`、`write_upload_chunks`（一批连续分块，单次确认，最多 4 块）、`complete_upload` 和 `abort_upload`；Flutter 面板流式读取源文件（`UploadSource` 句柄，先按块增量算 BLAKE3，再按窗口逐批读取，整文件不进内存），按 `transfers` 通告的 `chunks_per_request` 决定每个请求携带几块，并在通告 `write_ahead_bytes` 时与 CLI 一样保持多个批次在途（每批一批分块、并发等待、确认只按连续前缀推进）；未通告时保持一次一批等确认。确认值是“已 fsync 的连续前缀”：后端也接受落在其后的写入，但应答只报前缀，因此任何没被确认的字节都不会被当成已收到。Flutter 的取消操作使用 `LiveOperations.execute` 传入原始 JSON；所有传输查询和命令携带 `pod_id` 做 Mesh 路由。仅有文件权限的 LIVE Pod 显示面板，tenant 限于自己凭据创建的上传记录，owner 可管理全部记录。

下载面板先查 `file_info` 取远端长度与 BLAKE3，再按在途字节预算（当前 4 MiB）折算并发请求数，逐窗口发出 `read_file_chunks`（同一窗口内按序写盘，`read_file_chunk` 是逐块退化路径），每个应答都核对 `offset`、`size_bytes`、`chunk` 长度、拼接字节数与 `eof`，不符即停止。字节顺序写入目标旁的 `.part`，同时增量计算 BLAKE3；中断、取消或失败都保留 `.part` 与 `.part.meta`，下次开始只请求剩余字节，并先读回已有前缀重新哈希。整文件摘要与远端 `blake3` 一致才发布：先确认目标仍不存在，再 `rename` 并删除元数据，因此不会覆盖已有文件；校验失败则连同 `.part` 一起删除。

真实模式的创建、调整配额、销毁、发放令牌、创建邀请和提交原生任务先返回 `pending_approval`，不会立刻完成。普通审批通过本机 owner 的审批面板批准后才产生实际变化。审批不可改参数，五分钟过期，最多执行一次。邀请秘密只返回一次，GUI 会阻止普通审批入口消费它并显示 CLI 说明；邀请必须使用 `cet approve <approval_id> --save-invite <file>` 批准并保存。

T2 Pod 支持请求原生任务，传入程序绝对路径和 JSON 参数数组；本机 owner 逐次审批后才执行。只允许无网络、单进程负载；stdout/stderr 各限 64 KiB，RSS 与目录总量由看门狗软限制，不是硬配额。原生结果包含退出状态、stdout/stderr、终止原因、耗时和峰值 RSS。T3、Pod 快照、租约延期目前明确拒绝。真实 UI 隐藏快照/分享链接和延期等演示入口；创建 Pod 使用 `managed` 根和 `net=none`。本机操作确认是普通确认框，不冒充系统生物识别。

### 查询

`info` 的 `capabilities` 是运行时事实，不是界面预设；这些探测（辅助功能权限、沙箱、GPU、屏幕、输入、PTY）在进程内只做一次并缓存，`LocalRuntime::open` 会在不持核心锁的启动路径上预热，因此首条 `info` 不会为了探测把所有其他请求挡在核心锁外，权限变化后需要重启程序才会反映到 `capabilities`。除 `screen_capture`、`input_injection`、`audio_capture`、`gpu` 和 `isolation_tiers` 外，还返回 `pty`、`clipboard`、`remote_desktop`、`semantic_control`、`background_host`。`audio_capture` 表示宿主能否采集一段有边界的 PCM（Android `tinycap`、Linux `arecord`、macOS `ffmpeg`）；它与屏幕帧共用同一个 remote-view 会话和授权，通过 `remote_view_audio` 查询取回，不做实时推流。真实宿主在对应驱动尚未接入时明确返回 `false`，Flutter 应隐藏入口并保留结构化的 `unsupported` 状态；能力为 `true` 也不等于授权，终端、剪贴板、画面和输入仍须分别经过 L3 权限与被控端确认。旧核心缺少这些可选字段时，Dart 默认按 `false` 解码。

`JsonCore.query(Map)` 返回 `CmdResult`，支持：

| `type` | 参数 | 返回内容 |
|---|---|---|
| `workspace` | 无 | `core`、`node_id`、`access` 和按角色过滤的 `snapshot` |
| `info` | 无 | 实际能力、节点 ID；仅 owner 返回 Pod 根与文件 API 限制 |
| `snapshot` | 无 | 节点、Pod、任务、审批、审计事件摘要 |
| `pairings` | 无 | 邀请状态、设备/Pod 绑定和授权期限，不含秘密；限本机 owner |
| `metrics` | `limit?` | 最近采样，最多 300 |
| `events` | `after?` | 带 cursor 的审计事件摘要 |
| `audit` | `after?`, `limit?` | 审计链片段与校验结果 |
| `alert_list` | 无 | 本机告警规则与最近 50 条触发记录（`rules`、`fired`），不含审计哈希；owner 与 viewer 可读 |
| `files` | `pod_id`, `path?` | 目录条目与用量 |
| `read_file` | `pod_id`, `path` | UTF-8 内容 |
| `job_output` | `job_id` | 任务状态及输出 |
| `transfers` | `pod_id` | 当前凭据可见的传输记录及分块/容量限制（`chunk_bytes` 是分块读写上限，`chunks_per_request` 是一个请求/应答可携带的分块数，`write_ahead_bytes` 是上传可越过已确认 offset 的上限，缺省表示只接受顺序写入） |
| `transfer` | `pod_id`, `transfer_id` | 当前凭据可见的单条传输记录 |
| `file_info` | `pod_id`, `path` | 文件大小与 BLAKE3 |
| `read_file_chunk` | `pod_id`, `path`, `offset`, `limit` | base64 分块；`limit` 上限由 `transfers` 通告的 `chunk_bytes` 给出（当前 262144），MCP 工具保守限制为 65536 |
| `read_file_chunks` | `pod_id`, `path`, `offset`, `limit`, `count` | 一段连续分块（`count` 不超过通告的 `chunks_per_request`，当前 4），`data_base64` 是数组，按序拼接即从 `offset` 起的数据；旧对端不认识该查询，客户端只在协商到批量能力后使用 |

告警触发会写入审计记录 `alert.<id>`（outcome `fired`），快照里的事件摘要归为 `alert` 类，活动页可直接按“告警”筛选；规则本身与触发值通过 `alert_list` 读取，见 [07 · 监控与遥测](07-监控与遥测.md)。前端侧 `CoreRepository` 实现 `AlertOperations`（`alerts()` 查询、`setAlert`/`removeAlert` 写入，均仅真实核心可用），审计页的告警面板据此渲染规则与触发记录并给出增删改对话框；viewer 只有读入口，演示仓库没有 `alertOperations`，面板整体隐藏。总览页的「待处理」面板把快照事件里的 `alert` 触发（最近 30 分钟、按标题去重）与审批、Pod 强制暂停并列展示，点击进入审计页。

### 集群查询、命令与审批

`ClusterOperations` 由 `CoreRepository` 与 `MockMeshRepository` 共同实现，Flutter 只在 `repo.cluster` 这一处取用；真实核心返回的数据不足时显示「未测量」或中文错误，不回退到演示值。当前用到的新增查询：

| `type` | 参数 | 返回内容 |
|---|---|---|
| `cluster_devices` | 无 | 设备、链路、节点与不可用主机原因；未测量的链路不带 `gbps` |
| `model_list` | 无 | 当前凭据可见的模型清单 |
| `cluster_preview` | `model_id`, `devices?`, `cuts?`, `sensitivity` | 每个候选阶段、能否放下、首 token、单请求/并发吞吐、瓶颈、基线 |
| `cluster_status` | `run_id?` | 运行记录与方案；省略时返回最新运行 |
| `cluster_plan_record` | `plan_id` | 未过期方案记录 |
| `cluster_metrics` | `run_id` | 队列、活跃、最近 token/s、阶段耗时、跳延迟与 Serving endpoint |
| `stage_status` | `run_id`, `stage` | 单阶段的加载字节、KV、序列、心跳、前向次数与最近耗时 |

新增命令：`cluster_plan`（只规划）、`cluster_start`（L4，本机 owner 审批后执行）、`cluster_stop`（按 `drain_seconds` 排空）。`cluster_start` 在批准前返回 `{"status":"pending_approval","approval_id":"…"}`；批准命令返回被批准命令的数据，令牌签发同样只在批准者一侧拿到一次。界面启动流程因此先显示审批，再轮询 `cluster_status` 与 `stage_status`（500 ms，最长 120 秒）。

测试对话在 `features/cluster/test_dialog.dart`：令牌只保存在对话框的 State 和请求的 `Authorization` 头里，不写设置、日志或请求体。真实传输使用 `dart:io` 的 `HttpClient` 读取 SSE，避免新增 `package:http` 依赖；演示传输不联网并明确标注「演示」。签发测试令牌需要 `pod_id`，当前传本机节点 ID 作为名义归属，核心只校验存在性。

这些 FFI 查询使用本机 owner 权限。RPC/CLI/MCP 的同类查询经过运行时令牌授权，`workspace` 是租户读取当前节点指标与自己 Pod/任务的入口；全局 `snapshot` 不向 tenant 开放。

网络聚合模式按 `pod_id`、`job_id`、审批 `id` 或 `node_id` 路由；没有对象 ID 的查询通过客户端专用 `_node_id` 选择节点，此字段在发往服务端前删除。目标不存在或有歧义时拒绝请求，不会随意选一台设备。界面检查 `accessFor` 隐藏无权限操作，服务器仍是最终授权方。

### 应用接入（macOS 基线）

`AppOperations` 由 `CoreAppOperations`（包装 `LiveOperations`，按 `_node_id` 路由到目标设备）与演示仓库实现；`repo.appOperations` 为空时界面不显示应用区块。真实核心返回的错误原样显示为中文，演示仓库的数据明确标注「演示数据」，演示中不会真的启动应用。

| `type` | 参数 | 返回内容 |
|---|---|---|
| `app_list` | 无 | `supported`、`reason`、`accessibility_trusted` 与应用数组（`bundle_id`、`name`、`version`、`path`） |
| `app_front` | （无） | 前台应用的 `bundle_id`、`name`、`sensitive`；仅 macOS，其余平台返回「暂不支持」 |
| `app_ui_tree` | `bundle_id` | 前窗口的元素树；密码框 `value` 为 `null` 且 `secure: true`；`truncated` 表示超出上限 |
| `app_logs` | `bundle_id`、`minutes?`（默认 15）、`limit?`（默认 100）、`contains?` | 应用可执行文件最近的日志行，敏感值已遮蔽；`truncated` 表示超出行数上限 |
| `app_launch`（L3） | `bundle_id` | 待审批时返回 `pending_approval` 与 `approval_id`；批准后执行 `open -b` |
| `app_ui_act`（L3） | `request`（`bundle_id`、`action`，以及 `element` + `expect_role` + `expect_name?` 或 `find`{`role`、`name`}；可选 `expect_window`） | `press` 或 `set_text`；界面变化或前窗口标题不符时拒绝；`find` 要求当前界面恰好一个匹配 |

应用查询（`app_list`、`app_front`、`app_ui_tree`、`app_logs`）只对本机 owner 开放，租户与观察者在授权层被拒绝。应用写命令（`app_launch`、`app_ui_act`）允许租户凭据申请，但每一次都进入宿主 owner 的审批队列，不做长期授权，审批队列里记录的申请者是那个远端凭据，由宿主 owner 决定批准或拒绝。macOS、Linux（`.desktop` + AT-SPI2）与 Windows（UI Automation）都有真实驱动；其它平台返回 `supported: false` 与原因，不返回空列表冒充成功。Linux 与 Windows 的真机验证范围见 [06 · 远程操作](06-远程操作.md)。

### 事件

`snapshot` 用于结构变化，`metrics` 用于实际指标（当前含本机 CPU/内存/网络、活动任务的已用时长，以及正在运行的 T2 原生任务的 Pod 级 CPU/内存；空闲 Pod 与 WASM 任务不写入 `pods`；原生任务期间采样由沙箱回调约每 250 ms 推进，同时写入快照的 Pod 字段并标记 `measured`，远程端轮询 `workspace` 也能看到），`error` 表示核心异步错误。真实运行时事件队列最多 64 条，演示核心保留旧队列规则；长时间不读取可能丢旧事件，应重新取 snapshot。`CoreRepository` 按节点 ID 保留最近 60 点的界面曲线，打开时先用 `metrics` 查询（最多 300 个真实采样，丢弃未就绪帧）预填，避免首屏从空白开始；查询失败只影响预填，不影响实时曲线。

默认后台周期 1000ms，可配置 250–60000ms；`tick_ms=0` 关闭自动线程，供测试手动推进。当前指标采集和任务调度共用 worker；解释执行期间可能延后采样，不是硬实时监控系统。远程客户端独立按 250–60000ms 的周期拉取工作区，默认 1000ms；每个成功响应产生一个快照与该节点的指标事件，离线缓存不推进曲线。RPC 连接异常会标记节点离线并按 2–30 秒退避重试；stdio 桥接的请求超时会清除本地 pending 状态，写请求不会重放。

## 4. C ABI v1

```c
uint32_t cet_abi_version(void);
CoreHandle* cet_core_new(const char* config_json);
void cet_core_free(CoreHandle*);

char* cet_core_info(const CoreHandle*);
char* cet_core_snapshot(const CoreHandle*);
char* cet_core_dispatch(const CoreHandle*, const char* command_json);
char* cet_core_query(const CoreHandle*, const char* query_json);
char* cet_core_poll(const CoreHandle*);
void cet_core_tick(const CoreHandle*);
void cet_string_free(char*);
```

真实配置示例：

```json
{"mode":"local","data_dir":"/absolute/private/cet-ui","tick_ms":1000}
```

演示配置：`{"mode":"demo","tick_ms":1000,"seed":7}`。`pod_root` 为真实配置的可选专用根。默认模式是 local，省略 `data_dir`（包括给 `cet_core_new` 传 NULL）会失败，返回空指针。创建失败目前通过空指针报告，尚未添加详细 last-error ABI。

所有返回的字符串都必须通过 `cet_string_free` 释放；句柄只释放一次，不能与其他调用并发销毁。返回 JSON 的函数捕获 Rust panic；空指针和非法输入返回错误。调用者仍必须保证 C 指针有效、字符串 NUL 结尾，`catch_unwind` 不能防止无效指针引发的未定义行为。

`poll` 只应有一个消费者。内部有锁，但 Dart FFI 调用目前同步执行；未来大文件和高并发场景应迁移到独立 isolate 或 daemon RPC，不能把长耗时操作留在界面线程。

## 5. 跨平台产物与加载

| 平台 | 产物 | 集成位置 |
|---|---|---|
| macOS | `libcet_ffi.dylib` + `cet-native-helper` | 动态库放 App 的 `Contents/Frameworks/`，T2 helper 放 `Contents/MacOS/`；需配置签名与沙箱权限 |
| Windows | `cet_ffi.dll` | 可执行文件旁 |
| Linux | `libcet_ffi.so` | bundle 的 `lib/`，匹配 loader 路径 |
| Android | `libcet_ffi.so` | `jniLibs/arm64-v8a`、`armeabi-v7a`、`x86_64` |
| iOS | `libcet_ffi.a` | 静态链接 Runner、保留导出符号，使用 `DynamicLibrary.process()` |
| Web | 无 | 使用 Dart 演示；没有浏览器真实后端适配 |

动态库查找顺序与当前 Flutter loader 一致：

1. 调用方传入的显式 `libraryPath`；
2. `CET_FFI_LIB` 环境变量；
3. iOS 的 `DynamicLibrary.process()`（Rust 静态链接到 Runner 时使用）；
4. 发布包标准位置：macOS `Contents/Frameworks/libcet_ffi.dylib`，Linux bundle 的 `lib/libcet_ffi.so` 或可执行文件旁，Windows 可执行文件旁的 `cet_ffi.dll`，以及 Android/带 rpath 环境可解析的裸库名；
5. 开发目录向上搜索 `target/release`、`target/debug`。

Web 没有 dart:ffi，`CET_CORE=rust|local` 会直接显示不支持，`CET_CORE=daemon|mesh` 也会直接拒绝；Web 只保留 demo/mock 演示模式。桌面从 Finder、开始菜单或 Linux desktop 文件启动时不依赖当前工作目录。切换后端版本时可显式指定 `CET_FFI_LIB`，避免意外加载旧 release 库。动态库被复制到包内并不等于签名、沙箱权限和加载已完成；macOS app bundle、Android/iOS 原生宿主和安装包仍需在目标设备上验证。

macOS T2 通过独立 `cet-native-helper` 监管原生进程；helper 从新进程启动后再创建 payload，不在多线程 FFI 宿主的 `pre_exec` 中嵌套 fork。查找范围为当前可执行文件旁或 FFI 动态库旁，debug 测试也可从 `target/debug` 找到；不搜索 PATH 或任意当前目录。可用绝对路径环境变量 `CET_NATIVE_HELPER` 显式指定。helper 必须为当前用户/root 所有的普通可执行文件，非符号链接且不可由组/其他用户写入；缺失、权限或协议检查失败时不开放 T2。`scripts/build-core.sh host` 在 macOS 同时构建 helper，`macos` 输出通用动态库及 helper；完整安装包尚待签名与实机验证。

```bash
scripts/build-core.sh host [--release]
scripts/build-core.sh android
scripts/build-core.sh macos
scripts/build-core.sh ios
scripts/build-core.sh check
```

Android 需要 NDK 和 cargo-ndk；Apple 完整应用打包需要 Xcode；Windows/Linux 需要各自工具链。库编译成功不能代替后台服务、签名、权限和实机运行测试。当前验证矩阵见 docs/16。

## 6. 回归测试

`cargo test --locked --workspace` 验证协议、真实运行时、作用域、存储、文件、WASM、T2、邀请配对、网络和 FFI。`python3 scripts/smoke-backend.py` 验证真实 daemon/CLI/MCP/QUIC 进程闭环；`python3 scripts/smoke-pairing.py` 验证公钥绑定配对、保存配置、同令牌重试、作用域、盗用令牌拒绝、重启与撤销；`python3 scripts/smoke-transfers.py` 验证真实二进制上传、上传续传/重启恢复、下载校验、权限、取消、MCP profile 与空文件。`python3 scripts/smoke-native-crash.py` 在 macOS 验证 daemon 被 SIGKILL 后 payload/helper 退出、重启任务失败且不重放，其他平台明确跳过。支持 T2 的 CI 必须设置 `CET_REQUIRE_NATIVE_TESTS=1` 跑原生边界测试，不能把探测失败后的跳过视为执行通过。

`flutter test test/ffi_core_test.dart` 会真正加载动态库，分别验证演示兼容与 local 模式：真实单节点、审批前不创建 Pod、文件落盘、WASM42、关闭重开后读回数据。`pod_workbench_test.dart` 在 390/1280 宽度下实际通过 GUI 操作 Rust 文件和任务，并在 T2 可用时验证原生任务先审批后执行与输出展示。`remote_core_test.dart` 启动真实双 daemon 与 QUIC CLI 子进程，验证聚合、目标路由、租户边界、重启重连、撤销和不重放写操作，同时覆盖分片、超长、错 ID 和截断帧。其他 widget/layout 测试使用演示数据覆盖界面行为。

`pairings_ffi_test.dart` 连接真实本机核心，检查邀请审批保护、公开配对元数据与界面撤销；`pod_transfers_test.dart` 使用 fake backend，覆盖 LIVE 传输记录、进度、详情、权限过滤与取消确认，以及上传/下载面板的分块顺序、`.part` 续传、校验失败丢弃与路径拒绝，不是实际二进制传输的 FFI 测试；`download_sink_test.dart` 在临时目录验证本机接收端的创建型发布与元数据辨识。集群界面用 `cluster_models_test`、`cluster_repository_test`、`cluster_page_test`、`cluster_preview_test`、`cluster_run_test` 与 `cluster_entry_test` 覆盖数据解码、真实查询映射、选设备/模型、拖动预测、启动审批/阶段进度/停止/重新规划、入口与总览卡；这些是替身测试，不是三物理机运行证据。两者均已纳入通过的 Flutter 全量回归；测试计数与平台验证统一记录在 docs/16。

缺少库或 CLI/daemon 时对应集成测试会跳过；macOS 缺少 helper 时 T2 也不可用。因此检查前先执行 `cargo build --locked -p cet -p cetd -p cet-ffi -p cet-sandbox`，不能把跳过的结果视作跨语言测试通过。CI 的 Linux Flutter job 先构建库与 CLI/daemon；macOS Rust job 另在原生测试前显式构建 helper。
