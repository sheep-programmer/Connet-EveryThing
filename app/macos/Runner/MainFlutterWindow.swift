import Cocoa
import FlutterMacOS
import AVFoundation
import UniformTypeIdentifiers
import Darwin
import CoreGraphics
import ApplicationServices
import CoreFoundation

class MainFlutterWindow: NSWindow {
  private var serialChannel: SerialChannel?
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    serialChannel = SerialChannel(flutterViewController.engine.binaryMessenger)
    RegisterGeneratedPlugins(registry: flutterViewController)
    let windowChannel = FlutterMethodChannel(
      name: "dev.cet.cet_app/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    windowChannel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setAppearance" else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.arguments as? String {
      case "dark": self?.appearance = NSAppearance(named: .darkAqua)
      case "light": self?.appearance = NSAppearance(named: .aqua)
      default: self?.appearance = nil
      }
      result(nil)
    }
    remoteMedia = RemoteMediaPlayer(messenger: flutterViewController.engine.binaryMessenger)
    nativeHost = NativeHostChannel(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()

    self.title = "CET"
    self.titlebarAppearsTransparent = true
    self.titlebarSeparatorStyle = .none
    self.minSize = NSSize(width: 680, height: 480)
    let frameName = "CetMainWindow"
    if !self.setFrameUsingName(frameName) {
      self.setContentSize(NSSize(width: 1280, height: 820))
      self.center()
    }
    self.setFrameAutosaveName(frameName)
  }
  private var remoteMedia: RemoteMediaPlayer?
  private var nativeHost: NativeHostChannel?
}

/// Uses the exact bundled image loaded by dart:ffi, so Rust's runtime registry
/// and host singleton are shared. No daemon process or listener is auto-started.
private final class NativeHostChannel {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dev.cet.cet_app/host", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      guard ["start", "stop", "status", "endSessions", "requestPermissions"].contains(call.method) else {
        result(FlutterMethodNotImplemented); return
      }
      let method = call.method
      let options = call.arguments as? [String: Any] ?? [:]
      if method == "requestPermissions" {
        guard let permission = options["permission"] as? String,
              ["screenRecording", "accessibility"].contains(permission) else {
          result(FlutterError(code: "invalid_permission", message: "请选择要授予的系统权限", details: nil))
          return
        }
        // Only this explicit user action may request TCC authorization. Ordinary
        // status/start calls below use read-only preflight/trust checks.
        DispatchQueue.main.async {
          if permission == "screenRecording" {
            _ = CGRequestScreenCaptureAccess()
          } else {
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(prompt as CFDictionary)
          }
          self.perform("status", options: [:], result: result)
        }
        return
      }
      self.perform(method, options: options, result: result)
    }
    MacHostLifecycle.startMonitoring()
  }

  private func perform(_ method: String, options: [String: Any], result: @escaping FlutterResult) {
    MacHostLifecycle.perform(method, options: options, result: result)
  }
}

/// Own the native queue/library for the process, independent of page/window
/// lifetime. AppDelegate enqueues cleanup after all previous host operations.
enum MacHostLifecycle {
  private static let queue = DispatchQueue(label: "dev.cet.cet_app.host")
  private static var bindings: NativeHostBindings?
  private static var terminating = false
  private static var monitor: DispatchSourceTimer?
  // Accessed only on the main queue. Native queries stay on `queue`.
  private static var indicator: PeerSessionIndicator?

  static func startMonitoring() {
    queue.async {
      guard monitor == nil else { return }
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
      timer.setEventHandler {
        guard !terminating else { return }
        do {
          if bindings == nil { bindings = try NativeHostBindings() }
          publish(try bindings!.invoke("status", options: [:]))
        } catch { publish(nil) }
      }
      monitor = timer
      timer.resume()
    }
  }

  private static func publish(_ status: [String: Any]?) {
    DispatchQueue.main.async {
      if indicator == nil { indicator = PeerSessionIndicator() }
      indicator!.update(status)
    }
  }

  static func perform(_ method: String, options: [String: Any], result: @escaping FlutterResult) {
    queue.async {
      do {
        if terminating && method == "start" { throw NativeHostError.terminating }
        if bindings == nil { bindings = try NativeHostBindings() }
        let value = try bindings!.invoke(method, options: options)
        publish(value)
        DispatchQueue.main.async { result(value) }
      } catch {
        publish(nil)
        DispatchQueue.main.async {
          result(FlutterError(code: "native_host_failed",
            message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  static func stopForTermination(_ completion: @escaping (Bool) -> Void) {
    queue.async {
      terminating = true
      // No channel operation loaded a native image, so no channel-started host
      // exists. Unbundled demo/test runners must still be able to quit.
      guard let bindings = bindings else {
        DispatchQueue.main.async { completion(true) }
        return
      }
      let success: Bool
      do {
        let value = try bindings.invoke("stop", options: [:])
        publish(value)
        success = value["state"] as? String == "stopped"
        if !success { NSLog("CET host cleanup: %@", value["message"] as? String ?? "stop failed") }
      } catch {
        success = false
        NSLog("CET host cleanup: %@", error.localizedDescription)
      }
      DispatchQueue.main.async { completion(success) }
    }
  }

  static func cancelTermination() {
    queue.async { terminating = false }
  }
}

private enum NativeHostError: LocalizedError {
  case unavailable, invalidConfig, invalidResponse, terminating
  var errorDescription: String? {
    switch self {
    case .unavailable: return "应用包缺少兼容的 Rust 宿主，请用打包脚本重新构建"
    case .invalidConfig: return "宿主需要与本机核心一致的绝对运行目录"
    case .invalidResponse: return "Rust 宿主返回了无效或过大的状态"
    case .terminating: return "正在停止宿主并退出应用"
    }
  }
}

private final class NativeHostBindings {
  private typealias Start = @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
  private typealias Read = @convention(c) () -> UnsafeMutablePointer<CChar>?
  private typealias Free = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
  private let start: Start
  private let status: Read
  private let stop: Read
  private let endSessions: Read
  private let free: Free

  init() throws {
    // Match FfiCore._loadLibrary. Only a local process environment override is
    // accepted; MethodChannel/remote options cannot select a library image.
    let url: URL?
    if let override = ProcessInfo.processInfo.environment["CET_FFI_LIB"], !override.isEmpty {
      guard override.hasPrefix("/") else { throw NativeHostError.unavailable }
      url = URL(fileURLWithPath: override)
    } else {
      url = Bundle.main.privateFrameworksURL?.appendingPathComponent("libcet_ffi.dylib")
    }
    guard let url = url,
          let image = dlopen(url.resolvingSymlinksInPath().path, RTLD_NOW | RTLD_LOCAL) else {
      throw NativeHostError.unavailable
    }
    func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
      guard let address = dlsym(image, name) else { throw NativeHostError.unavailable }
      return unsafeBitCast(address, to: T.self)
    }
    do {
      start = try symbol("cet_host_start", Start.self)
      status = try symbol("cet_host_status", Read.self)
      stop = try symbol("cet_host_stop", Read.self)
      endSessions = try symbol("cet_host_end_sessions", Read.self)
      free = try symbol("cet_string_free", Free.self)
    } catch {
      dlclose(image)
      throw error
    }
    // Keep this dlopen reference for process lifetime: a running Rust host owns
    // worker threads even if a Flutter window/engine is subsequently destroyed.
  }

  private func read(_ pointer: UnsafeMutablePointer<CChar>?) throws -> [String: Any] {
    guard let pointer = pointer else { throw NativeHostError.invalidResponse }
    defer { free(pointer) }
    let length = strnlen(pointer, 65_537)
    guard length <= 65_536 else { throw NativeHostError.invalidResponse }
    let data = Data(bytes: pointer, count: length)
    guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw NativeHostError.invalidResponse
    }
    return value
  }

  func invoke(_ method: String, options: [String: Any]) throws -> [String: Any] {
    let raw: [String: Any]
    switch method {
    case "start":
      guard let directory = options["dataDir"] as? String,
            directory.hasPrefix("/"), directory.utf8.count <= 4096 else {
        throw NativeHostError.invalidConfig
      }
      var config: [String: Any] = ["data_dir": directory]
      if let relay = options["relay"] as? String, !relay.isEmpty { config["relay"] = relay }
      let data = try JSONSerialization.data(withJSONObject: config)
      guard data.count <= 65_536, let text = String(data: data, encoding: .utf8) else {
        throw NativeHostError.invalidConfig
      }
      raw = try text.withCString { try read(start($0)) }
    case "stop": raw = try read(stop())
    case "endSessions": raw = try read(endSessions())
    default: raw = try read(status())
    }
    let state = raw["state"] as? String ?? "failed"
    let running = raw["ok"] as? Bool == true && state == "running"
    let active = raw["peer_id"] as? String != nil
    let error = raw["error"] as? [String: Any]
    let screenAuthorized = CGPreflightScreenCaptureAccess()
    let inputAuthorized = AXIsProcessTrusted()
    let address: String
    if let value = raw["address"] as? [String: Any] {
      address = String(data: try JSONSerialization.data(withJSONObject: value, options: .sortedKeys),
                       encoding: .utf8) ?? ""
    } else { address = "" }
    var details: [String: Any] = ["peerId": raw["peer_id"] as? String ?? "", "address": address]
    func count(_ key: String) -> Int? {
      guard let value = raw[key] as? NSNumber,
            CFGetTypeID(value) != CFBooleanGetTypeID(),
            value.doubleValue >= 0, value.doubleValue <= 32,
            value.doubleValue.rounded() == value.doubleValue else { return nil }
      return value.intValue
    }
    if let views = count("view_count"), let controls = count("control_count"),
       let activity = PeerScreenActivity(viewCount: views, controlCount: controls) {
      details["viewCount"] = activity.viewCount
      details["controlCount"] = activity.controlCount
    }
    return [
      "platform": "macos", "state": state, "supported": true,
      "canStart": !active, "canStop": active,
      "capabilities": [
        "rustQuicHost": [
          "supported": true, "authorized": running,
          "message": running ? "QUIC 宿主与应用共用本机运行时和审批队列" : "用户启动后才监听 QUIC",
        ],
        "screenCapture": [
          "supported": true, "authorized": screenAuthorized,
          "message": screenAuthorized ? "屏幕录制已授权；远端查看仍需逐次审批"
            : "未授权。请在系统设置 → 隐私与安全性 → 屏幕录制中启用，返回后刷新；必要时重启应用。文件与 PTY 宿主仍可启动。",
        ],
        "inputInjection": [
          "supported": true, "authorized": inputAuthorized,
          "message": inputAuthorized ? "辅助功能已授权；远端控制仍需逐次审批"
            : "未授权。请在系统设置 → 隐私与安全性 → 辅助功能中启用，返回后刷新。文件与 PTY 宿主仍可启动。",
        ],
      ],
      "message": error?["message"] as? String ?? "",
      "errorCode": error?["code"] as? String ?? "",
      "details": details,
    ]
  }
}

/// A nonactivating, nonclosable owner indicator. It is created only for
/// confirmed peer activity; it never replaces or resizes the Flutter workspace.
private final class PeerSessionIndicator: NSObject, NSWindowDelegate {
  private var state = PeerScreenIndicatorState()
  private var panel: NSPanel?
  private let headline = NSTextField(labelWithString: "")
  private let counts = NSTextField(labelWithString: "")
  private let note = NSTextField(labelWithString: "结束操作含远端终端；本机 Pods 与后台任务继续运行。")
  private var endButton: NSButton!
  private var stopButton: NSButton!
  private var busy = false

  func update(_ status: [String: Any]?) {
    dispatchPrecondition(condition: .onQueue(.main))
    let details = status?["details"] as? [String: Any]
    let activity: PeerScreenActivity?
    if let views = details?["viewCount"] as? Int, let controls = details?["controlCount"] as? Int {
      activity = PeerScreenActivity(viewCount: views, controlCount: controls)
    } else { activity = nil }
    state.update(activity)
    render()
  }

  private func createPanel() -> NSPanel {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 510, height: 112),
                        styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.title = "CET 远端会话"
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.canHide = false
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.isReleasedWhenClosed = false
    panel.isExcludedFromWindowsMenu = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.isMovableByWindowBackground = true
    panel.delegate = self
    headline.font = .boldSystemFont(ofSize: 13)
    counts.font = .systemFont(ofSize: 12)
    note.font = .systemFont(ofSize: 11)
    note.textColor = .secondaryLabelColor
    endButton = NSButton(title: "结束远端会话", target: self, action: #selector(endClicked))
    stopButton = NSButton(title: "停止宿主并断开远端", target: self, action: #selector(stopClicked))
    endButton.bezelStyle = .rounded
    stopButton.bezelStyle = .rounded
    let actions = NSStackView(views: [endButton, stopButton])
    actions.orientation = .horizontal
    actions.spacing = 8
    let stack = NSStackView(views: [headline, counts, actions, note])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 5
    stack.translatesAutoresizingMaskIntoConstraints = false
    if let content = panel.contentView {
      content.wantsLayer = true
      content.layer?.borderWidth = 2
      content.addSubview(stack)
      NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
        stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
        stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 9),
        stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -9),
      ])
    }
    return panel
  }

  private func render() {
    guard state.mode != .hidden else { panel?.orderOut(nil); return }
    if panel == nil { panel = createPanel() }
    guard let panel = panel else { return }
    let accent: NSColor = state.mode == .viewing ? .systemBlue : .systemOrange
    panel.contentView?.layer?.borderColor = accent.cgColor
    headline.textColor = accent
    switch state.mode {
    case .viewing: headline.stringValue = "CET 正被远端查看（只读）"
    case .controlling: headline.stringValue = "CET 已允许远端控制"
    case .unavailable: headline.stringValue = "CET 远端会话状态暂不可用"
    case .hidden: break
    }
    if state.mode == .unavailable {
      counts.stringValue = "无法确认当前计数；可结束远端会话或停止宿主。"
    } else if let activity = state.activity {
      counts.stringValue = "远端查看 \(activity.viewCount) · 允许控制 \(activity.controlCount)"
    }
    endButton.isEnabled = !busy
    stopButton.isEnabled = !busy
    if !panel.isVisible, let screen = NSScreen.main ?? NSScreen.screens.first {
      let visible = screen.visibleFrame
      panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - panel.frame.width - 12,
                                        y: visible.maxY - 12))
    }
    panel.orderFrontRegardless()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool { false }

  @objc private func endClicked() { act("endSessions") }
  @objc private func stopClicked() { act("stop") }
  private func act(_ method: String) {
    guard !busy else { return }
    busy = true
    render()
    MacHostLifecycle.perform(method, options: [:]) { [weak self] response in
      guard let self = self else { return }
      self.busy = false
      self.update(response as? [String: Any])
    }
  }
}

private final class RemoteMediaPlayer: NSObject, AVAudioPlayerDelegate {
  private var player: AVAudioPlayer?
  private var owner: String?
  private var completion: FlutterResult?
  init(messenger: FlutterBinaryMessenger) {
    super.init()
    let channel = FlutterMethodChannel(name: "dev.cet.cet_app/remote_media", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      let id = args["owner"] as? String
      switch call.method {
      case "saveScreenshot":
        guard let image = args["image"] as? FlutterStandardTypedData,
              !image.data.isEmpty, image.data.count <= 4 * 1024 * 1024,
              let name = args["name"] as? String,
              let mime = args["mimeType"] as? String, ["image/png", "image/jpeg"].contains(mime) else {
          result(FlutterError(code: "invalid_image", message: "截图格式无效", details: nil)); return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: name).lastPathComponent
        if #available(macOS 11.0, *) {
          panel.allowedContentTypes = mime == "image/png" ? [.png] : [.jpeg]
        } else {
          panel.allowedFileTypes = mime == "image/png" ? ["png"] : ["jpg", "jpeg"]
        }
        panel.canCreateDirectories = true
        panel.begin { response in
          guard response == .OK, let url = panel.url else { result(nil); return }
          do { try image.data.write(to: url, options: .atomic); result(url.path) }
          catch { result(FlutterError(code: "save_failed", message: error.localizedDescription, details: nil)) }
        }
      case "stopAudio":
        if self.owner == id { self.finish() }
        result(nil)
      case "playPcm":
        guard let id = id, !id.isEmpty,
              let typed = args["pcm"] as? FlutterStandardTypedData,
              let rate = args["sampleRate"] as? Int, (8000...192000).contains(rate),
              let channels = args["channels"] as? Int, (1...2).contains(channels),
              !typed.data.isEmpty, typed.data.count <= 8 * 1024 * 1024,
              typed.data.count % (channels * 2) == 0 else {
          result(FlutterError(code: "invalid_pcm", message: "PCM 格式或长度无效", details: nil))
          return
        }
        self.finish()
        do {
          var wav = Data()
          func text(_ s: String) { wav.append(contentsOf: s.utf8) }
          func u16(_ v: Int) { var n = UInt16(v).littleEndian; withUnsafeBytes(of: &n) { wav.append(contentsOf: $0) } }
          func u32(_ v: Int) { var n = UInt32(v).littleEndian; withUnsafeBytes(of: &n) { wav.append(contentsOf: $0) } }
          text("RIFF"); u32(36 + typed.data.count); text("WAVEfmt "); u32(16)
          u16(1); u16(channels); u32(rate); u32(rate * channels * 2)
          u16(channels * 2); u16(16); text("data"); u32(typed.data.count); wav.append(typed.data)
          let player = try AVAudioPlayer(data: wav)
          self.player = player; self.owner = id; self.completion = result
          player.delegate = self
          guard player.play() else {
            self.finish(FlutterError(code: "audio_failed", message: "播放器无法启动", details: nil)); return
          }
        } catch {
          result(FlutterError(code: "audio_failed", message: error.localizedDescription, details: nil))
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
  }
  private func finish(_ error: FlutterError? = nil) {
    player?.stop(); player = nil; owner = nil
    let callback = completion; completion = nil
    callback?(error)
  }
  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    finish(flag ? nil : FlutterError(code: "audio_failed", message: "播放失败", details: nil))
  }
  func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    finish(FlutterError(code: "audio_failed", message: error?.localizedDescription, details: nil))
  }
}

// A nonblocking 8N1 serial console. Only devices listed by the host can be opened.
private final class SerialConsole {
  let descriptor: Int32
  private var saved = termios()

  init(path: String, speed: Int) throws {
    let fd = Darwin.open(path, O_NOCTTY | O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw POSIXError(.EACCES) }
    descriptor = fd
    guard isatty(fd) != 0, tcgetattr(fd, &saved) == 0 else {
      Darwin.close(fd)
      throw POSIXError(.ENOTTY)
    }
    var config = saved
    cfmakeraw(&config)
    config.c_cflag &= ~tcflag_t(CSTOPB | PARENB | CSIZE | CRTSCTS)
    config.c_cflag |= tcflag_t(CLOCAL | CREAD | CS8)
    guard cfsetspeed(&config, speed_t(speed)) == 0, tcsetattr(fd, TCSANOW, &config) == 0 else {
      Darwin.close(fd)
      throw POSIXError(.EINVAL)
    }
  }

  deinit {
    tcsetattr(descriptor, TCSANOW, &saved)
    Darwin.close(descriptor)
  }

  func read() throws -> Data {
    var data = Data(count: 65536)
    let n = data.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
    if n < 0 && (errno == EAGAIN || errno == EINTR) { return Data() }
    guard n > 0 else { throw POSIXError(.EIO) }
    return data.prefix(n)
  }

  func write(_ data: Data) throws -> Int {
    let n = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
    if n < 0 && (errno == EAGAIN || errno == EINTR) { return 0 }
    guard n >= 0 else { throw POSIXError(.EIO) }
    return n
  }
}

private final class SerialChannel {
  private var devices: [String: SerialConsole] = [:]
  private let channel: FlutterMethodChannel

  private func paths() -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
    return names.filter { $0.hasPrefix("cu.") || $0.hasPrefix("tty.") }
      .map { "/dev/" + $0 }.sorted()
  }

  init(_ messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dev.cet.cet_app/serial", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self = self else { reply(FlutterMethodNotImplemented); return }
      if call.method == "list" { reply(self.paths()); return }
      guard let args = call.arguments as? [String: Any], let id = args["id"] as? String else {
        reply(FlutterError(code: "args", message: "缺少串口标识", details: nil)); return
      }
      do {
        if call.method == "open" {
          guard let device = args["device"] as? String, let speed = args["baud"] as? Int,
                self.paths().contains(device), (50...4000000).contains(speed) else {
            throw POSIXError(.EINVAL)
          }
          self.devices[id] = try SerialConsole(path: device, speed: speed)
          reply(nil)
          return
        }
        if call.method == "close" { self.devices.removeValue(forKey: id); reply(nil); return }
        guard let port = self.devices[id] else { throw POSIXError(.ENODEV) }
        switch call.method {
        case "read": reply(FlutterStandardTypedData(bytes: try port.read()))
        case "write":
          guard let data = args["bytes"] as? FlutterStandardTypedData else { throw POSIXError(.EINVAL) }
          reply(try port.write(data.data))
        default: reply(FlutterMethodNotImplemented)
        }
      } catch {
        reply(FlutterError(code: "serial_io", message: "串口不可用，请检查连接、波特率与权限", details: nil))
      }
    }
  }
}
