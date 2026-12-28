import MerlinCore
import SwiftUI

struct SyncView: View {
  @Environment(AppModel.self) private var app
  @AppStorage("isolateDuringSync") private var isolate = true
  @FocusState private var searching: Bool
  @ViewState private var checkAll = false

  var body: some View {
    Group {
      if let session = app.syncSession {
        SessionView(session: session)
      } else if !app.loggedIn {
        LoginView(reason: "Log in with your Hello Merlin account to send your library to your speaker.")
      } else {
        start
      }
    }
    .navigationTitle("Speaker")
  }

  private var start: some View {
    let speaker = app.currentSpeaker?.name ?? "your speaker"
    return ScrollView {
      VStack(alignment: .leading, spacing: Layout.Spacing.section) {
        HStack(spacing: Layout.Spacing.header) {
          Image(systemName: "arrow.triangle.2.circlepath.circle.fill").font(.system(size: Layout.Symbol.pageHeader)).foregroundStyle(.tint)
          VStack(alignment: .leading) {
            Text("Send your library to \(speaker)").font(.title2.bold())
            SpeakerPicker()
          }
        }
        Text("The speaker gets the folders checked below, each in its section, in place of what Merlin's servers would put on it. You'll be asked to switch the speaker's Wi-Fi on: this Mac joins it by itself, and reconnects to your usual network at the end.")
          .fixedSize(horizontal: false, vertical: true)

        if let id = app.settingID {
          SyncSelection(target: SpeakerPlaylist.target(id), capacity: app.speakerCards[id], searchFocus: $searching)
        }

        GroupBox {
          VStack(alignment: .leading, spacing: Layout.Spacing.small) {
            Toggle(isOn: $isolate) {
              VStack(alignment: .leading, spacing: Layout.Spacing.line) {
                Text("Keep this Mac's other traffic away from the speaker")
                Text(isolate
                  ? "Recommended. macOS asks for an administrator password once per session."
                  : "The speaker will likely crash and reboot during the transfer.")
                  .font(.caption).foregroundStyle(isolate ? Color.secondary : Color.red)
              }
            }
            .toggleStyle(.switch)
            Toggle(isOn: $checkAll) {
              VStack(alignment: .leading, spacing: Layout.Spacing.line) {
                Text("Check every file on the speaker")
                Text("Compares contents, not just names and sizes. Much slower: only needed if something is missing or doesn't play on the speaker.")
                  .font(.caption).foregroundStyle(.secondary)
              }
            }
            .toggleStyle(.switch)
          }
          .padding(Layout.Spacing.tight)
        }

        if app.locationStatus == .denied {
          GroupBox {
            HStack(alignment: .top) {
              Image(systemName: "location.slash").foregroundStyle(.orange)
              VStack(alignment: .leading, spacing: Layout.Spacing.snug) {
                Text("Location Services are off for Merlin").bold()
                Text("macOS only lets apps with Location access read Wi-Fi names. Without it, this Mac keeps trying to join the speaker and lets macOS pick your network back afterwards.")
                  .font(.callout).fixedSize(horizontal: false, vertical: true)
                Button("Open Location Settings…") {
                  NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
                }
              }
            }
            .padding(Layout.Spacing.tight)
          }
        }

        Button {
          Task { await app.startSync(isolate: isolate, checkAll: checkAll) }
        } label: {
          Label("Start Transfer", systemImage: "play.fill").frame(minWidth: Layout.Width.transferButton)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .keyboardShortcut(searching ? nil : .defaultAction)
        .disabled(app.settingID == nil || app.library == nil || app.syncSession?.isActive == true)
      }
      .padding(Layout.Spacing.page)
      .frame(maxWidth: Layout.Width.page, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
  }
}

struct SessionView: View {
  let session: SyncSession
  @Environment(AppModel.self) private var app

  var body: some View {
    VStack(spacing: 0) {
      if let waiting = session.waiting, session.isRunning {
        SpeakerPrompt(waiting: waiting, home: session.homeSSID)
      } else {
        header
        Divider()
        LogView(lines: session.lines)
      }
    }
    .toolbar {
      ToolbarItem {
        if session.isRunning {
          Button(role: .destructive) { session.abort() } label: { Label("Abort", systemImage: "stop.fill") }
            .disabled(session.aborting)
            .help("Stop the transfer; the abort is reported to Merlin")
        }
      }
    }
  }

  private var header: some View {
    VStack(spacing: 0) {
      statusRow
      if let p = session.progress, session.isRunning {
        TransferProgress(progress: p)
          .padding([.horizontal, .bottom])
      }
    }
  }

  private var statusRow: some View {
    HStack(spacing: Layout.Spacing.medium) {
      Group {
        switch session.state {
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .aborted: Image(systemName: "stop.circle.fill").foregroundStyle(.orange)
        }
      }
      .font(.title2)
      VStack(alignment: .leading, spacing: Layout.Spacing.line) {
        Text(title).font(.headline)
        if session.reporting {
          Text("Reconnecting and reporting to Merlin…").font(.caption).foregroundStyle(.secondary)
        } else if session.state == .failed {
          Text(session.errorMessage ?? "See the log below.").font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
      }
      Spacer()
      if session.state == .failed {
        Button("Show Logs") { app.openLogs() }
      }
      if session.isFinished {
        Button("Done") { app.syncSession = nil }
          .keyboardShortcut(.defaultAction)
          .disabled(session.reporting)
      }
    }
    .padding()
  }

  private var title: String {
    switch session.state {
    case .running: return session.aborting ? "Aborting…" : "Transferring…"
    case .done: return "Transfer complete"
    case .failed: return "Transfer failed"
    case .aborted: return "Transfer aborted"
    }
  }
}

/// Bar under the session header: files and bytes sent, and time left.
struct TransferProgress: View {
  let progress: SyncProgress

  private static let remaining: DateComponentsFormatter = {
    let f = DateComponentsFormatter()
    f.unitsStyle = .abbreviated
    f.allowedUnits = [.hour, .minute, .second]
    f.maximumUnitCount = 2
    return f
  }()

  var body: some View {
    VStack(alignment: .leading, spacing: Layout.Spacing.tight) {
      ProgressView(value: min(max(progress.fraction, 0), 1))
      HStack {
        Text(detail).monospacedDigit()
        Spacer()
        Text(timeLeft).monospacedDigit()
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      if let current = progress.current {
        Text(current).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
      }
    }
  }

  private var detail: String {
    let files = "\(progress.filesDone) of \(progress.filesTotal) files"
    switch progress.phase {
    case .checking: return "Checking what's on the speaker · \(files)"
    case .uploading:
      let done = ByteCountFormatter.string(fromByteCount: Int64(progress.bytesDone), countStyle: .file)
      let total = ByteCountFormatter.string(fromByteCount: Int64(progress.bytesTotal), countStyle: .file)
      return "\(files) · \(done) of \(total)"
    }
  }

  private var timeLeft: String {
    guard progress.phase == .uploading else { return "" }
    if progress.bytesDone >= progress.bytesTotal { return "Applying the playlist…" }
    guard let eta = progress.secondsLeft, eta.isFinite, let text = Self.remaining.string(from: max(eta.rounded(), 1)) else { return "Estimating time left…" }
    return "About \(text) left"
  }
}

/// The one thing the user has to do. The Mac joins by itself as soon as the
/// speaker's network appears.
struct SpeakerPrompt: View {
  let waiting: SyncSession.Waiting
  let home: String?

  var body: some View {
    VStack(spacing: Layout.Spacing.steps) {
      Image(systemName: "wifi")
        .font(.system(size: Layout.Symbol.prompt))
        .foregroundStyle(.tint)
        .symbolEffect(.variableColor.iterative, options: .repeating)
      Text("Switch on the speaker's Wi-Fi").font(.largeTitle.bold())
      VStack(alignment: .leading, spacing: Layout.Spacing.row) {
        step(1, "Switch the speaker on")
        step(2, "Press its Wifi / Transfert button")
      }
      Text("This Mac joins \(waiting.ssid) by itself as soon as it appears, and reconnects to \(home ?? "your usual network") when the transfer is over.")
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)
        .frame(maxWidth: Layout.Width.steps)
      HStack(spacing: Layout.Spacing.small) {
        ProgressView().controlSize(.small)
        Text(waiting.status).foregroundStyle(.secondary)
      }
    }
    .padding(Layout.Spacing.prompt)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func step(_ n: Int, _ text: String) -> some View {
    HStack(spacing: Layout.Spacing.medium) {
      Text("\(n)").font(.headline).frame(width: Layout.stepBadge, height: Layout.stepBadge).background(.tint.opacity(Layout.stepOpacity), in: Circle())
      Text(text).font(.title3)
    }
  }
}

struct LogView: View {
  let lines: [String]

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: Layout.Spacing.hairline) {
          ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
            Text(line.isEmpty ? " " : line)
              .font(.system(.callout, design: .monospaced))
              .foregroundStyle(line.contains("warning") || line.hasPrefix("Error") ? Color.orange : Color.primary)
              .textSelection(.enabled)
              .id(i)
          }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color(nsColor: .textBackgroundColor))
      .onChange(of: lines.count) { _, count in
        proxy.scrollTo(count - 1, anchor: .bottom)
      }
    }
  }
}
