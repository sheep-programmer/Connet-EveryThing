import Flutter
import NetworkExtension
import ReplayKit
import UIKit

/// iOS boundary for the shared CET host channel.
///
/// iOS does not provide an Android-style foreground service. A QUIC host would
/// need a separately signed Network Extension target, while screen sharing
/// would need a user-approved ReplayKit flow and a Broadcast Upload Extension.
/// This app target therefore remains a control client and reports those
/// boundaries explicitly instead of pretending to start a background host.
final class MobileHostChannel: NSObject {
  #if CET_NATIVE
  private var client: MeshClientChannel?
  #endif
  static let channelName = "dev.cet.cet_app/host"

  func register(messenger: FlutterBinaryMessenger) {
    #if CET_NATIVE
    client = MeshClientChannel(messenger)
    #endif
    let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result([
          "platform": "ios",
          "state": "unsupported",
          "supported": false,
          "canStart": false,
          "canStop": false,
          "errorCode": "channel_owner_unavailable",
          "message": "iOS 宿主通道未初始化",
        ])
        return
      }
      self.handle(call: call, result: result)
    }
  }

  private func handle(call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    #if CET_NATIVE
    case "applicationFilesDirectory":
      result(try? MeshClientChannel.files().path)
    #endif
    case "applicationHomeDirectory":
      result(NSHomeDirectory())
    case "status":
      result(status())
    case "start", "stop":
      result(status(errorCode: "ios_control_plane_only"))
    case "bindNetwork":
      result(status(errorCode: "network_extension_required"))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func status(errorCode: String? = nil) -> [String: Any] {
    let screenRecordingAvailable = RPScreenRecorder.shared().isAvailable
    let effectiveErrorCode = errorCode ?? "ios_control_plane_only"
    let effectiveMessage: String
    switch effectiveErrorCode {
    case "network_extension_required":
      effectiveMessage = "iOS 网络绑定需要单独签名的 Network Extension，当前应用未配置"
    default:
      effectiveMessage = "iOS 移动端仅提供控制端；Rust/QUIC 宿主生命周期不可在此应用目标启动"
    }

    return [
      "platform": "ios",
      "state": "unsupported",
      "supported": false,
      "canStart": false,
      "canStop": false,
      "capabilities": [
        "controlPlane": capability(
          supported: true,
          authorized: true,
          reasonCode: nil,
          message: "可发送控制请求并读取宿主状态"
        ),
        "rustQuicHost": capability(
          supported: false,
          authorized: false,
          reasonCode: "ios_control_plane_only",
          message: "iOS 应用目标不承载 Rust/QUIC 后台宿主"
        ),
        "networkExtension": capability(
          supported: false,
          authorized: false,
          reasonCode: "network_extension_target_missing",
          message: "需要 Network Extension target、entitlement、签名和系统授权"
        ),
        "networkBinding": capability(
          supported: false,
          authorized: false,
          reasonCode: "network_extension_required",
          message: "当前没有可授权的网络绑定实现"
        ),
        "replayKit": capability(
          supported: true,
          authorized: false,
          reasonCode: "user_consent_required",
          message: "ReplayKit 是否可用取决于系统状态和用户同意"
        ),
        "screenShare": capability(
          supported: false,
          authorized: false,
          reasonCode: "broadcast_upload_extension_missing",
          message: "屏幕共享还需要 Broadcast Upload Extension 和用户明确授权"
        ),
        "remoteControl": capability(
          supported: false,
          authorized: false,
          reasonCode: "ios_control_plane_only",
          message: "iOS 不提供被控端输入注入能力"
        ),
      ],
      "errorCode": effectiveErrorCode,
      "message": effectiveMessage,
      "constraints": [
        "control_plane_only",
        "network_extension_requires_separate_signed_target",
        "screen_share_requires_replaykit_consent_and_broadcast_upload_extension",
        "no_background_quic_host_in_application_target",
      ],
      "details": [
        "networkExtensionTarget": "not_configured",
        "replayKitBroadcastUploadExtension": "not_configured",
        "screenRecordingAvailable": screenRecordingAvailable,
      ],
    ]
  }

  private func capability(
    supported: Bool,
    authorized: Bool,
    reasonCode: String?,
    message: String?
  ) -> [String: Any] {
    var value: [String: Any] = [
      "supported": supported,
      "authorized": authorized,
    ]
    if let reasonCode {
      value["reasonCode"] = reasonCode
    }
    if let message {
      value["message"] = message
    }
    return value
  }
}

#if CET_NATIVE
// The control client uses a separate private root. It never opens the local
// host, even if the peer asks for a screen or input capability.
private final class MeshClientChannel {
  private let queue = DispatchQueue(label: "dev.cet.mesh", qos: .userInitiated, attributes: .concurrent)
  private var handles = Set<Int64>()
  private var pending = 0

  static func files() throws -> URL {
    let manager = FileManager.default
    var path = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                               appropriateFor: nil, create: true).appendingPathComponent("MeshClient")
    try manager.createDirectory(at: path, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
    var flags = URLResourceValues()
    flags.isExcludedFromBackup = true
    try path.setResourceValues(flags)
    return path.resolvingSymlinksInPath()
  }

  init(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dev.cet.cet_app/mesh_client", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(FlutterMethodNotImplemented); return }
      self.handle(call, reply)
    }
  }

  private static func invoke(_ method: String, _ text: String) -> String? {
    guard let p = cet_ios_mesh(method, text) else { return nil }
    defer { cet_string_free(p) }
    return String(validatingUTF8: p)
  }

  private func handle(_ call: FlutterMethodCall, _ reply: @escaping FlutterResult) {
    let method = call.method
    let failure = FlutterError(code: "transport", message: "节点连接不可用", details: nil)
    guard var args = call.arguments as? [String: Any] else { reply(failure); return }
    guard pending < 32 || method == "close" else { reply(failure); return }
    switch method {
    case "open", "generateKey", "pairCode":
      guard let directory = try? Self.files() else { reply(failure); return }
      args["private_dir"] = directory.path
    case "close", "call":
      guard let handle = (args["handle"] as? NSNumber)?.int64Value, handles.contains(handle)
      else { reply(failure); return }
      if method == "close" { handles.remove(handle) }
    default:
      reply(FlutterMethodNotImplemented)
      return
    }
    guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.withoutEscapingSlashes]),
          data.count <= (method == "call" ? 4194560 : 65536),
          let text = String(data: data, encoding: .utf8) else { reply(failure); return }
    pending += 1
    queue.async {
      let response = Self.invoke(method, text)
      DispatchQueue.main.async {
        self.pending -= 1
        guard let response else { reply(failure); return }
        if method == "open" {
          guard let json = try? JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any],
                let handle = (json["handle"] as? NSNumber)?.int64Value, handle > 0
          else { reply(failure); return }
          self.handles.insert(handle)
          reply(handle)
        } else if method == "close" {
          reply(nil)
        } else {
          reply(response)
        }
      }
    }
  }

  deinit {
    let remaining = handles
    queue.async {
      for handle in remaining {
        _ = MeshClientChannel.invoke("close", "{\"handle\":\(handle)}")
      }
    }
  }
}
#endif
