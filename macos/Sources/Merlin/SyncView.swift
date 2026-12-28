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
  @AppStorage("showSyncDetails") private var showDetails = false

  /// Not fixedSize(), which blanks the window when this text wraps.
  private static let subtitleLines = 3

  var body: some View {
    Group {
      if let waiting = session.waiting, session.isRunning {
        SpeakerPrompt(waiting: waiting, home: session.homeSSID)
      } else {
        VStack(spacing: 0) {
          header
          Divider()
          if showDetails {
            VSplitView {
              steps.frame(minHeight: Layout.Height.syncPane)
              LogView(lines: session.lines).frame(minHeight: Layout.Height.syncPane)
            }
          } else {
            steps
          }
          Divider()
          footer
        }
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

  private var steps: some View {
    ScrollViewReader { proxy in
      ScrollView {
        SyncStepsView(progress: session.progress)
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
  private var shownStep: SyncStep? {
    let steps = session.progress.steps
    return (steps.first { $0.status == .failed || $0.status == .stopped } ?? session.progress.running)?.id
  }

  private var header: some View {
    HStack(spacing: Layout.Spacing.medium) {
      Group {
        switch session.state {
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
          Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(Self.subtitleLines)
        }
      }
      Spacer()
      if session.isFinished {
        Button("Done") { app.syncSession = nil }
          .keyboardShortcut(.defaultAction)
          .disabled(session.reporting)
      }
    }
    .padding()
  }

  /// For those who want to know more.
  private var footer: some View {
    HStack {
      Button { showDetails.toggle() } label: {
        Label(showDetails ? "Hide Details" : "Show Details", systemImage: showDetails ? "chevron.down" : "chevron.right")
      }
      .help("The transfer's log, file by file")
      Spacer()
      if showDetails {
        Button("Open Log Files") { app.openLogs() }
          .help("The full exchanges with the speaker and with Merlin")
      }
    }
    .buttonStyle(.borderless)
    .padding(.horizontal)
    .padding(.vertical, Layout.Spacing.small)
  }

  private var title: String {
    let speaker = app.currentSpeaker?.name ?? "your speaker"
    switch session.state {
    case .running: return session.aborting ? "Stopping…" : "Sending your library to \(speaker)"
    case .done: return "\(speaker.capitalizedFirst) is up to date"
    case .failed: return "The transfer didn't finish"
    case .aborted: return "Transfer stopped"
    }
  }

  private var subtitle: String? {
    switch session.state {
    case .running:
      if let left = session.progress.secondsLeft { return "\(TimeLeft.text(left)) left".capitalizedFirst }
      return session.progress[.audio].status == .done ? "Almost done" : "Working out what to send…"
    case .done: return session.reporting ? "You can use the speaker again." : nil
    case .failed: return session.errorMessage
    case .aborted: return "What was already sent is kept for next time."
    }
  }
}

private extension String {
  var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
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
