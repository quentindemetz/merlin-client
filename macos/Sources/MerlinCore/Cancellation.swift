import Foundation
import os

/// Cooperative cancellation for the blocking sync code (the Ruby version used
/// Thread#raise(Interrupt)). Every wait checks it, so aborting takes effect
/// within a fraction of a second; it surfaces as a `CancellationError`.
public final class CancelToken: Sendable {
  private let cancelled = OSAllocatedUnfairLock(initialState: false)

  public init() {}

  public var isCancelled: Bool { cancelled.withLock { $0 } }

  public func cancel() { cancelled.withLock { $0 = true } }

  public func check() throws {
    if isCancelled { throw CancellationError() }
  }

  /// Sleeps, waking early (and throwing) when cancelled.
  public func sleep(_ seconds: Double) throws {
    let deadline = Date().addingTimeInterval(seconds)
    while true {
      try check()
      let left = deadline.timeIntervalSinceNow
      if left <= 0 { return }
      Thread.sleep(forTimeInterval: min(left, cancelPollInterval))
    }
  }
}

extension Optional where Wrapped == CancelToken {
  func check() throws { try self?.check() }

  func sleep(_ seconds: Double) throws {
    if let token = self { try token.sleep(seconds) } else { Thread.sleep(forTimeInterval: seconds) }
  }
}

/// How often blocking waits look whether they were cancelled, in seconds.
let cancelPollInterval = 0.1

/// A timeout for poll(2), rounded up so it never returns too early.
func pollMilliseconds(_ seconds: Double) -> Int32 {
  Int32(seconds * Double(Units.millisecondsPerSecond)) + 1
}

/// Milliseconds since a time given by monotonic().
func millisecondsSince(_ started: Double) -> Int {
  Int(((monotonic() - started) * Double(Units.millisecondsPerSecond)).rounded())
}

/// Monotonic clock in seconds.
func monotonic() -> Double {
  Double(DispatchTime.now().uptimeNanoseconds) / Units.nanosecondsPerSecond
}
