import Foundation

#if !CET_HOST_TERMINATION_TESTS
import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private let hostTermination = HostTerminationGate()

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let decision = hostTermination.request(
      stop: { completion in MacHostLifecycle.stopForTermination(completion) },
      timeout: { expire in
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(20), execute: expire)
      },
      reply: { allowed in
        if !allowed {
          MacHostLifecycle.cancelTermination()
          NSLog("CET: 宿主退出清理失败或超时，已取消本次退出；可再次退出以重试")
        }
        sender.reply(toApplicationShouldTerminate: allowed)
      }
    )
    return decision == .now ? .terminateNow : .terminateLater
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
#endif

/// Main-queue policy used by the actual AppDelegate. Native cleanup remains
/// asynchronous; a timeout/failure cancels quit instead of abandoning key state.
final class HostTerminationGate {
  enum Decision { case now, later }
  private var cleaned = false
  private var pending = false
  private var generation = 0

  func request(stop: (@escaping (Bool) -> Void) -> Void,
               timeout: (@escaping () -> Void) -> Void,
               reply: @escaping (Bool) -> Void) -> Decision {
    if cleaned { return .now }
    if pending { return .later }
    pending = true
    generation += 1
    let attempt = generation
    timeout { [weak self] in self?.finish(attempt, success: false, reply: reply) }
    stop { [weak self] success in self?.finish(attempt, success: success, reply: reply) }
    return .later
  }

  private func finish(_ attempt: Int, success: Bool, reply: (Bool) -> Void) {
    guard pending, generation == attempt else { return }
    pending = false
    cleaned = success
    reply(success)
  }
}

/// Counts from the local Owner query only. No peer/grant identity or synthetic
/// display/network measurements belong in the controlled-state indicator.
struct PeerScreenActivity: Equatable {
  let viewCount: Int
  let controlCount: Int
  init?(viewCount: Int, controlCount: Int) {
    guard (0...32).contains(viewCount), (0...viewCount).contains(controlCount) else { return nil }
    self.viewCount = viewCount
    self.controlCount = controlCount
  }
}

struct PeerScreenIndicatorState {
  enum Mode { case hidden, viewing, controlling, unavailable }
  private(set) var activity: PeerScreenActivity?
  private var failed = false
  var mode: Mode {
    guard let activity = activity, activity.viewCount > 0 else { return .hidden }
    if failed { return .unavailable }
    return activity.controlCount > 0 ? .controlling : .viewing
  }
  mutating func update(_ activity: PeerScreenActivity?) {
    if let activity = activity {
      self.activity = activity
      failed = false
    } else {
      failed = true
    }
  }
}
