import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
  if !condition() { fatalError(message) }
}

@main
struct HostTerminationTests {
  static func main() {
    var indicator = PeerScreenIndicatorState()
    indicator.update(nil)
    check(indicator.mode == .hidden, "unknown status cannot invent a first session")
    indicator.update(PeerScreenActivity(viewCount: 0, controlCount: 0))
    check(indicator.mode == .hidden, "no peer sessions hides the panel")
    indicator.update(PeerScreenActivity(viewCount: 1, controlCount: 0))
    check(indicator.mode == .viewing, "read-only peer session is blue")
    indicator.update(PeerScreenActivity(viewCount: 2, controlCount: 1))
    check(indicator.mode == .controlling, "approved peer input is orange")
    indicator.update(nil)
    check(indicator.mode == .unavailable, "query failure must not silently hide an active indicator")
    indicator.update(PeerScreenActivity(viewCount: 0, controlCount: 0))
    check(indicator.mode == .hidden, "ending peers hides the panel")
    check(PeerScreenActivity(viewCount: -1, controlCount: 0) == nil, "negative count rejected")
    check(PeerScreenActivity(viewCount: 0, controlCount: 1) == nil, "control cannot exceed views")
    check(PeerScreenActivity(viewCount: 33, controlCount: 0) == nil, "bounded Core session count")

    let gate = HostTerminationGate()
    var completions = [(Bool) -> Void]()
    var timers = [() -> Void]()
    var replies = [Bool]()
    let stop: (@escaping (Bool) -> Void) -> Void = { completions.append($0) }
    let timeout: (@escaping () -> Void) -> Void = { timers.append($0) }
    let reply: (Bool) -> Void = { replies.append($0) }

    check(gate.request(stop: stop, timeout: timeout, reply: reply) == .later,
          "quit must wait for native stop")
    check(replies.isEmpty && completions.count == 1, "no reply before cleanup")
    check(gate.request(stop: stop, timeout: timeout, reply: reply) == .later,
          "repeated quit stays deferred")
    check(completions.count == 1, "one stop per pending quit")
    completions[0](true)
    check(replies == [true], "successful cleanup allows termination")
    timers[0]()
    check(replies == [true], "stale watchdog cannot reply twice")
    check(gate.request(stop: stop, timeout: timeout, reply: reply) == .now,
          "already-cleaned process can finish")

    let retry = HostTerminationGate()
    completions = []; timers = []; replies = []
    check(retry.request(stop: stop, timeout: timeout, reply: reply) == .later, "initial retry case")
    timers[0]()
    check(replies == [false], "timeout cancels quit instead of abandoning pressed keys")
    check(retry.request(stop: stop, timeout: timeout, reply: reply) == .later, "timeout is retryable")
    completions[0](true)
    timers[0]()
    check(replies == [false], "late callback from old quit cannot terminate a new attempt")
    completions[1](false)
    check(replies == [false, false], "native failure cancels quit")
    check(retry.request(stop: stop, timeout: timeout, reply: reply) == .later, "failure is retryable")
    completions[2](true)
    check(replies == [false, false, true], "later successful cleanup can terminate")
    print("host termination: deferred cleanup, deduplication, bounded cancellation and retry PASS")
  }
}
