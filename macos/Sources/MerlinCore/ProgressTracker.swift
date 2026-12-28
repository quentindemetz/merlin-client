import Foundation
import os

/// A transfer's progress, updated by its own thread and by the ones that
/// convert files for it. Each change is reported before the next is made.
final class ProgressTracker<ID: Hashable & CaseIterable & Sendable>: Sendable {
  private let progress: OSAllocatedUnfairLock<StepProgress<ID>>
  private let onProgress: (@Sendable (StepProgress<ID>) -> Void)?

  /// onProgress: called on the thread that makes a change; it must not make
  /// another.
  init(_ progress: StepProgress<ID> = StepProgress(), onProgress: (@Sendable (StepProgress<ID>) -> Void)?) {
    self.progress = OSAllocatedUnfairLock(initialState: progress)
    self.onProgress = onProgress
  }

  var current: StepProgress<ID> { progress.withLock { $0 } }

  /// Starts over, without reporting it.
  func reset(_ new: StepProgress<ID>) { progress.withLock { $0 = new } }

  func update(_ change: (inout StepProgress<ID>) -> Void) {
    // "Unchecked" only lets `change` use what the calling thread owns: it runs
    // there and then, and the progress itself is Sendable.
    progress.withLockUnchecked {
      change(&$0)
      onProgress?($0)
    }
  }

  /// Follows conversions, started at `started`, in a step (see DeviceAudio's
  /// onConverted).
  func converting(in step: ID, since started: Double) -> @Sendable (Int, Int, String) -> Void {
    { [self] done, total, title in
      update {
        $0[step].filesDone = done
        $0[step].filesTotal = total
        $0[step].current = title.isEmpty ? nil : title
        $0[step].secondsLeft = done > 0 ? (monotonic() - started) / Double(done) * Double(total - done) : nil
      }
    }
  }
}
