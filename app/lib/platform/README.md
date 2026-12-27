# Platform host contract

`platform_host.dart` 是 Dart 侧统一抽象。`createPlatformHost()` 在 Android、iOS、macOS 返回 MethodChannel 实现，在 Web、Windows、Linux 返回 `UnsupportedPlatformHost`。选择通道不代表宿主已经运行；实际能力由原生注册和返回状态决定。

通道名为 `dev.cet.cet_app/host`，方法为：

| 方法 | 结果 |
| --- | --- |
| `start` | `PlatformHostStatus` |
| `stop` | `PlatformHostStatus` |
| `status` | `PlatformHostStatus` |
| `endSessions`（macOS 本地扩展） | `PlatformHostStatus`，结束远端交互会话但保留监听 |
| `requestPermissions` | Android 请求通知权限；macOS 通过 `permission` 参数选择 `screenRecording` 或 `accessibility`，仅由用户点击触发 |
| `bindNetwork` | 保留接口，未实现能力必须 fail-closed；macOS 不注册网络绑定方法 |

状态同时包含 `supported`、`canStart`、`canStop`、`state`、`errorCode`、`capabilities`、`constraints` 和 `details`。`supported` 表示平台实现存在，capability 的 `authorized` 表示用户/系统授权；两者都满足才可使用能力。缺少平台实现或 MethodChannel 注册失败时不会抛出未结构化的缺失实现异常，而是返回 `state: unsupported`。

## macOS 内置宿主

正常 `.app` 使用内嵌 local Core。在设置页的「Mac 宿主」点击「启动宿主」才创建 QUIC 端点，不会随启动应用或打开设置自动监听。UI 与宿主使用同一动态库、同一目录对应的 `Arc<LocalRuntime>`，无需另起同目录的 `cetd`。目录与 bootstrap 保持一致：优先使用构建时 `CET_DATA_DIR`，否则使用 `app/core_dir.dart` 的 `defaultCoreDataDir()`，即 `~/Library/Application Support/cet/core`。

`start` 参数使用 `dataDir`，可选 `relay`。运行后，`details.peerId` 是公开公钥，`details.address` 是公开 EndpointAddr JSON 字符串；设置页可查看并复制该地址。远端仍需公钥绑定、短码配对，以及每次查看/控制审批，启动宿主不等于授予远程访问。

Mac 宿主每秒在后台查询一次真实 owner 范围的 `RemoteViewList`，排除 `sessions[].is_local == true`，只把 `view_count` / `control_count` 汇总给本地 C ABI；通道对应字段为 `details.viewCount` / `details.controlCount`。待审批请求不计为活动会话，不返回 grant ID 或控制者身份，也不添加远程 RPC 字段。

有 peer 屏幕会话时，主工作区之外显示不可关闭的原生状态条：仅查看为蓝色，已批准控制为橙色；计数归零时隐藏。状态查询失败时不会把最后确认的活动会话静默隐藏，而是明确显示状态暂不可用。状态条不显示推测的分辨率、RTT 或身份。

状态条的「结束远端会话」调用本地 `endSessions`（C ABI `cet_host_end_sessions`），清理远端屏幕、控制、终端与待审批请求，保留监听及本机 Pods/后台任务。「停止宿主并断开远端」调用 `stop`，同时关闭监听。两者都不调用 `RecallAll`。

`capabilities.screenCapture` 实时检查屏幕录制授权，`capabilities.inputInjection` 实时检查辅助功能信任状态。未授权会明确显示，并提供用户主动点击的授权入口；普通状态查询和启动宿主不会请求这些权限。缺少录屏或辅助功能权限不阻止文件/PTY 宿主启动。用户在系统设置修改权限后，返回应用刷新状态，必要时重启应用。

`stop` 先关闭端点，再调用 `end_remote_sessions()` 退休远程会话，保留本地会话、Pods、后台工作和共享开关。正常退出应用也通过后台队列执行该清理，完成后才结束；失败或超时取消本次退出，允许重试。普通页面切换不会停止宿主。

原生宿主与 FfiCore 都优先使用本地进程环境中显式指定的绝对路径 `CET_FFI_LIB`，否则使用包内 `Contents/Frameworks/libcet_ffi.dylib`。原生集成测试应让两者使用同一路径；通道和远端请求不能指定动态库路径。

## 随包 CLI

`scripts/build-macos-app.sh` 构建并签名 `Contents/MacOS/cet`。`core/bundled_cli.dart` 的 `defaultCetCliPath()` 优先使用构建时 `CET_BIN`，否则从当前应用可执行文件定位同包 CLI，适用于 Finder 启动和搬移后的 `.app`；找不到可执行文件时返回空字符串，不猜测 PATH。

配对入口的默认 CLI 接线应使用该函数，而不是仅读取 `CET_BIN`：

```dart
import '../../core/bundled_cli.dart';

final _defaultCli = defaultCetCliPath();
```

## 当前 Android 交付范围

本轮常规 APK 对应正在验收的 ARM 模拟器，构建时明确指定 `--target-platform android-arm64`。交付检查以包内 `arm64-v8a/libcet_ffi.so` 为准，避免混入旧的其它 ABI `.so`；这不表示其它 ABI 已完成本轮验证。
