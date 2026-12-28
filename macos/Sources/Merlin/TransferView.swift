import MerlinCore
import SwiftUI

enum TransferState: Equatable { case running, done, failed, aborted }

/// How a step is presented.
protocol StepText: Hashable, CaseIterable, Sendable {
  var title: String { get }
  /// What is going on while its progress can't be measured.
  var hint: String? { get }
}

/// A transfer to a device: how it's going, its steps, and its log for those
/// who want to know more.
struct TransferView<ID: StepText, Actions: View>: View {
  let state: TransferState
  let title: String
  let subtitle: String?
  let progress: StepProgress<ID>
  let lines: [String]
  /// Opens the log files, for transfers that have some.
  var openLogs: (() -> Void)?
  @ViewBuilder let actions: Actions

  @AppStorage("showSyncDetails") private var showDetails = false

  /// Not fixedSize(), which blanks the window when this text wraps.
  private let subtitleLines = 3

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      if showDetails {
        VSplitView {
          steps.frame(minHeight: Layout.Height.syncPane)
          LogView(lines: lines).frame(minHeight: Layout.Height.syncPane)
        }
      } else {
        steps
      }
      Divider()
      footer
    }
  }

  private var header: some View {
    HStack(spacing: Layout.Spacing.medium) {
      Group {
        switch state {
        case .running: Image(systemName: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(.tint)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .aborted: Image(systemName: "stop.circle.fill").foregroundStyle(.orange)
        }
      }
      .font(.title)
      VStack(alignment: .leading, spacing: Layout.Spacing.line) {
        Text(title).font(.title3.bold())
        if let subtitle {
          Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(subtitleLines)
        }
      }
      Spacer()
      actions
    }
    .padding()
  }

  private var steps: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: Layout.Spacing.section) {
          ForEach(progress.steps) { step in
            StepRow(step: step, notice: step.status == .running ? progress.notice : nil)
          }
        }
        .padding(Layout.Spacing.page)
        .frame(maxWidth: Layout.Width.page, alignment: .leading)
        .frame(maxWidth: .infinity)
      }
      // The current step stays in sight, also when the log takes half the room.
      .onAppear {
        DispatchQueue.main.async { if let shownStep { proxy.scrollTo(shownStep, anchor: .center) } }
      }
      .onChange(of: shownStep) { _, step in
        if let step { withAnimation { proxy.scrollTo(step, anchor: .center) } }
      }
    }
  }

  /// The step to look at: the running one, or the one that ended the transfer.
  private var shownStep: ID? {
    (progress.steps.first { $0.status == .failed || $0.status == .stopped } ?? progress.running)?.id
  }

  private var footer: some View {
    HStack {
      Button {
        showDetails.toggle()
      } label: {
        Label(showDetails ? "Hide Details" : "Show Details", systemImage: showDetails ? "chevron.down" : "chevron.right")
      }
      .help("The transfer's log, file by file")
      Spacer()
      if showDetails {
        Button("Copy Log") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }
        if let openLogs {
          Button("Open Log Files", action: openLogs)
            .help("The full exchanges with the speaker and with Merlin")
        }
      }
    }
    .buttonStyle(.borderless)
    .padding(.horizontal)
    .padding(.vertical, Layout.Spacing.small)
  }
}

private struct StepRow<ID: StepText>: View {
  let step: StepProgress<ID>.Step
  let notice: String?

  private let iconWidth: CGFloat = 24
  /// A step that takes longer than last time stays just short of the end.
  private let maxExpectedFraction = 0.97

  var body: some View {
    HStack(alignment: .top, spacing: Layout.Spacing.medium) {
      icon.frame(width: iconWidth)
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
          ProgressView(value: min(max(elapsed / expected, 0), maxExpectedFraction))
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

extension SyncStep: StepText {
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

extension IPodStep: StepText {
  var title: String {
    switch self {
    case .prepare: return "Prepare your library"
    case .check: return "Check what the iPod already has"
    case .audio: return "Copy stories and music"
    case .artwork: return "Prepare album art"
    case .database: return "Update the iPod's library"
    case .cleanup: return "Finish writing to the iPod"
    }
  }

  var hint: String? {
    switch self {
    case .prepare: return "Gathering the checked folders"
    case .check, .audio, .artwork: return nil
    case .database: return "Saving the list of tracks, albums and playlists"
    case .cleanup: return "Don't unplug the iPod yet"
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

extension String {
  var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
