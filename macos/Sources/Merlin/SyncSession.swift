import Foundation
import MerlinCore
import Observation
import os

/// One synchronisation, running on a background thread.
///
/// The session is "finished" as soon as the speaker part is over (its
/// outcome is known); getting back online and reporting to Merlin happens
/// afterwards, still in the background ("reporting").
@MainActor @Observable
final class SyncSession {
  typealias State = TransferState

  struct Waiting: Equatable {
    let ssid: String
    var status: String
  }

  private(set) var state: State = .running
  private(set) var reporting = false
  private(set) var lines: [String] = []
  private(set) var waiting: Waiting?
  private(set) var homeSSID: String?
  private(set) var errorMessage: String?
  private(set) var aborting = false
  /// Where it stands, step by step.
  private(set) var progress = SyncProgress()

  @ObservationIgnored let log = SyncLog()
  @ObservationIgnored private let cancel = CancelToken()
  @ObservationIgnored private let finished = DispatchSemaphore(value: 0)
  @ObservationIgnored private var refreshPending = false
  @ObservationIgnored private weak var app: AppModel?
  /// Makes the sync, on the thread that runs it.
  @ObservationIgnored private var makeSync: (@Sendable () -> Sync)!
  @ObservationIgnored private let isolation: Isolation?
  @ObservationIgnored private let latest = Latest<SyncProgress>()

  var isRunning: Bool { state == .running }
  var isFinished: Bool { !isRunning }
  /// Still busy in the background: speaker part, or reconnecting/reporting.
  var isActive: Bool { isRunning || reporting }

  init(app: AppModel, isolation: Isolation?, checkAll: Bool) {
    self.app = app
    self.isolation = isolation
    let log = log
    let cancel = cancel
    let speakerLog = app.speakerLog
    let latest = latest
    let settingID = app.settingID, backend = app.backend, network = app.network, cacheDir = app.config.cacheDir
    // Called from the sync thread, hence @Sendable: not tied to the main actor.
    isolation?.out = { log.line($0) }
    let onWifi: @Sendable (Waiting?, String?) -> Void = { [weak self] waiting, home in
      DispatchQueue.main.async {
        self?.waiting = waiting
        self?.homeSSID = home
      }
    }
    let content = app.library.flatMap { lib in
      settingID.map {
        SpeakerPlaylist(
          library: lib, settingID: $0, coverDir: cacheDir.appendingPathComponent("speaker_covers"),
          convertedDir: cacheDir.appendingPathComponent("converted"), cancel: cancel)
      }
    }
    makeSync = { [weak self] in
      Sync(
        backend: backend, cacheDir: cacheDir, wifi: SessionWifi(network: network, log: log, cancel: cancel, onChange: onWifi),
        speaker: SpeakerOptions(logger: { speakerLog($0) }, cancel: cancel),
        out: log, isolation: isolation,
        content: content,
        checkAll: checkAll,
        onTransferEnd: { report in
          if let settingID, case let card = report.int("sd_size"), card > 0 {
            DispatchQueue.main.async { self?.app?.rememberSpeakerCard(settingID, size: Int64(card)) }
          }
          let outcome: State =
            report.str("status") == "SUCCESS"
            ? .done
            : (report.str("status_code") ?? "").hasPrefix("800") ? .aborted : .failed
          DispatchQueue.main.async { self?.finishSpeakerPart(outcome) }
        },
        onProgress: { p in
          latest.set(p)
          DispatchQueue.main.async { self?.scheduleRefresh() }
        }
      )
    }
    log.onChange = { @Sendable [weak self] in
      DispatchQueue.main.async { self?.scheduleRefresh() }
    }
  }

  func start() {
    let makeSync: @Sendable () -> Sync = makeSync
    let finished = finished
    let log = log
    let thread = Thread { [weak self] in
      var outcome: State = .done
      var message: String?
      do {
        try makeSync().run()
      } catch is CancellationError {
        outcome = .aborted
      } catch {
        outcome = .failed
        message = (error as? SyncFailure)?.advice ?? error.userMessage
        log.line("Error: \(error.userMessage)")
      }
      DispatchQueue.main.async {
        guard let self else { return }
        if outcome == .aborted { self.log.line("Aborted.") }
        self.errorMessage = message
        if self.state == .running { self.state = outcome }
        self.reporting = false
        self.waiting = nil
        self.refresh()
        self.app?.syncEnded()
      }
      finished.signal()
    }
    thread.name = "Merlin sync"
    thread.start()
  }

  func abort() {
    aborting = true
    cancel.cancel()
  }

  /// Leaving the app: let a sync that is reconnecting / reporting finish
  /// (bounded: Wi-Fi restore and the internet wait are both time-limited).
  nonisolated func waitUntilFinished(timeout: Double) {
    _ = finished.wait(timeout: .now() + timeout)
  }

  private func finishSpeakerPart(_ outcome: State) {
    guard state == .running else { return }
    state = outcome
    reporting = true
    waiting = nil
  }

  private func scheduleRefresh() {
    guard !refreshPending else { return }
    refreshPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + Delay.refresh) { [weak self] in
      self?.refreshPending = false
      self?.refresh()
    }
  }

  private func refresh() {
    lines = log.lines
    guard let p = latest.get(), p != progress else { return }
    progress = p
  }
}

/// A background thread's latest progress, picked up by the main thread.
final class Latest<Value: Sendable>: Sendable {
  private let value = OSAllocatedUnfairLock<Value?>(initialState: nil)
  func set(_ v: Value) { value.withLock { $0 = v } }
  func get() -> Value? { value.withLock { $0 } }
}

/// Wi-Fi switching for the app: the core's automatic switching, plus what
/// the sync screen needs for its "switch the speaker on" prompt. Belongs to
/// the sync's thread.
final class SessionWifi: SyncWifi {
  private var wifi: Wifi!
  private var waiting: SyncSession.Waiting?
  private let onChange: (SyncSession.Waiting?, String?) -> Void

  init(network: NetworkControl, log: SyncLog, cancel: CancelToken, onChange: @escaping (SyncSession.Waiting?, String?) -> Void) {
    self.onChange = onChange
    wifi = Wifi(
      network: network, out: { log.line($0) },
      onStatus: { [weak self] msg in
        guard let self, var w = self.waiting else { return }
        w.status = msg
        self.waiting = w
        self.publish()
      }, cancel: cancel)
  }

  private func publish() { onChange(waiting, wifi.homeSSID) }

  func rememberHome() {
    wifi.rememberHome()
    publish()
  }

  func joinSpeaker(ssid: String, password: String?) throws {
    waiting = SyncSession.Waiting(ssid: ssid, status: Wifi.ask)
    publish()
    defer {
      waiting = nil
      publish()
    }
    try wifi.joinSpeaker(ssid: ssid, password: password)
  }

  func rejoinSpeaker() { wifi.rejoinSpeaker() }
  func restore() { wifi.restore() }
}
