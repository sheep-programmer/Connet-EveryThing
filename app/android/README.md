# Android 宿主骨架

Android 通过 `dev.cet.cet_app/host` MethodChannel 暴露移动端宿主生命周期入口：

- `start` 启动 `RustQuicHostService`，服务先创建低重要性通知并调用 `startForeground`。
- `stop` 停止前台服务。
- `status` 返回统一的状态、错误码和 capability map。
- `bindNetwork` 保留网络绑定接口，但当前固定返回 `network_binding_placeholder` 并 fail-closed。

`POST_NOTIFICATIONS`、通知开关或 `FOREGROUND_SERVICE` 不可用时，`start` 不会启动服务，状态为 `blocked`，并带有结构化的 `errorCode`。服务使用 `START_NOT_STICKY`，避免系统在授权状态不明时自动恢复。

前台服务通过 `MobileMeshBridge` 调用 `cet-ffi` 的 JNI 入口启动真实 Rust 节点和 iroh 端点，`rustQuicHost` capability 在端点就绪后才为 usable。前台服务运行不代表对端已能连入或网络已绑定。Android 13 起前台服务需要通知权限：设置页的“授予通知权限”会弹出系统请求。设备端验证见 `scripts/test-android-device.sh`。

在仓库根目录运行以下本地检查。

```bash
cd app
flutter analyze
flutter build apk --debug
```

需要 Android SDK、JDK 和已接受的 Android SDK licenses。真机仍需验证 Android 版本、通知授权、后台启动限制、安装包签名和服务实际存活时间。

发布包的签名配置见[构建与验签说明](../../docs/25-构建与验签.md)。
