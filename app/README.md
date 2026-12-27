# CET App（控制台客户端）

Flutter 客户端，终端风格控制台，默认深色。设计规范见 [docs/14](../docs/14-控制台风格规范.md)。
界面通过 `MeshRepository` 读取状态，通过 `LiveOperations` 执行真实文件与任务操作：

- **Rust 核心**（`crates/`）：通过 `dart:ffi` 加载。`local` 是持久化真实本机运行时，`demo` 是演示网格，协议见 [docs/15](../docs/15-前端与Rust核心接口.md)。
- **daemon / mesh 客户端**：连接独立 daemon 或通过持久 Rust QUIC 桥访问远端，按权限聚合最多 16 个节点。
- **纯 Dart 模拟**：Web 或演示模式缺少核心库时使用。真实模式启动失败不会回退模拟。

状态栏明确标记 `LIVE · rust` 或 `DEMO · rust/mock`。

## 运行

```bash
# 需要 Flutter 3.47+（本机装在 ~/.local/flutter）
export PATH="$HOME/.local/flutter/bin:$PATH"
cd app
flutter pub get
flutter run -d chrome          # Web：纯 Dart 模拟
```

要用 Rust 核心（桌面与 Android）：

```bash
scripts/build-core.sh host          # 编译本机动态库，macOS 同时构建原生 helper 到 target/debug/
cd app
flutter run -d macos --dart-define=CET_CORE=rust
# 本机自用不再要求 CET_DATA_DIR：缺省使用 ~/Library/Application Support/cet/core
# 需要隔离多份数据时再显式传 --dart-define=CET_DATA_DIR=/absolute/private/cet-ui
# 默认不传参数时是演示模式；强制模拟：flutter run --dart-define=CET_CORE=mock（Web 上用 ?core=mock）
```

macOS 还可以直接打一个双击即用的应用包（Rust 核心、native helper 一起放进 `.app` 并做本地 ad-hoc 签名）：

```bash
./scripts/build-macos-app.sh debug     # 或 release
open app/build/macos/Build/Products/Debug/cet_app.app
```

如果界面图标全部变成方框问号、终端回退到系统字体，先检查
`cet_app.app/Contents/Frameworks/App.framework/Resources/flutter_assets/fonts/` 是否为空——
资源拷贝中断会留下空目录。重新运行上面的构建脚本即可；脚本现在会在打包前校验字体是否齐全。

macOS、iOS 目标需要完整安装 Xcode（`flutter doctor` 会提示）。
FFI 内嵌模式不能与 `cetd` 同时打开同一数据目录。连接已有服务时使用 daemon 模式，GUI 不会再次打开数据库：

```bash
# 仓库根目录：
cargo build --locked -p cet -p cetd -p cet-ffi -p cet-sandbox
./target/debug/cetd --data-dir .cet-state --listen 127.0.0.1:0
# 另一个终端，从 app/ 执行：
flutter run -d macos --dart-define=CET_CORE=daemon \
  --dart-define=CET_DATA_DIR=/absolute/path/Connet-EveryThing/.cet-state
```

跨设备使用 `--dart-define=CET_CORE=mesh` 和 `--dart-define=CET_CONNECTIONS=/absolute/path/connections.json`。本机 owner 批准公钥绑定的邀请后，客户端 `cet pair <invite.json> --key <endpoint.key> --output <private_dir>` 会生成 `connections.json`、公共地址文件及 Pod 租户/viewer 令牌；GUI 可直接加载生成的配置。也可手动配置公钥白名单和令牌，样例见 [examples/connections.json](../examples/connections.json)。支持混合本机 daemon 和远端 QUIC，相对路径基于配置所在目录；不接受远程 owner。配对步骤、凭据重试与沙箱路径要求见 [docs/16](../docs/16-后端实现与运行指南.md)。

真实节点详情的「设备配对」面板提供 owner 查询、刷新、撤销与 CLI 操作说明，仅显示公开元数据；授权有效不代表设备在线。GUI 阻止普通审批入口消费邀请秘密，必须使用 CLI 的 `approve --save-invite` 保存邀请。当前新增界面回归状态见 docs/16。

LIVE 文件面板已接入真实上传记录、进度、状态标签、刷新和取消确认，仅对有文件权限的 Pod 开放；tenant 只看和取消自己凭据创建的记录，owner 可管理全部记录。上传由 CLI `cet upload` 创建，并支持 `--resume <transfer_id>` 续传；CLI 下载校验完整长度与 BLAKE3，拒绝覆盖已有文件且不支持断点续传。空态提供 CLI 操作说明，GUI 尚无文件选择上传功能；Web 仍是 DEMO。
MCP stdio 当前基线为 18 个只读工具，启用写入后增加 14 个写工具；传输 smoke 与 crash smoke 已纳入 CI，macOS 原生测试前会构建独立 `cet-native-helper`。

Web 仍仅支持演示；Android 已有前台服务和 MethodChannel 宿主生命周期骨架，但 Rust/QUIC 原生入口与网络绑定仍明确为未实现；iOS 仅提供控制端和 Network Extension/ReplayKit capability 边界。桌面 QUIC 通过 `cet rpc-stdio` 子进程运行。平台 ABI/FFI 或桌面编译成功只证明产物可生成，不能替代真机、后台生命周期、权限、签名和安装包运行验证。正式 macOS 应用需要将配置与凭据放在获准访问的位置，并配置随包 CLI、签名与沙箱。T2 所需的 `cet-native-helper` 放入 `Contents/MacOS/`，动态库放入 `Contents/Frameworks/`；开发期也可通过绝对路径环境变量 `CET_NATIVE_HELPER` 指定 helper。缺失、权限不安全或协议不匹配时 T2 不可用。当前已添加网络客户端 entitlement，未声称签名安装包已通过验证。移动端边界与构建限制见 [Android 宿主](android/README.md)、[iOS 宿主](ios/README.md) 和 [Dart platform contract](lib/platform/README.md)。

### 开发预览参数（仅 Web）

在一个平台上预览另一个平台的外观，直接打开某条路由：

```
http://localhost:xxxx/?platform=android|ios|macos|windows|linux
                      &theme=dark|light|system      # 默认 dark
                      &path=/shares/pods/desk/ml     # 任意路由
                      &view=topology                 # 设备页打开拓扑视图
```

## 路由与键盘

```
/  /nodes  /nodes/:node  /shares/{pods|jobs|inference|grants}  /shares/pods/:node/:pod  /audit  /settings
```

`1`–`5` 跳转 · `/` 或 `⌘K` 搜索与指令（可直接输入路径）· `[` `]` 后退前进 · `?` 帮助 · `Ctrl+Alt+Shift+Esc` 紧急收回。

## 测试

```bash
# 从仓库根目录先构建，避免真实联调测试被跳过：
cargo build --locked -p cet -p cetd -p cet-ffi -p cet-sandbox
cd app
flutter analyze
flutter test
```

- `test/router_test.dart`：路径解析、规范化、历史栈、面包屑、旧接口兼容。
- `test/core_repository_test.dart`：用测试替身验证 `CoreRepository`（快照与指标、曲线、命令编码、错误通路）和协议编解码的容错。
- `test/ffi_core_test.dart`：**契约测试**，真的加载 Rust 动态库，走完整的 FFI → JSON → 解码 → 仓库链路，并让整个应用跑在 Rust 核心上。没有动态库时自动跳过。
- `test/remote_core_test.dart`：真实双 daemon、QUIC、权限、路由、离线不重放、重启重连和撤销，以及传输帧校验。
- `test/pod_transfers_test.dart`：使用 fake backend 覆盖 LIVE 传输记录、进度、详情、权限过滤、取消确认、失败恢复及 Web DEMO 不请求真实传输；不代表真实 FFI 二进制上传测试。
- `test/pairings_ffi_test.dart`：真实 FFI 配对元数据、邀请审批保护与界面撤销；通过状态见 docs/16 的本次验证记录。
- `test/pod_workbench_test.dart`：手机/桌面宽度下通过界面创建真实目录与文件、提交 WASM 并查看 `42`。
- `test/layout_test.dart`：6 种窗口尺寸 × 5 个平台 × 明暗主题，遍历全部路由，任何溢出或构建异常都会失败。
- `test/interaction_test.dart`：演示审批（模拟生物识别）、键盘、指令面板、配对、创建与销毁 Pod、
  批量操作、取消任务、撤销授权、收回算力、远程会话、iPad 不提供远控入口。

## 结构

本轮 Flutter 全量 172/172、传输 UI 专项 26 项通过，`dart analyze lib test` 无问题；对应日志与平台边界见 [docs/16](../docs/16-后端实现与运行指南.md)。后端真实传输由 `scripts/smoke-transfers.py` 覆盖；CI 已纳入传输和 crash smoke，macOS 原生测试前构建独立 helper。

```
lib/
├── main.dart
├── app/            应用入口、后端选择（bootstrap）、设置（AppSettings，默认深色）、作用域（CetScope）
├── core/           与 Rust 核心的边界：协议镜像、CetCore/JsonCore、FFI、loopback/stdio 传输、多节点聚合、CoreRepository
├── platform/       移动端宿主生命周期抽象、MethodChannel wire schema、结构化 unsupported 状态
├── data/           领域模型、MeshRepository 接口、Mock 实现、高危目录判定（演示版）
├── design/
│   ├── tokens.dart     颜色 / 形状 / 间距 / 断点（ThemeExtension，深色与浅色两套）
│   ├── theme.dart      各平台 ThemeData、字体（JetBrains Mono NL）
│   └── widgets/        term.dart（面板 / 表格 / 量表 / 曲线 / 括号按钮 / 指标条）、
│                       cells.dart、状态、风险徽标、连线、审批卡片、分段选择器…
├── shell/          控制台外壳（顶栏 / 路由栏 / 状态栏 / 底部标签）、路由控制器、全局快捷键
└── features/       总览、设备、共享算力（Pod / 任务 / 推理 / 授权）、审计、设置、指令面板、配对、远程会话
assets/fonts/       JetBrains Mono NL 与终端用 JetBrainsMono Nerd Font Mono
                    （SIL OFL 1.1 / MIT，许可证见 OFL.txt、NerdFonts-LICENSE）
```

## 已实现 / 未实现

演示模式已实现：控制台外壳与路由（历史栈、面包屑、状态栏）；总览控制面板；设备表与详情（指标、路径、
为什么没有直连）、拓扑；共享算力管理（Pod 表的过滤 / 排序 / 批量操作，Pod 详情，任务取消，
推理端点，授权撤销与延期）；创建 Pod（高危目录即时校验）；调整配额、销毁 Pod；审批（生物识别模拟）；
审计日志；设置；指令面板；添加设备（二维码 + SAS 比对）；远程会话与被控指示器预览；紧急断开。

真实模式已接入：多节点 CPU/内存/网络、Pod/任务/审批和审计状态；连接权限与最近同步时间；文件目录导航、新建目录/文本、读取内容；WAT 任务提交与结果查看；Unix/macOS PTY 终端请求、宿主审批、自动发现、实时输入输出与关闭；macOS/Linux 屏幕帧请求、审批、图像显示与关闭；已探测成功的 macOS/Linux T2 Pod 原生任务申请、审批和输出。原生任务逐次由本机 owner 批准，限制为单进程、无网络，stdout/stderr 各限 64 KiB；RSS 与磁盘总量为看门狗软限制。创建、调整配额和销毁需后端审批；管理操作限 owner，tenant 仅操作授权 Pod，viewer 只读元数据。离线保留缓存并标明状态，普通写操作不会排队或自动重试。真实模式隐藏尚未实现的快照、租约延期和模拟扫码配对入口，不将模拟证书或 NAT 状态显示为实测。

macOS 通用动态库与原生 helper 已完成 x86_64/arm64 架构验证，完整 `.app` 未构建；各平台验证范围见 docs/16。

未实现（需要原生或核心支持）：GUI 内编辑连接配置/扫码配对、Android Rust/QUIC engine hook、Android 网络绑定、iOS Network Extension 与 ReplayKit Broadcast Upload Extension；macOS 签名应用、iOS、Windows、Linux 的完整应用打包；各平台托盘 / 菜单栏 / 小组件 / 快捷设置磁贴；
Windows/移动端 T2 与 T3；输入注入与高帧率桌面编码（当前只有低频屏幕帧）；真实生物识别；系统级被控指示器；多语言（目前文案写死为简体中文）；
自定义标题栏（需要 window_manager 一类的原生插件）；品牌色与状态色的对比度校验。
