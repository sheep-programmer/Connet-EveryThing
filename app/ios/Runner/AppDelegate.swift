import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var mobileHostChannel: MobileHostChannel?
  private var documents: TerminalDocuments?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let hostChannel = MobileHostChannel()
    hostChannel.register(messenger: engineBridge.applicationRegistrar.messenger())
    mobileHostChannel = hostChannel
    documents = TerminalDocuments(engineBridge.applicationRegistrar.messenger())
  }
}

private final class TerminalDocuments: NSObject, UIDocumentPickerDelegate {
  private let channel: FlutterMethodChannel
  private var reply: FlutterResult?
  private var maxSize = 0
  private var exporting = false
  private var stage: URL?

  init(_ messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "dev.cet.cet_app/documents", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, let args = call.arguments as? [String: Any] else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard self.reply == nil else {
        result(FlutterError(code: "busy", message: "文件选择器忙", details: nil))
        return
      }
      guard var presenter = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
        .flatMap({ $0.windows }).first(where: { $0.isKeyWindow })?.rootViewController else {
        result(FlutterError(code: "unavailable", message: "无法打开系统文件", details: nil))
        return
      }
      while let next = presenter.presentedViewController { presenter = next }
      let picker: UIDocumentPickerViewController
      self.stage = nil
      self.exporting = call.method == "export"
      if self.exporting, let path = args["path"] as? String {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/CET").resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else {
          result(FlutterError(code: "scope", message: "请选择传输目录中的文件", details: nil))
          return
        }
        picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
      } else if call.method == "pickUpload", let path = args["path"] as? String {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let parent = target.deletingLastPathComponent()
        guard target.lastPathComponent == "source",
              parent.lastPathComponent.hasPrefix("cet-stage-"),
              parent.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        else {
          result(FlutterError(code: "scope", message: "临时目录无效", details: nil))
          return
        }
        self.stage = target
        picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.data], asCopy: false)
        picker.allowsMultipleSelection = false
      } else if call.method == "pick", let limit = args["limit"] as? Int {
        self.maxSize = max(1, min(limit, 4 * 1024 * 1024))
        picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.data], asCopy: false)
        picker.allowsMultipleSelection = false
      } else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.reply = result
      picker.delegate = self
      presenter.present(picker, animated: true)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    reply?(nil)
    reply = nil
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let callback = reply else { return }
    reply = nil
    if exporting { callback(true); return }
    guard let url = urls.first else { callback(nil); return }
    let bound = maxSize
    let destination = stage
    stage = nil
    DispatchQueue.global(qos: .userInitiated).async {
      let secured = url.startAccessingSecurityScopedResource()
      defer { if secured { url.stopAccessingSecurityScopedResource() } }
      do {
        let fd = try FileHandle(forReadingFrom: url)
        defer { try? fd.close() }
        if let destination {
          try Data().write(to: destination, options: .withoutOverwriting)
          let sink = try FileHandle(forWritingTo: destination)
          defer { try? sink.close() }
          var size = 0
          while let part = try fd.read(upToCount: 65536), !part.isEmpty {
            size += part.count
            guard size <= 256 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
            try sink.write(contentsOf: part)
          }
          try sink.synchronize()
          DispatchQueue.main.async { callback(url.lastPathComponent) }
          return
        }
        var bytes = Data()
        while let part = try fd.read(upToCount: 16384), !part.isEmpty {
          guard bytes.count + part.count <= bound else { throw CocoaError(.fileReadTooLarge) }
          bytes.append(part)
        }
        let value = FlutterStandardTypedData(bytes: bytes)
        DispatchQueue.main.async { callback(["bytes": value, "name": url.lastPathComponent]) }
      } catch {
        DispatchQueue.main.async { callback(FlutterError(code: "io", message: "文件过大或无法读取", details: nil)) }
      }
    }
  }
}
