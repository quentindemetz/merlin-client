import Foundation

/// Re-implementation of the app's content synchronisation:
///
///   1. POST /synchros            -> plan (files, playlist JSON, settings)
///   2. download every file        (while still on the home network)
///   3. join the speaker's Wi-Fi, TCP 192.168.4.1:50000
///   4. upload images, then audio  (skipping files already on the speaker,
///      without asking it about those earlier syncs put there: SpeakerState)
///   5. upload playlist-<id>.json, ask the speaker to apply it
///   6. set clock, enabling hours, home Wi-Fi config; end synchronisation
///   7. back on the home network:  PUT /synchros/<id> with the report
///
/// Blocking: run it on a background thread. Cancel through `speaker.cancel`.
public final class Sync: @unchecked Sendable {
  /// Safety net for genuine Wi-Fi hiccups. The long outages seen earlier were
  /// the speaker rebooting under the Mac's other traffic, which the traffic
  /// filter now prevents, so retries are quick.
  public static let linkRetries = 8
  /// Seconds between looks for internet access, for a ping's answer, and
  /// between connection attempts.
  private static let internetPollInterval = 3.0
  private static let pingTimeout = 3.0
  private static let connectRetryPause = 2.0
  private static let reportAttempts = 3
  /// How long the speaker takes to look a file up, and how fast it reads one
  /// to hash it.
  private static let lookupSeconds = 0.2
  private static let hashedBytesPerSecond = 1_600_000.0
  /// How much of the log Merlin gets.
  private static let reportedLogLines = 200

  public struct Timing: Sendable {
    // swiftlint:disable:next no_magic_numbers
    public var backoff: [Double] = [1, 1, 2, 2, 3, 3, 5, 5] // before each retry (22 s total)
    public var linkWindow = 5.0 // seconds allowed per reconnect attempt
    public var internetWait = 15.0
    public init() {}
  }

  public typealias Report = JSONObject

  private let backend: SyncBackend
  private let cacheDir: URL
  private let wifi: SyncWifi
  private let speakerOptions: SpeakerOptions
  private let out: SyncOutput
  private let isolation: TrafficFilter?
  private let content: SpeakerPlanContent?
  private let onTransferEnd: ((Report) -> Void)?
  private let onProgress: ((SyncProgress) -> Void)?
  private var progress = SyncProgress()
  private let timing: Timing
  private let checkAll: Bool
  private var cancel: CancelToken? { speakerOptions.cancel }

  private var logs: [String] = []
  private var speaker: Speaker?
  private var linkDown = true
  private var connectedOnce = false
  private var speakerSSID: String?
  private var reconnects = 0
  private var estimator = TransferEstimator()
  private var state = SpeakerState(cardSize: 0)
  private var stateURL: URL?

  /// content: what the speaker gets instead of the server's playlist (the
  /// library); nil keeps the plan as Merlin sent it.
  /// checkAll: ask the speaker about every file, whatever earlier syncs sent.
  /// onTransferEnd: called once the speaker part is over (success or
  /// failure), before reconnecting and reporting to Merlin.
  /// onProgress: called from the sync thread as things move on (often: once
  /// per chunk sent).
  public init(backend: SyncBackend, cacheDir: URL, wifi: SyncWifi, speaker: SpeakerOptions, out: SyncOutput,
              isolation: TrafficFilter? = nil, content: SpeakerPlanContent? = nil, checkAll: Bool = false,
              onTransferEnd: ((Report) -> Void)? = nil, onProgress: ((SyncProgress) -> Void)? = nil,
              timing: Timing = Timing()) {
    self.backend = backend
    self.cacheDir = cacheDir
    self.wifi = wifi
    speakerOptions = speaker
    self.out = out
    self.isolation = isolation
    self.content = content
    self.checkAll = checkAll
    self.onTransferEnd = onTransferEnd
    self.onProgress = onProgress
    self.timing = timing
  }

  @discardableResult
  public func run(type: String = "TRANSFERT") throws -> JSONObject {
    update { $0.begin(.prepare) }
    do {
      return try synchronise(type: type)
    } catch {
      // Unless it's marked already: Merlin didn't give a plan.
      update { $0.stop(error is CancellationError ? .stopped : .failed) }
      throw error
    }
  }

  private func update(_ change: (inout SyncProgress) -> Void) {
    change(&progress)
    onProgress?(progress)
  }

  private func synchronise(type: String) throws -> JSONObject {
    resendPendingReport()

    say("Creating synchro on the Merlin backend...")
    var plan = try backend.createSynchro(type: type)
    guard let id = plan.id("id") else { throw MerlinError("the synchro plan has no id") }
    saveJSON("last_synchro.json", plan)
    // Merlin answered, so this is a network with internet: the one to come back to.
    wifi.rememberHome()
    say("Synchro \(id): \(plan.objs("fileList").count) file(s) in plan")

    // From here on every outcome is reported, so the synchro never stays PENDING.
    var report: Report = ["type": type]
    var offline = false
    defer {
      update { $0.begin(.finish) }
      if offline {
        onTransferEnd?(report)
        unisolate()
        wifi.restore()
      }
      let reported = (!offline || waitForInternet()) && sendReport(id, report)
      if !reported { savePendingReport(id, report) }
      update { $0.complete(.finish, reported ? nil : "Merlin will get the report at the next transfer") }
    }
    do {
      let summary = try applyContent(&plan)
      let files = try prepareFiles(plan)
      let playlist = try writePlaylist(plan)
      // No Merlin API call may happen from here until we're back online:
      // the speaker's access point has no internet.
      offline = true
      let tracks = counted(files.count { $0.str("type") == "audio" }, "track")
      let failed = summary?.failed ?? 0
      update {
        $0.complete(.prepare, failed > 0 ? "\(tracks) · \(failed) left out: couldn't be converted" : tracks, warning: failed > 0)
        $0.begin(.connect)
      }
      try isolate()
      try wifi.joinSpeaker(ssid: plan.str("ssid") ?? "", password: plan.str("password"))
      try transfer(plan, files, playlist, &report)
      report["status"] = "SUCCESS"
      report["status_code"] = "100_SUCCEED"
      say("Transfer complete.")
    } catch let e as SyncFailure {
      failReport(&report, e.code, e.message)
      throw e
    } catch let e as CancellationError {
      failReport(&report, "800_FAILED_ON_USER_ABORT", "aborted by user")
      throw e
    } catch {
      failReport(&report, "900_FAILED_ON_UNKNOW_ERROR", "\(Swift.type(of: error)): \(error.userMessage)")
      throw error
    }
    return plan
  }

  // MARK: Isolation

  /// Applied before joining: the rules only match the speaker subnet, so they
  /// are harmless at home and the speaker never sees the Mac's traffic burst.
  private func isolate() throws {
    guard let isolation else { return }
    try isolation.enable()
    log("Traffic filter on")
  }

  private func unisolate() {
    guard let isolation, isolation.isActive else { return }
    do {
      try isolation.disable()
      log("Traffic filter off")
    } catch {
      say("warning: could not remove the traffic filter (\(error.userMessage)); use Merlin › Remove Traffic Filter")
    }
  }

  /// After leaving the speaker's Wi-Fi, give the network time to come back
  /// before reporting; if it doesn't, the report is saved for later.
  /// Not cancellable: the report matters even after an abort.
  func waitForInternet() -> Bool {
    if backend.reachable() { return true }
    say("Waiting for internet access to send the report to Merlin...")
    let deadline = Date().addingTimeInterval(timing.internetWait)
    while !backend.reachable() {
      if Date() > deadline { return false }
      Thread.sleep(forTimeInterval: min(Self.internetPollInterval, timing.internetWait))
    }
    return true
  }

  // MARK: Preparation

  private func prepareFiles(_ plan: JSONObject) throws -> [JSONObject] {
    let dir = cacheDir.appendingPathComponent("sync_files")
    update { $0[.prepare].current = nil }
    do {
      let files = try plan.objs("fileList").map { f -> JSONObject in
        try cancel.check()
        if let path = f.str("path") { // from the library: nothing to download
          guard fileSize(URL(fileURLWithPath: path)) > 0 else { throw MerlinError("missing local file \(path)") }
          return f
        }
        guard let filename = f.str("filename"), let url = f.str("url") else { throw MerlinError("plan entry without filename/url") }
        let dest = dir.appendingPathComponent((filename as NSString).lastPathComponent)
        // Like the app: reuse any non-empty cached file. Don't compare with
        // "filesize" — the API reports a placeholder (20000) for images.
        if fileSize(dest) == 0 {
          update { $0[.prepare].current = Self.label(f) }
          say("  downloading \(f.str("type") ?? "") \(filename) (\(f.str("title") ?? ""))")
          do {
            try backend.download(url, to: dest, cancel: cancel)
          } catch where !(error is CancellationError) && f.str("fallbackPath") != nil {
            // An optional image (e.g. a section's official cover): use ours.
            say("  warning: could not download \(filename) (\(error.userMessage)); using a generated cover")
            var out = f
            out["path"] = f.str("fallbackPath")
            return out
          }
        }
        var out = f
        out["path"] = dest.path
        return out
      }
      log("Prepare synchro content files succeed")
      return files
    } catch let e as CancellationError {
      throw e
    } catch {
      throw SyncFailure("202_FAILED_ON_PREPARE_CONTENT_FILES", error.userMessage)
    }
  }

  private func applyContent(_ plan: inout JSONObject) throws -> SpeakerPlaylist.Summary? {
    guard let content else { return nil }
    let started = monotonic()
    do {
      return try content.apply(to: &plan, say: { say($0) }, onConverted: { [self] done, total, title in
        update {
          $0[.prepare].filesDone = done
          $0[.prepare].filesTotal = total
          $0[.prepare].current = title.isEmpty ? nil : title
          $0[.prepare].secondsLeft = done > 0 ? (monotonic() - started) / Double(done) * Double(total - done) : nil
        }
      })
    } catch let e as CancellationError {
      throw e
    } catch {
      throw SyncFailure("203_FAILED_ON_PREPARE_CONTENT_PLAYLIST", "could not prepare the library for the speaker: \(error.userMessage)")
    }
  }

  private func writePlaylist(_ plan: JSONObject) throws -> URL {
    guard let text = plan["playlistText"] as? String else {
      throw SyncFailure("203_FAILED_ON_PREPARE_CONTENT_PLAYLIST", "plan has no playlistText")
    }
    let url = cacheDir.appendingPathComponent("playlist-\(plan.id("id") ?? "").json")
    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    log("Save playlist file in cache succeed")
    return url
  }

  // MARK: Transfer

  private func transfer(_ plan: JSONObject, _ files: [JSONObject], _ playlist: URL, _ report: inout Report) throws {
    let host = speakerOptions.host, port = speakerOptions.port
    say("Connecting to the speaker at \(host):\(port)...")
    speakerSSID = plan.str("ssid")
    linkDown = true // the first connection goes through the same retry loop
    defer { speaker?.close() }
    do {
      do {
        try onSpeaker("connect") { _ in } // reconnectSpeaker connects and pings
      } catch let e as SpeakerError where e.isLink {
        throw SyncFailure("510_FAILED_ON_SDK_ESTABLISH_CONNEXION", "speaker not reachable at \(host):\(port): \(e.message)")
      }
      log("Connect to speaker succeed")
      let info = try onSpeaker("read speaker info") { try readInfo($0, &report) }
      update { $0.complete(.connect, "Battery at \(info.batteryLevel) %\(info.charging ? ", charging" : "")") }

      let images = files.filter { $0.str("type") == "image" } // images first, like the app
      let audios = files.filter { $0.str("type") == "audio" }
      let name = playlist.lastPathComponent
      let playlistData = try Data(contentsOf: playlist)
      let stateURL = SpeakerState.url(cacheDir, mac: info.macAddress)
      self.stateURL = stateURL
      state = .load(stateURL, cardSize: info.totalSize)
      if checkAll { state.files = [:] }
      // Whatever happens next, what did arrive needn't be checked next time.
      defer { saveState() }

      update {
        $0[.playlist].expectedSeconds = state.playlistSeconds
        $0.begin(.check)
      }
      var known = try knownFiles(images + audios)
      if !known.isEmpty { say("\(known.count) file(s) already sent by an earlier transfer: not checking them again") }
      known.formUnion(try checkFiles(images + audios, known: known, extra: playlistData.count, info))

      func upload(skipping known: Set<String>) throws {
        let images = images.filter { !known.contains(Self.remoteName($0)) }
        let audios = audios.filter { !known.contains(Self.remoteName($0)) }
        update {
          for (step, files) in [(SyncStep.artwork, images), (.audio, audios)] {
            $0[step].filesTotal = files.count
            $0[step].bytesTotal = files.reduce(0) { $0 + localSize($1) }
          }
        }
        estimateUploads()
        var added = try uploadAll(images, .artwork, kind: "image")
        added += try uploadAll(audios, .audio, kind: "audio")
        say("  \(added) file(s) uploaded, \(files.count - added) already on the speaker")
      }
      /// Returns why the speaker refused the playlist, if it did.
      func applyPlaylist() throws -> String? {
        update { $0.begin(.playlist) }
        try onSpeaker("upload \(name)") { _ = try $0.syncFile(name, playlistData) }
        log("Upload playlist file on speaker succeed")
        say("Applying playlist (the speaker rebuilds its library; this can take a while)...")
        // The speaker drops what the new playlist doesn't use.
        let wanted = Set((images + audios).map(Self.remoteName))
        state.files = state.files.filter { wanted.contains($0.key) }
        saveState()
        do {
          let started = monotonic(), reconnectsBefore = reconnects
          try onSpeaker("apply playlist") { try $0.updatePlaylist(name) }
          if reconnects == reconnectsBefore { state.playlistSeconds = monotonic() - started }
          return nil
        } catch let e as SpeakerError where !e.isLink {
          // Take nothing for granted from now on. Missing files show by name;
          // for anything else, contents have to be compared.
          state.files = e.message.contains(Self.missingFile) ? [:] : state.files.mapValues { _ in SpeakerState.unsure }
          return e.message
        }
      }

      try upload(skipping: known)
      if report.str("type") == "TRANSFERT" { report["device_content_added"] = audios.count }
      var refusal = try applyPlaylist()
      if let missing = refusal, missing.contains(Self.missingFile), !known.isEmpty {
        // Changed behind our back (the phone app, another Mac, a wiped card).
        say("  the speaker misses files sent earlier (\(missing)): checking all of them...")
        update { $0.begin(.check) }
        let info = try onSpeaker("read speaker info") { try $0.info() }
        try upload(skipping: checkFiles(images + audios, known: [], extra: playlistData.count, info))
        refusal = try applyPlaylist()
      }
      if let refusal {
        let code = refusal.contains("IMAGE_NOT_FOUND") ? "601_FAILED_ON_SDK_PLAYLIST_UPDATE_IMAGE_NOT_FOUND"
          : refusal.contains("MUSIC_NOT_FOUND") ? "602_FAILED_ON_SDK_PLAYLIST_UPDATE_AUDIO_NOT_FOUND"
          : "503_FAILED_ON_SDK_PLAYLIST_UPDATE"
        throw SyncFailure(code, "updatePlaylist: \(refusal)")
      }
      log("Update playlist on speaker succeed")

      try bestEffort("Set time on speaker") { try $0.setDate(Date()) }
      if let slot = plan.obj("time_slot") {
        let (week, weekend) = Self.enablingHours(slot)
        try bestEffort("Set enabling hours on speaker") { try $0.setEnablingHours(week, weekend) }
      }
      let pending = plan.str("pendingSsid")?.trimmingCharacters(in: .whitespaces) ?? ""
      if !pending.isEmpty {
        try bestEffort("Set Wifi configuration on speaker") { try $0.setWifi(ssid: pending, password: plan.str("pendingPassword") ?? "") }
      }
      try bestEffort("End synchronization") { try $0.endSynchronization() }
      update { $0.complete(.playlist) }
    } catch let e as SpeakerError {
      switch e.kind {
      case .timeout: throw SyncFailure("508_FAILED_ON_SDK_TIMEOUT", e.message)
      case .link: throw SyncFailure("509_FAILED_ON_SDK_CONNEXION_LOST", e.message)
      case .refused: throw SyncFailure("502_FAILED_ON_SDK_UPLOAD_FILE", e.message)
      }
    }
  }

  /// Runs a speaker operation; if the link fails (timeout, socket closed, TCP
  /// error) reconnects and tries again — the app does the same ("Rescue").
  /// A failed reconnect counts as one attempt. Answers from the speaker
  /// (e.g. NOT_ENOUGH_SPACE) are not retried.
  @discardableResult
  private func onSpeaker<T>(_ what: String, _ body: (Speaker) throws -> T) throws -> T {
    var attempt = 0
    while true {
      do {
        if linkDown { try reconnectSpeaker() }
        if progress.notice != nil { update { $0.notice = nil } }
        return try body(speaker!)
      } catch let e as SpeakerError where e.isLink {
        attempt += 1
        if attempt > Self.linkRetries { throw e }
        noteLinkProblem(what, e, attempt)
        linkDown = true
        try cancel.sleep(retryPause(attempt))
      }
    }
  }

  private func retryPause(_ attempt: Int) -> Double {
    attempt - 1 < timing.backoff.count ? timing.backoff[attempt - 1] : timing.backoff.last ?? 1
  }

  private func noteLinkProblem(_ what: String, _ error: SpeakerError, _ attempt: Int) {
    if connectedOnce {
      say("  speaker didn't respond during \(what) (\(error.message)); reconnecting in \(Self.fmt(retryPause(attempt)))s (retry \(attempt)/\(Self.linkRetries))...")
      if let ssid = speakerSSID, attempt == 1 { say("  (if this Mac left the speaker's Wi-Fi, rejoin \(ssid))") }
    } else {
      say("  speaker not reachable yet (\(error.message)); retrying (\(attempt)/\(Self.linkRetries))...")
    }
    update {
      $0.notice = connectedOnce ? "The speaker stopped answering. Reconnecting…" : "The speaker isn't answering yet. Trying again…"
    }
    trace("!! link problem during \(what): \(error.message) — \(networkSnapshot())")
  }

  static func fmt(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(d) }

  /// One reconnect attempt, bounded by linkWindow: connect, then make sure the
  /// speaker actually answers (a just-rebooted speaker can accept TCP before
  /// it handles commands). In auto Wi-Fi mode, first rejoin its access point.
  private func reconnectSpeaker() throws {
    do {
      if connectedOnce {
        speaker?.close()
        wifi.rejoinSpeaker()
      }
      speaker = try connectWithRetry(timeout: timing.linkWindow)
      try speaker!.ping(timeout: min(speakerOptions.ackTimeout, Self.pingTimeout))
      if connectedOnce {
        reconnects += 1
        log("Reconnected to the speaker")
        trace("reconnected — \(networkSnapshot())")
      }
      connectedOnce = true
      linkDown = false
    } catch let e as SpeakerError where e.isLink {
      speaker?.close()
      if connectedOnce { trace("reconnect attempt failed: \(e.message) — \(networkSnapshot())") }
      throw e
    }
  }

  private func connectWithRetry(timeout: Double) throws -> Speaker {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
      do {
        return try Speaker(speakerOptions).connect()
      } catch let e as SpeakerError {
        if Date() > deadline {
          throw SpeakerError.link("speaker not reachable at \(speakerOptions.host):\(speakerOptions.port): \(e.message)")
        }
        try cancel.sleep(min(Self.connectRetryPause, timeout))
      }
    }
  }

  private func trace(_ msg: String) { speakerOptions.logger?(msg) }

  /// Which network the Mac is on right now (speaker AP is 192.168.4.x).
  private func networkSnapshot() -> String {
    let ip = MacNetwork.ipv4(of: "en0")
    let route = (try? Shell.run("/sbin/route", ["-n", "get", "default"]))?.text ?? ""
    let gw = route.range(of: #"(?<=gateway: )\S+"#, options: .regularExpression).map { route[$0] }
    return "mac wifi ip=\(ip ?? "none") default gw=\(gw.map(String.init) ?? "none")"
  }

  private func readInfo(_ s: Speaker, _ report: inout Report) throws -> SpeakerInfo {
    let i = try s.info()
    say("Speaker: firmware \(i.firmwareVersion), battery \(i.batteryLevel)%\(i.charging ? " (charging)" : ""), \(i.availableSpace)/\(i.totalSize) free")
    report["firmware_version"] = i.firmwareVersion
    report["sd_size"] = Int(i.totalSize)
    report["available_size"] = Int(i.availableSpace)
    report["mac_address"] = i.macAddress
    return i
  }

  private static func remoteName(_ f: JSONObject) -> String { ((f.str("filename") ?? "") as NSString).lastPathComponent }

  /// How a file is called on screen: its title, and its artist if known.
  private static func label(_ f: JSONObject) -> String {
    let title = f.str("title") ?? "", artist = f.str("artist") ?? ""
    if title.isEmpty { return "Untitled" }
    return artist.isEmpty || artist == title ? title : "\(title) · \(artist)"
  }

  /// In the speaker's answer to a playlist that uses files it doesn't have.
  private static let missingFile = "NOT_FOUND"

  /// The files earlier syncs put on the speaker with this very content.
  private func knownFiles(_ files: [JSONObject]) throws -> Set<String> {
    var known: Set<String> = []
    for f in files {
      try cancel.check()
      let name = Self.remoteName(f)
      guard let sha = state.files[name] else { continue }
      let data = try Data(contentsOf: URL(fileURLWithPath: f.str("path") ?? ""), options: .mappedIfSafe)
      if SpeakerState.hash(data) == sha { known.insert(name) }
    }
    return known
  }

  /// Whether to have the speaker hash a file, which is slow, rather than go by
  /// its name and size.
  private func mustCompare(_ name: String, _ sha: String) -> Bool {
    checkAll || state.isDoubtful(name, sha256: sha)
  }

  private func saveState() {
    guard let stateURL else { return }
    do {
      try state.save(stateURL)
    } catch {
      log("could not save the speaker's state: \(error.userMessage)")
    }
  }

  private func localSize(_ f: JSONObject) -> Int { fileSize(URL(fileURLWithPath: f.str("path") ?? "")) }

  /// Asks the speaker about the files not known to be there, and returns those
  /// it has: they needn't be checked again, in this sync or (even if this one
  /// is interrupted) in the next ones.
  ///
  /// Refuses, before uploading anything, a transfer the speaker can't hold —
  /// rather than failing on NOT_ENOUGH_SPACE after a long upload. Files the
  /// speaker no longer needs are only dropped once the new playlist is
  /// applied, i.e. after the uploads, so they still count as used here.
  private func checkFiles(_ files: [JSONObject], known: Set<String>, extra: Int, _ info: SpeakerInfo) throws -> Set<String> {
    let total = files.reduce(extra) { $0 + localSize($1) }
    let free = Int(info.availableSpace), card = Int(info.totalSize)
    func fmt(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
    if total > card {
      throw SyncFailure("502_FAILED_ON_SDK_UPLOAD_FILE",
                        "the selection (\(fmt(total))) is larger than the speaker's whole card (\(fmt(card))): uncheck some folders")
    }
    let unknown = files.filter { !known.contains(Self.remoteName($0)) }
    guard !unknown.isEmpty else {
      update { $0.complete(.check, "Everything is already there") }
      return []
    }
    say("Checking what's already on the speaker (\(unknown.count) file(s), \(fmt(free)) free)...")
    // Files it has to hash (see mustCompare) take much longer.
    let costs = unknown.map { f in
      Self.lookupSeconds + (checkAll || state.files[Self.remoteName(f)] != nil ? Double(localSize(f)) / Self.hashedBytesPerSecond : 0)
    }
    var pace = PaceEstimator(total: costs.reduce(0, +))
    update { $0[.check].filesTotal = unknown.count }
    var needed = extra
    var present: Set<String> = []
    for (f, cost) in zip(unknown, costs) {
      try cancel.check()
      let started = monotonic()
      let filename = Self.remoteName(f)
      let data = try Data(contentsOf: URL(fileURLWithPath: f.str("path") ?? ""), options: .mappedIfSafe)
      let sha = SpeakerState.hash(data)
      update {
        $0[.check].current = Self.label(f)
        $0[.check].secondsLeft = pace.secondsLeft
      }
      let remote = try onSpeaker("check \(filename)") { try $0.searchFile(filename, verify: mustCompare(filename, sha), size: data.count) }
      if remote.holds(sha256: sha, size: data.count) {
        state.files[filename] = sha
        present.insert(filename)
      } else {
        // A different version already there gets replaced: only the growth counts.
        needed += max(0, data.count - (remote.found ? Int(remote.size ?? 0) : 0))
      }
      pace.record(cost: cost, seconds: monotonic() - started)
      update { $0[.check].filesDone += 1 }
    }
    if needed > free {
      throw SyncFailure("502_FAILED_ON_SDK_UPLOAD_FILE",
                        "not enough space on the speaker: \(fmt(needed)) to upload, \(fmt(free)) free (\(fmt(card)) card). "
                          + "What it no longer needs is only removed after the transfer: uncheck some folders")
    }
    log("Space check: \(needed) B to upload, \(free) B free")
    say("  \(present.count) of \(unknown.count) already there")
    let toSend = unknown.count - present.count
    update { $0.complete(.check, toSend == 0 ? "Everything is already there" : "\(counted(toSend, "file")) to send") }
    return present
  }

  /// Time left for the uploads still to do.
  private func estimateUploads() {
    update {
      for step in [SyncStep.artwork, .audio] where $0[step].status != .done {
        $0[step].secondsLeft = estimator.secondsLeft(files: $0[step].filesTotal - $0[step].filesDone,
                                                     bytes: $0[step].bytesTotal - $0[step].bytesDone)
      }
    }
  }

  /// Sends files the speaker doesn't have (see checkFiles).
  private func uploadAll(_ files: [JSONObject], _ step: SyncStep, kind: String) throws -> Int {
    guard !files.isEmpty else {
      update { $0.complete(step, "Nothing new to send") }
      return 0
    }
    // Not begin(): the next step's totals are already known.
    update { $0[step].status = .running }
    var added = 0, bytesBefore = 0
    for (i, f) in files.enumerated() {
      try cancel.check()
      let name = Self.remoteName(f), number = "[\(kind) \(i + 1)/\(files.count)]", title = Self.label(f)
      let data = try Data(contentsOf: URL(fileURLWithPath: f.str("path") ?? ""))
      update { $0[step].current = title }
      // Until the speaker confirms it, what it holds under this name is unsure.
      state.files[name] = SpeakerState.unsure
      var retrying = false
      let started = Date(), reconnectsBefore = reconnects
      func sent(_ bytes: Int, of total: Int) {
        out.print("\r  \(number) \(title) \(bytes * 100 / max(total, 1))%")
        update {
          $0[step].bytesDone = bytesBefore + bytes
          // Bytes are flowing: this file's fixed cost is (mostly) behind it.
          $0[step].secondsLeft = estimator.secondsLeft(files: files.count - i - 1, bytes: $0[step].bytesTotal - $0[step].bytesDone)
        }
      }
      let result = try onSpeaker("\(kind) \(i + 1)/\(files.count) \(name)") { s in
        defer { retrying = true }
        // After a dropped connection, some or all of the file may be there.
        return retrying ? try s.syncFile(name, data, progress: sent) : try s.upload(name, data, progress: sent)
      }
      state.files[name] = SpeakerState.hash(data)
      // Time lost reconnecting says nothing about the pace.
      if reconnects == reconnectsBefore { estimator.record(bytes: data.count, seconds: Date().timeIntervalSince(started)) }
      bytesBefore += data.count
      update {
        $0[step].filesDone += 1
        $0[step].bytesDone = bytesBefore
      }
      estimateUploads()
      let outcome = result == .uploaded ? "uploaded" : "already present"
      out.print("\r  \(number) \(title) (\(name)) \(outcome)\n")
      // This lands in the report to Merlin: no titles.
      log("\(number) \(name) (\(data.count) B) \(outcome)")
      if result == .uploaded { added += 1 }
    }
    log("Upload \(kind) files succeed")
    update { $0.complete(step, "\(counted(files.count, "file")) sent") }
    return added
  }

  /// Weekday window then weekend window; a disabled window is sent as
  /// 10:00-10:00, exactly like the app.
  static func enablingHours(_ slot: JSONObject) -> (Speaker.Window, Speaker.Window) {
    let offTime = (10, 0)
    let off: Speaker.Window = (offTime, offTime)
    func hm(_ key: String) -> (Int, Int) {
      let parts = (slot.str(key) ?? "").split(separator: ":").map { Int($0) ?? 0 }
      return (parts.first ?? offTime.0, parts.count > 1 ? parts[1] : offTime.1)
    }
    let week = slot.flag("weekDayActive") ? (hm("weekDayStart"), hm("weekDayStop")) : off
    let weekend = slot.flag("weekEndActive") ? (hm("weekEndStart"), hm("weekEndStop")) : off
    return (week, weekend)
  }

  /// Optional steps: retried on link errors, otherwise failures are only logged.
  private func bestEffort(_ what: String, _ body: (Speaker) throws -> Void) throws {
    do {
      try onSpeaker(what.lowercased(), body)
      log("\(what) succeed")
    } catch let e as SpeakerError {
      log("\(what) failed, error ignored: \(e.message)")
      say("  warning: \(what.lowercased()) failed (\(e.message))")
    }
  }

  private func failReport(_ report: inout Report, _ code: String, _ message: String) {
    log(message)
    update { $0.stop(code.hasPrefix("800") ? .stopped : .failed) }
    report["status"] = "FAIL"
    report["status_code"] = code
  }

  // MARK: Reporting

  private var pendingReportURL: URL { cacheDir.appendingPathComponent("pending_report.json") }

  private func reportBody(_ report: Report) -> JSONObject {
    var body = report
    body["logs"] = Array(logs.suffix(Self.reportedLogLines))
    return body
  }

  /// Returns whether Merlin got it.
  private func sendReport(_ id: String, _ report: Report) -> Bool {
    var lastError: Error?
    for attempt in 0..<Self.reportAttempts {
      Thread.sleep(forTimeInterval: Double(attempt))
      do {
        try backend.reportSynchro(id: id, body: reportBody(report))
        try? FileManager.default.removeItem(at: pendingReportURL)
        say("Report sent to the Merlin backend.")
        return true
      } catch {
        lastError = error
      }
    }
    if let lastError { say("Merlin didn't take the report: \(lastError.userMessage)") }
    return false
  }

  private func savePendingReport(_ id: String, _ report: Report) {
    saveJSON("pending_report.json", ["id": id, "body": reportBody(report)])
    say("Report not sent; it will be sent at the next sync.")
  }

  private func resendPendingReport() {
    guard let data = try? Data(contentsOf: pendingReportURL),
          let pending = try? JSON.parse(data) as? JSONObject,
          let id = pending.id("id") else { return }
    if (try? backend.reportSynchro(id: id, body: pending.obj("body") ?? [:])) != nil {
      try? FileManager.default.removeItem(at: pendingReportURL)
    }
  }

  private func saveJSON(_ name: String, _ obj: JSONObject) {
    try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    try? JSON.data(obj, pretty: true).write(to: cacheDir.appendingPathComponent(name))
  }

  private func fileSize(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
  }

  private func log(_ msg: String) { logs.append(msg) }

  private func say(_ msg: String) {
    out.print(msg + "\n")
    log(msg)
  }
}

/// Where a sync's progress goes. "\r" rewrites the current line (progress).
public protocol SyncOutput: AnyObject {
  func print(_ text: String)
}

/// A thread-safe text log understanding "\r"; the UI reads `lines`.
public final class SyncLog: SyncOutput, @unchecked Sendable {
  private let lock = NSLock()
  private var _lines: [String] = [""]
  public var onChange: (() -> Void)?

  public init() {}

  public func print(_ text: String) {
    lock.withLock {
      var current = _lines.removeLast()
      for ch in text {
        switch ch {
        case "\r": current = ""
        case "\n", "\r\n":
          _lines.append(current)
          current = ""
        default: current.append(ch)
        }
      }
      _lines.append(current)
    }
    onChange?()
  }

  public func line(_ text: String) { print(text + "\n") }

  public var lines: [String] {
    lock.withLock { _lines.last?.isEmpty == true ? Array(_lines.dropLast()) : _lines }
  }

  public var text: String { lines.joined(separator: "\n") }
}
