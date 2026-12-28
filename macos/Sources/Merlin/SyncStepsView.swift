import MerlinCore
import SwiftUI

/// A sync as a short list of steps, each with its status, progress and time
/// left.
struct SyncStepsView: View {
  let progress: SyncProgress

  var body: some View {
    VStack(alignment: .leading, spacing: Layout.Spacing.section) {
      ForEach(progress.steps) { step in
        StepRow(step: step, notice: step.status == .running ? progress.notice : nil)
      }
    }
  }
}

private struct StepRow: View {
  let step: SyncProgress.Step
  let notice: String?

  private static let iconWidth: CGFloat = 24
  /// A step that takes longer than last time stays just short of the end.
  private static let maxExpectedFraction = 0.97

  var body: some View {
    HStack(alignment: .top, spacing: Layout.Spacing.medium) {
      icon.frame(width: Self.iconWidth)
      VStack(alignment: .leading, spacing: Layout.Spacing.snug) {
        HStack(alignment: .firstTextBaseline) {
          Text(step.id.title)
            .fontWeight(step.status == .running ? .semibold : .regular)
            .foregroundStyle(step.status == .waiting ? .secondary : .primary)
          Spacer()
          if step.status == .waiting { estimate }
        }
        switch step.status {
        case .running: running
        case .done:
          if let summary = step.summary { caption(summary, step.hasWarning ? .orange : .secondary) }
        case .failed: caption("This step didn't finish", .red)
        case .stopped: caption("Stopped", .orange)
        case .waiting: EmptyView()
        }
      }
    }
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var icon: some View {
    switch step.status {
    case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
    case .running: ProgressView().controlSize(.small)
    case .done where step.hasWarning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
    case .stopped: Image(systemName: "stop.circle.fill").foregroundStyle(.orange)
    }
  }

  /// What a coming step holds, once that's known.
  @ViewBuilder private var estimate: some View {
    if step.filesTotal > 0, let left = step.secondsLeft {
      caption("\(counted(step.filesTotal, "file")) · \(TimeLeft.text(left))")
    } else if let expected = step.expectedSeconds {
      caption(TimeLeft.text(expected))
    }
  }

  @ViewBuilder private var running: some View {
    if let fraction = step.fraction {
      ProgressView(value: fraction)
      HStack {
        caption(amount)
        Spacer()
        if notice == nil, let left = step.secondsLeft { caption("\(TimeLeft.text(left)) left") }
      }
    } else if let expected = step.expectedSeconds, expected > 0, let started = step.startedAt {
      TimelineView(.periodic(from: started, by: 1)) { context in
        let elapsed = context.date.timeIntervalSince(started)
        VStack(alignment: .leading, spacing: Layout.Spacing.snug) {
          ProgressView(value: min(max(elapsed / expected, 0), Self.maxExpectedFraction))
          caption(elapsed < expected ? "\(TimeLeft.text(expected - elapsed)) left" : "Taking longer than last time…")
        }
      }
    } else {
      ProgressView().progressViewStyle(.linear)
      if let hint = step.id.hint { caption(hint) }
    }
    if let notice {
      Label(notice, systemImage: "wifi.exclamationmark").font(.callout).foregroundStyle(.orange)
    } else if let current = step.current {
      Text(current).font(.callout).lineLimit(1).truncationMode(.tail)
    }
  }

  private var amount: String {
    let files = "\(min(step.filesDone + 1, step.filesTotal)) of \(step.filesTotal)"
    guard step.bytesTotal > 0 else { return files }
    let done = ByteCountFormatter.string(fromByteCount: Int64(step.bytesDone), countStyle: .file)
    let total = ByteCountFormatter.string(fromByteCount: Int64(step.bytesTotal), countStyle: .file)
    return "\(files) · \(done) of \(total)"
  }

  private func caption(_ text: String, _ color: Color = .secondary) -> some View {
    Text(text).font(.caption).foregroundStyle(color).monospacedDigit()
  }
}

extension SyncStep {
  var title: String {
    switch self {
    case .prepare: return "Prepare your library"
    case .connect: return "Connect to the speaker"
    case .check: return "Check what the speaker already has"
    case .artwork: return "Send album art"
    case .audio: return "Send stories and music"
    case .playlist: return "Update the speaker's library"
    case .finish: return "Reconnect to your network"
    }
  }

  /// What is going on in a step whose progress can't be measured.
  var hint: String? {
    switch self {
    case .prepare: return "Gathering the checked folders"
    case .connect: return "Joining the speaker's Wi-Fi"
    case .check: return "Comparing with the last transfer"
    case .artwork, .audio: return nil
    case .playlist: return "The speaker is rebuilding its library. This can take a few minutes."
    case .finish: return "Going back to your usual Wi-Fi and telling Merlin how it went"
    }
  }
}

/// Durations as people say them: "about 12 min".
enum TimeLeft {
  private static let minutes: DateComponentsFormatter = {
    let f = DateComponentsFormatter()
    f.unitsStyle = .short
    f.allowedUnits = [.hour, .minute]
    return f
  }()

  static func text(_ seconds: Double) -> String {
    let minute = Double(Units.secondsPerMinute)
    guard seconds.isFinite, seconds >= minute, let text = minutes.string(from: (seconds / minute).rounded() * minute) else {
      return "less than a minute"
    }
    return "about \(text)"
  }
}
