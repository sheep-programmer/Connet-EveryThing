# iOS 宿主边界

iOS 通过同一个 `dev.cet.cet_app/host` MethodChannel 返回控制端与系统能力状态。当前应用目标只作为控制端：

- `status` 返回 Network Extension、ReplayKit、屏幕共享和远程控制 capability。
- `start` / `stop` 固定返回 `ios_control_plane_only`，不会在应用目标内启动 Rust/QUIC 后台宿主。
- `bindNetwork` 固定返回 `network_extension_required`，不会调用未授权的网络绑定。
- Network Extension 需要单独的 Packet Tunnel/App Proxy 等 target、entitlement、签名和系统授权。
- ReplayKit 屏幕共享需要用户同意；跨进程广播还需要 Broadcast Upload Extension。当前工程没有添加这些扩展 target，因此 `screenShare` 为 unsupported。
- iOS 不提供被控端输入注入能力，`remoteControl` 为 unsupported。

`Runner/MobileHostChannel.swift` 是集成边界骨架，不声称已经完成 Network Extension、ReplayKit 广播、签名或后台运行。后续接入扩展时必须保持 Dart wire schema，并在能力未授权时继续返回结构化状态。

当前 macOS 环境不能完成 iOS 原生构建：`flutter doctor -v` 报告 Xcode 安装不完整，且 CocoaPods 未安装。具备完整 Xcode、CocoaPods、签名团队和相应 entitlements 后再执行：

```bash
cd app
flutter pub get
flutter build ios --no-codesign
```

上述命令成功也只能证明应用目标可编译；Network Extension、ReplayKit Broadcast Upload Extension、真机权限和后台生命周期仍需在对应签名 target 上单独验证。
