import Foundation
import os
import Testing
@testable import MerlinCore

/// Simulated network: while the laptop is on the speaker's access point the
/// Merlin API is unreachable, and any attempt to use it is recorded.
final class SimNet {
  var onSpeaker = false
  var userReconnects = true
  var offlineCalls: [String] = []
}

final class StubBackend: SyncBackend {
  var plan: JSONObject
  let contents: [String: Data]
  let net: SimNet
  var reports: [(String, JSONObject)] = []
  var downloads: [String] = []
  var failReports = false
  var failDownloads = false

  init(plan: JSONObject, contents: [String: Data], net: SimNet) {
    self.plan = plan
    self.contents = contents
    self.net = net
  }

  func reachable() -> Bool { !net.onSpeaker }

  func createSynchro(type: String) throws -> JSONObject {
    try guardOnline("create_synchro")
    var p = plan
    p["type"] = type
    return p
  }

  func download(_ url: String, to dest: URL, cancel: CancelToken?) throws {
    try guardOnline("download")
    if failDownloads { throw MerlinError("bad URI") }
    downloads.append(url)
    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let data = contents[url] else { throw BackendError("404 for \(url)") }
    try data.write(to: dest)
  }

  func reportSynchro(id: String, body: JSONObject) throws {
    try guardOnline("report_synchro")
    if failReports { throw BackendError("server error") }
    reports.append((id, body))
  }

  private func guardOnline(_ call: String) throws {
    guard net.onSpeaker else { return }
    net.offlineCalls.append(call)
    throw BackendError("can't reach api.hello-merlin.com", offline: true)
  }
}

final class NoWifi: SyncWifi {
  let net: SimNet
  var events: [String]?
  init(_ net: SimNet, events: [String]? = nil) {
    self.net = net
    self.events = events
  }
  func rememberHome() {}
  func joinSpeaker(ssid: String, password: String?) throws { events?.append("join"); net.onSpeaker = true }
  func rejoinSpeaker() {}
  func restore() { events?.append("restore"); net.onSpeaker = !net.userReconnects }
}

final class FakeIsolation: TrafficFilter {
  var events: [String] = []
  var failEnable = false
  private(set) var isActive = false
  func enable() throws {
    if failEnable { throw MerlinError("pfctl -E failed") }
    isActive = true
    events.append("filter_on")
  }
  func disable() throws {
    isActive = false
    events.append("filter_off")
  }
}

final class Captured: SyncOutput {
  private let printed = Locked("")
  var text: String { printed.value }
  func print(_ s: String) { printed.mutate { $0 += s } }
}

struct FakeMedia: MediaTools {
  func probe(_ path: URL) throws -> MediaInfo {
    MediaInfo(title: "Histoire de papa", duration: 60, codec: "pcm_s16le", sampleRate: 48_000, channels: 1, bitRate: 768_000, hasCover: false)
  }
  func prepareAudio(_ src: URL, _ dest: URL, _ info: MediaInfo) throws -> ImportAction {
    try Data("MP3 of papa".utf8).write(to: dest)
    return .transcoded
  }
  func extractCover(_ src: URL, _ dest: URL, _ info: MediaInfo) throws -> Bool { false }
  func encodeMP3(_ src: URL, _ dest: URL, kbps: Int) throws { try Data("MP3 \(kbps)k of papa".utf8).write(to: dest) }
  func folderCover(_ title: String, _ dest: URL) throws { try Data("cover titled \(title)".utf8).write(to: dest) }
}

func tempDir() -> URL {
  let d = FileManager.default.temporaryDirectory.appendingPathComponent("merlin-test-\(UUID().uuidString)")
  try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
  return d
}

let playlist = #"[{"uuid":"u1","title":"Contes","child":[{"uuid":"a1","title":"Le loup"}]}]"#

@Suite
final class SyncTests {
  let fake = FakeSpeaker()
  let dir = tempDir()
  let audio: Data
  let net = SimNet()
  let backend: StubBackend

  init() {
    var bytes = Data(count: 250_000) // one call: byte by byte is slow in debug builds
    bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
    audio = bytes
    let plan: JSONObject = [
      "id": "syn-42",
      "fileList": [
        ["type": "audio", "url": "https://cdn/a1.mp3", "filename": "a1.mp3", "title": "Le loup", "filesize": 250_000],
        ["type": "image", "url": "https://cdn/u1.jpg", "filename": "u1.jpg", "title": "Contes"],
      ] as [JSONObject],
      "playlistText": playlist,
      "time_slot": [
        "weekDayActive": true, "weekDayStart": "07:30", "weekDayStop": "19:45",
        "weekEndActive": false, "weekEndStart": "08:00", "weekEndStop": "20:00",
      ] as JSONObject,
      "pendingSsid": "Home", "pendingPassword": "pw",
    ]
    backend = StubBackend(plan: plan, contents: ["https://cdn/a1.mp3": audio, "https://cdn/u1.jpg": Data("JPEGDATA".utf8)], net: net)
  }

  deinit {
    fake.stop()
    try? FileManager.default.removeItem(at: dir)
  }

  static var fast: Sync.Timing {
    var t = Sync.Timing()
    t.backoff = Array(repeating: 0.01, count: Sync.linkRetries)
    t.linkWindow = 0.5
    t.internetWait = 0
    return t
  }

  func sync(
    out: Captured = Captured(), ackTimeout: Double = Speaker.ackTimeout, port: Int? = nil,
    logger: (@Sendable (String) -> Void)? = nil,
    wifi: SyncWifi? = nil, isolation: TrafficFilter? = nil, content: SpeakerPlanContent? = nil, checkAll: Bool = false,
    onTransferEnd: ((JSONObject) -> Void)? = nil, onProgress: (@Sendable (SyncProgress) -> Void)? = nil,
    timing: Sync.Timing = SyncTests.fast
  ) -> Sync {
    Sync(
      backend: backend, cacheDir: dir, wifi: wifi ?? NoWifi(net),
      speaker: SpeakerOptions(host: "127.0.0.1", port: port ?? fake.port, logger: logger, ackTimeout: ackTimeout),
      out: out, isolation: isolation, content: content, checkAll: checkAll, onTransferEnd: onTransferEnd, onProgress: onProgress, timing: timing)
  }

  var lastReport: JSONObject { backend.reports.last?.1 ?? [:] }

  @Test func fullSync() throws {
    try sync().run()
    #expect(fake.files["a1.mp3"] == [UInt8](audio))
    #expect(fake.file("u1.jpg") == "JPEGDATA")
    #expect(fake.file("playlist-syn-42.json") == playlist)
    #expect(fake.playlistUpdates == ["playlist-syn-42.json"])
    #expect(fake.hours == [7, 30, 19, 45, 10, 0, 10, 0])
    #expect(fake.wifi?.0 == "Home" && fake.wifi?.1 == "pw")
    #expect(fake.date != nil)
    #expect(fake.commands.contains(WireProtocol.Cmd.endSynchronization))
    #expect(backend.reports.last?.0 == "syn-42")
    #expect(lastReport.str("status") == "SUCCESS")
    #expect(lastReport.str("status_code") == "100_SUCCEED")
    #expect(lastReport.str("type") == "TRANSFERT")
    #expect(lastReport.str("firmware_version") == "1.4.27")
    #expect(lastReport.int("sd_size") == 8_000_000)
    #expect(net.offlineCalls.isEmpty, "Merlin API was called while on the speaker's Wi-Fi")
  }

  /// The filter must be on before joining the speaker's Wi-Fi and off once
  /// the speaker part is over, before going back home.
  @Test func trafficFilterWrapsTheSpeakerPart() throws {
    let iso = FakeIsolation()
    let wifi = NoWifi(net, events: [])
    var ended = false
    try sync(
      wifi: wifi, isolation: iso,
      onTransferEnd: { _ in
        ended = true; iso.events.append("transfer_end")
      }
    ).run()
    #expect(ended)
    #expect(iso.events == ["filter_on", "transfer_end", "filter_off"])
    #expect(wifi.events == ["join", "restore"])
    #expect(lastReport.str("status") == "SUCCESS")
  }

  @Test func doesNotJoinTheSpeakerIfTheFilterCannotBeApplied() {
    let iso = FakeIsolation()
    iso.failEnable = true
    let wifi = NoWifi(net, events: [])
    #expect(throws: MerlinError.self) { try sync(wifi: wifi, isolation: iso).run() }
    #expect(!(wifi.events ?? []).contains("join"))
    #expect(lastReport.str("status") == "FAIL")
  }

  @Test func theLibraryReplacesTheServersContent() throws {
    let lib = try MediaLibrary(root: dir.appendingPathComponent("Library"))
    let folder = try lib.addFolder("Mes histoires", section: "contes") // matches "Contes" without case
    let src = dir.appendingPathComponent("papa.wav")
    try Data("RIFF".utf8).write(to: src)
    let (track, _) = try lib.importFile(src, into: .folder(folder.id), media: FakeMedia())

    let out = Captured()
    let content = SpeakerPlaylist(library: lib, settingID: "s1", coverDir: dir.appendingPathComponent("covers"), media: FakeMedia())
    try sync(out: out, content: content).run()
    #expect(fake.file("\(track.id).mp3") == "MP3 of papa")
    #expect(fake.files["\(track.id).jpg"]?.isEmpty == false) // a default cover
    #expect(fake.file("\(folder.id).jpg") == "cover titled Mes histoires")
    #expect(fake.file("u1.jpg") == "JPEGDATA") // the section keeps Merlin's cover
    #expect(fake.files["a1.mp3"] == nil, "the server's episode is replaced")
    let tree = try JSON.parse(fake.file("playlist-syn-42.json")!) as! [JSONObject]
    #expect(tree.map { $0.str("title") } == ["Contes"])
    let kids = tree[0].objs("child")
    #expect(kids.map { $0.str("title") } == ["Mes histoires"])
    #expect(kids[0].objs("child").map { $0.str("title") } == ["Histoire de papa"])
    #expect(backend.downloads == ["https://cdn/u1.jpg"], "library files are never downloaded")
    #expect(out.text.contains("Sending 1 episode(s) in 1 folder(s) from your library"))
    #expect(lib.sections().first == "Contes", "the speaker's sections are remembered")
    #expect(lastReport.str("status") == "SUCCESS")
  }

  @Test func userNeverReconnectsReportIsKeptForLater() throws {
    net.userReconnects = false
    let out = Captured()
    try sync(out: out).run()
    #expect(net.offlineCalls.isEmpty, "no API attempt should be made while still offline")
    #expect(backend.reports.isEmpty)
    #expect(out.text.contains("will be sent at the next sync"))
    let pending = try JSON.parse(Data(contentsOf: dir.appendingPathComponent("pending_report.json"))) as! JSONObject
    #expect(pending.str("id") == "syn-42" && pending.obj("body")?.str("status") == "SUCCESS")

    net.onSpeaker = false
    net.userReconnects = true
    try sync().run()
    #expect(backend.reports.map { $0.1.str("status") } == ["SUCCESS", "SUCCESS"])
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("pending_report.json").path))
  }

  /// The speaker stops answering an upload: reconnect and carry on.
  @Test func recoversWhenSpeakerStopsAnsweringAnUpload() throws {
    fake.silentUploads = [2] // the audio file (images go first)
    let out = Captured()
    try sync(out: out, ackTimeout: 0.1).run()
    #expect(fake.files["a1.mp3"] == [UInt8](audio))
    #expect(fake.file("playlist-syn-42.json") == playlist)
    #expect(fake.connections == 2)
    #expect(out.text.range(of: #"speaker didn't respond during audio 1/1 a1\.mp3 .*reconnecting in [\d.]+s \(retry 1/8\)"#, options: .regularExpression) != nil)
    #expect(lastReport.str("status") == "SUCCESS")
    let logs = lastReport["logs"] as? [String] ?? []
    #expect(logs.contains { $0.contains("[audio 1/1] a1.mp3 (250000 B) uploaded") }, "per-file results are reported")
  }

  @Test func reconnectSurvivesASpeakerNotReadyYet() throws {
    fake.silentUploads = [2]
    fake.silentPings = [2] // 1 = initial ping, 2 = first ping after reconnecting
    let traces = Locked<[String]>([])
    try sync(ackTimeout: 0.1, logger: { m in traces.mutate { $0.append(m) } }).run()
    #expect(lastReport.str("status") == "SUCCESS")
    #expect(fake.connections == 3)
    let t = traces.value
    #expect(t.contains { $0.hasPrefix("!! link problem during audio 1/1 a1.mp3") && $0.contains("mac wifi ip=") })
    #expect(t.contains { $0.hasPrefix("reconnect attempt failed: timed out waiting for cmd 2") })
    #expect(t.contains { $0.hasPrefix("reconnected — mac wifi ip=") })
  }

  @Test func ridesOutSpeakerResettingNewConnections() throws {
    fake.silentUploads = [2]
    fake.resetAfterDrop = 3
    let out = Captured()
    try sync(out: out, ackTimeout: 0.1).run()
    #expect(lastReport.str("status") == "SUCCESS")
    #expect(fake.files["a1.mp3"] == [UInt8](audio))
    #expect(fake.connections == 5) // working, 3 reset at once, working again
    #expect(out.text.range(of: "the speaker (reset|closed) the connection|socket closed by speaker", options: .regularExpression) != nil)
  }

  @Test func ridesOutSeveralConsecutiveFailures() throws {
    fake.silentUploads = Set(2...6)
    try sync(ackTimeout: 0.1).run()
    #expect(lastReport.str("status") == "SUCCESS")
    #expect(fake.connections == 6)
  }

  @Test func givesUpAfterAllRetriesWhenSpeakerStaysSilent() {
    fake.silentUploads = Set(2...100)
    let error = #expect(throws: SyncFailure.self) { try sync(ackTimeout: 0.1).run() }
    #expect(error?.code == "508_FAILED_ON_SDK_TIMEOUT")
    #expect(fake.connections == 1 + Sync.linkRetries) // first try + one reconnect per retry
    #expect(lastReport.str("status_code") == "508_FAILED_ON_SDK_TIMEOUT")
  }

  @Test func unreachableAtFirstIsRetriedThenReportedAsConnectionFailure() {
    let closed = FakeSpeaker()
    let port = closed.port
    closed.stop()
    var timing = Self.fast
    timing.linkWindow = 0
    let out = Captured()
    let error = #expect(throws: SyncFailure.self) { try sync(out: out, port: port, timing: timing).run() }
    #expect(error?.code == "510_FAILED_ON_SDK_ESTABLISH_CONNEXION")
    #expect(out.text.components(separatedBy: "speaker not reachable yet").count - 1 == Sync.linkRetries)
  }

  @Test func speakerRefusalIsNotRetried() {
    fake.uploadRefusal = 2 // NOT_ENOUGH_SPACE
    let error = #expect(throws: SyncFailure.self) { try sync(ackTimeout: 0.1).run() }
    #expect(error?.code == "502_FAILED_ON_SDK_UPLOAD_FILE")
    #expect(error?.message.contains("NOT_ENOUGH_SPACE") == true)
    #expect(fake.connections == 1)
  }

  @Test func speakerLogTracesTheProtocolWithoutWifiCredentials() throws {
    let lines = Locked<[String]>([])
    try sync(logger: { m in lines.mutate { $0.append(m) } }).run()
    let trace = lines.value.joined(separator: "\n")
    #expect(trace.contains("-> upload_file a1.mp3 (250000 B)"))
    #expect(trace.range(of: #"<- upload_file SHA256_VALID \[\d+ms\]"#, options: .regularExpression) != nil)
    #expect(trace.contains("-> search_file u1.jpg verify=false"))
    #expect(trace.contains("-> update_playlist playlist-syn-42.json"))
    #expect(trace.contains("-> set_wifi [REDACTED]"))
    #expect(!trace.contains("Home"))
  }

  @Test func secondSyncSkipsDownloadsAndUploads() throws {
    try sync().run()
    let out = Captured()
    try sync(out: out).run()
    #expect(backend.downloads.count == 2)
    #expect(out.text.contains("0 file(s) uploaded, 2 already on the speaker"))
  }

  /// Files asked about or sent, playlists aside.
  func asked(_ body: () throws -> Void) rethrows -> Int {
    let before = fake.commands.filter { $0 == WireProtocol.Cmd.searchFile }.count
    try body()
    return fake.commands.filter { $0 == WireProtocol.Cmd.searchFile }.count - before - 1
  }

  @Test func filesSentEarlierAreNotCheckedAgain() throws {
    #expect(try asked { try sync().run() } == 2)
    #expect(try asked { try sync().run() } == 0)
    #expect(try asked { try sync(checkAll: true).run() } == 2, "unless asked to")
    // One file changed on the Mac: only that one goes.
    try Data("NEW COVER".utf8).write(to: dir.appendingPathComponent("sync_files/u1.jpg"))
    #expect(try asked { try sync().run() } == 1)
    #expect(fake.file("u1.jpg") == "NEW COVER")
    // Another card: nothing is taken for granted.
    fake.totalSize += 1
    #expect(try asked { try sync().run() } == 2)
  }

  @Test func filesThatVanishedAreSentAgain() throws {
    fake.required = ["a1.mp3", "u1.jpg"]
    try sync().run()
    fake.remove("a1.mp3") // e.g. a sync from the phone
    let out = Captured()
    try sync(out: out).run()
    #expect(out.text.contains("misses files sent earlier"))
    #expect(fake.files["a1.mp3"] == [UInt8](audio))
    #expect(lastReport.str("status") == "SUCCESS")
    #expect(try asked { try sync().run() } == 0)
  }

  @Test func anInterruptedTransferIsRememberedToo() throws {
    fake.silentUploads = Set(2...100) // the image arrives, the audio never does
    #expect(throws: SyncFailure.self) { try sync(ackTimeout: 0.1).run() }
    fake.silentUploads = []
    #expect(try asked { try sync().run() } == 1)
    #expect(fake.files["a1.mp3"] == [UInt8](audio))
  }

  /// The files whose contents a sync had the speaker compare, playlist aside.
  func compared(_ make: (@escaping @Sendable (String) -> Void) -> Sync) throws -> [String] {
    let lines = Locked<[String]>([])
    try make { m in lines.mutate { $0.append(m) } }.run()
    return lines.value.filter { $0.contains("-> search_file") && $0.contains("verify=true") }
      .compactMap { l in ["u1.jpg", "a1.mp3"].first(where: l.contains) }
  }

  @Test func unknownFilesAreRecognisedByNameAndSize() throws {
    fake.put("a1.mp3", [UInt8](audio))
    fake.put("u1.jpg", Array("OLD".utf8)) // another size: another cover
    #expect(try compared { sync(logger: $0) }.isEmpty)
    #expect(fake.file("u1.jpg") == "JPEGDATA")
    #expect(uploads == 2, "u1.jpg and the playlist")
  }

  @Test func contentsAreComparedWhenTheSizeIsntEnough() throws {
    fake.put("u1.jpg", Array("DATAJPEG".utf8)) // same size
    #expect(try compared { sync(logger: $0, checkAll: true) } == ["u1.jpg", "a1.mp3"], "when asked to")
    #expect(fake.file("u1.jpg") == "JPEGDATA")
    // Changed on the Mac without changing size.
    try Data("NEWCOVER".utf8).write(to: dir.appendingPathComponent("sync_files/u1.jpg"))
    #expect(try compared { sync(logger: $0) } == ["u1.jpg"])
    #expect(fake.file("u1.jpg") == "NEWCOVER")
  }

  @Test func anUnfinishedUploadIsCompared() throws {
    fake.silentUploads = Set(2...100)
    #expect(throws: SyncFailure.self) { try sync(ackTimeout: 0.1).run() }
    fake.silentUploads = []
    fake.put("a1.mp3", [UInt8](repeating: 0, count: audio.count)) // right size, wrong content
    #expect(try compared { sync(logger: $0) } == ["a1.mp3"])
    #expect(fake.files["a1.mp3"] == [UInt8](audio))
  }

  /// When the selection may not fit, what's on the speaker is checked first.
  @Test func theSpaceCheckDoesntCheckFilesTwice() throws {
    fake.put("a1.mp3", [UInt8](audio))
    fake.availableSpace = 100_000
    #expect(try asked { try sync().run() } == 2)
    #expect(fake.file("u1.jpg") == "JPEGDATA")
    #expect(try asked { try sync().run() } == 0)
  }

  @Test func whatAnInterruptedSpaceCheckFoundIsRemembered() throws {
    fake.put("u1.jpg", Array("JPEGDATA".utf8))
    fake.availableSpace = 100_000 // a1.mp3 doesn't fit
    #expect(throws: SyncFailure.self) { try sync().run() }
    #expect(uploads == 0)
    fake.availableSpace = 100_000_000
    let asked = Locked<[String]>([])
    try sync(logger: { m in if m.contains("-> search_file") { asked.mutate { $0.append(m) } } }).run()
    #expect(!asked.value.contains { $0.contains("u1.jpg") }, "found by the first sync")
    #expect(fake.files["a1.mp3"] == [UInt8](audio))
  }

  /// A section's official cover is optional: if it can't be downloaded the
  /// generated one goes instead, and the sync carries on.
  @Test func optionalImageFallsBackWhenItCannotBeDownloaded() throws {
    let fallback = dir.appendingPathComponent("generated.jpg")
    try Data("GENERATED".utf8).write(to: fallback)
    var files = backend.plan.objs("fileList")
    files.append(["type": "image", "url": "https://cdn/gone.jpg", "filename": "sec.jpg", "fallbackPath": fallback.path])
    backend.plan["fileList"] = files
    let out = Captured()
    try sync(out: out).run()
    #expect(fake.file("sec.jpg") == "GENERATED")
    #expect(out.text.contains("could not download sec.jpg"))
    #expect(lastReport.str("status") == "SUCCESS")
  }

  @Test func downloadFailureIsReported() {
    backend.failDownloads = true
    let error = #expect(throws: SyncFailure.self) { try sync().run() }
    #expect(error?.code == "202_FAILED_ON_PREPARE_CONTENT_FILES")
    #expect(lastReport.str("status") == "FAIL")
    #expect(lastReport.str("status_code") == "202_FAILED_ON_PREPARE_CONTENT_FILES")
  }

  @Test func playlistFailureIsReported() {
    backend.plan["playlistText"] = nil
    #expect(throws: SyncFailure.self) { try sync().run() }
    #expect(lastReport.str("status_code") == "203_FAILED_ON_PREPARE_CONTENT_PLAYLIST")
  }

  var uploads: Int { fake.commands.filter { $0 == WireProtocol.Cmd.uploadFile }.count }

  @Test func selectionLargerThanTheCardFailsBeforeUploading() {
    fake.totalSize = 200_000
    let error = #expect(throws: SyncFailure.self) { try sync().run() }
    #expect(error?.code == "502_FAILED_ON_SDK_UPLOAD_FILE")
    #expect(error?.message.contains("whole card") == true)
    #expect(uploads == 0)
    #expect(lastReport.str("status") == "FAIL")
  }

  @Test func notEnoughFreeSpaceFailsBeforeUploading() {
    fake.availableSpace = 100_000
    let error = #expect(throws: SyncFailure.self) { try sync().run() }
    #expect(error?.message.contains("not enough space") == true)
    #expect(uploads == 0)
  }

  /// Files already on the speaker don't need room.
  @Test func filesAlreadyThereDontCountAgainstFreeSpace() throws {
    fake.availableSpace = 100_000
    fake.put("a1.mp3", [UInt8](audio))
    try sync().run()
    #expect(lastReport.str("status") == "SUCCESS")
    #expect(fake.file("u1.jpg") == "JPEGDATA")
  }

  /// Every state a sync goes through, repeats aside.
  func progress(of make: (@escaping @Sendable (SyncProgress) -> Void) -> Sync) -> (all: [SyncProgress], error: Error?) {
    let seen = Locked<[SyncProgress]>([])
    let sync = make { p in seen.mutate { $0.append(p) } }
    do { try sync.run() } catch { return (seen.value, error) }
    return (seen.value, nil)
  }

  @Test func progressGoesThroughTheStepsInOrder() throws {
    let all = progress { sync(onProgress: $0) }.all
    var order: [SyncStep] = []
    for step in all.compactMap(\.running?.id) where order.last != step { order.append(step) }
    #expect(order == SyncStep.allCases)
    #expect(all.allSatisfy { p in p.steps.count { $0.status == .running } <= 1 })
    let last = try #require(all.last)
    #expect(last.steps.allSatisfy { $0.status == .done })
    #expect(last[.check].summary == "2 files to send")
  }

  @Test func progressCoversEveryByte() throws {
    let all = progress { sync(onProgress: $0) }.all
    let sent = all.map { $0[.audio] }
    #expect(sent.last?.filesDone == 1 && sent.last?.filesTotal == 1)
    #expect(sent.last?.bytesDone == audio.count && sent.last?.bytesTotal == audio.count)
    #expect(zip(sent, sent.dropFirst()).allSatisfy { $0.bytesDone <= $1.bytesDone }, "progress never goes back")
    #expect(sent.contains { $0.bytesDone > 0 && $0.bytesDone < audio.count }, "reported within a file")
    #expect(all.last?[.artwork].bytesDone == 8)
  }

  @Test func progressNamesTitlesAndArtistsButTheReportDoesnt() throws {
    var files = backend.plan.objs("fileList")
    files[0]["artist"] = "Henri Dès"
    backend.plan["fileList"] = files
    let out = Captured()
    let all = progress { sync(out: out, onProgress: $0) }.all
    #expect(all.contains { $0[.audio].current == "Le loup · Henri Dès" })
    #expect(all.contains { $0[.artwork].current == "Contes" })
    #expect(out.text.contains("Le loup · Henri Dès (a1.mp3) uploaded"))
    #expect(!(lastReport["logs"] as? [String] ?? []).contains { $0.contains("Henri Dès") })
  }

  @Test func progressEstimatesWhatIsLeft() throws {
    let first = progress { sync(onProgress: $0) }.all
    let sending = try #require(first.first { $0[.artwork].status == .running })
    #expect((sending[.audio].secondsLeft ?? 0) > 0, "known before its turn")
    #expect((sending.secondsLeft ?? 0) >= sending[.audio].secondsLeft!)
    #expect(sending[.playlist].expectedSeconds == nil)
    let second = progress { sync(onProgress: $0) }.all
    #expect(second.last?[.playlist].expectedSeconds != nil, "as long as last time")
    #expect(second.last?[.audio].summary == "Nothing new to send")
  }

  @Test func theStepThatFailsIsMarked() throws {
    fake.uploadRefusal = 2 // NOT_ENOUGH_SPACE
    let (all, error) = progress { sync(onProgress: $0) }
    #expect((error as? SyncFailure)?.advice.contains("Uncheck some folders") == true)
    let last = try #require(all.last)
    #expect(last[.check].status == .done)
    #expect(last[.artwork].status == .failed)
    #expect(last[.audio].status == .waiting)
    #expect(last[.finish].status == .done, "still goes back online")
  }

  @Test func aHitchIsShownWhileItLasts() throws {
    fake.silentUploads = [2] // the audio, the first time
    let all = progress { sync(ackTimeout: 0.2, onProgress: $0) }.all
    #expect(all.contains { $0.notice?.contains("Reconnecting") == true && $0[.audio].status == .running })
    #expect(all.last?.notice == nil)
    #expect(all.last?[.audio].status == .done)
  }

  @Test func paceStartsAsExpectedThenFollowsReality() {
    var pace = PaceEstimator(total: 100)
    #expect(pace.secondsLeft == 100)
    for _ in 0..<50 { pace.record(cost: 1, seconds: 2) } // twice as slow
    #expect(abs(pace.secondsLeft - 100) < 3)
  }

  @Test func estimatorStartsFromThePriorAndLearnsBothCosts() {
    var e = TransferEstimator()
    #expect(abs(e.model.fixed - TransferEstimator.priorFixed) < 1e-9)
    // A speaker twice as slow on both counts: 1.5 s/file + 2.4 s/MB.
    for i in 0..<300 {
      let bytes = i.isMultiple(of: 3) ? 10_000_000 : 10_000 // covers and tracks mixed
      e.record(bytes: bytes, seconds: 1.5 + 2.4 * Double(bytes) / 1e6)
    }
    #expect(abs(e.model.fixed - 1.5) < 0.05)
    #expect(abs(e.model.perMB - 2.4) < 0.05)
    // 100 covers and nothing else left: the per-file cost dominates.
    #expect(abs(e.secondsLeft(files: 100, bytes: 1_000_000) - (150 + 2.4)) < 5)
  }

  /// Only covers so far: throughput can't be told apart, so it stays near the prior.
  @Test func estimatorKeepsThePriorThroughputWhileOnlySmallFilesAreDone() {
    var e = TransferEstimator()
    for _ in 0..<200 { e.record(bytes: 8_000, seconds: 0.7) }
    #expect(abs(e.model.perMB - TransferEstimator.priorSecondsPerMB) < 0.1)
    #expect(abs(e.model.fixed - 0.7) < 0.05)
  }

  @Test func abortIsReportedAsUserAbort() throws {
    fake.silentUploads = Set(2...100)
    let token = CancelToken()
    let s = Sync(
      backend: backend, cacheDir: dir, wifi: NoWifi(net),
      speaker: SpeakerOptions(host: "127.0.0.1", port: fake.port, ackTimeout: Speaker.maxTimeout, cancel: token),
      out: Captured(), timing: Self.fast)
    // Aborts once the speaker leaves an upload unanswered. On its own thread,
    // and timed from the abort: a busy machine can take seconds to get there.
    let aborted = Locked<Date?>(nil)
    Thread.detachNewThread { [fake] in
      while fake.commands.count(where: { $0 == WireProtocol.Cmd.uploadFile }) < 2 { Thread.sleep(forTimeInterval: 0.01) }
      aborted.mutate { $0 = Date() }
      token.cancel()
    }
    #expect(throws: CancellationError.self) { try s.run() }
    let seconds = try Date().timeIntervalSince(#require(aborted.value))
    #expect(seconds < Speaker.maxTimeout / 3, "aborting doesn't wait for the speaker's answer")
    #expect(lastReport.str("status_code") == "800_FAILED_ON_USER_ABORT")
  }
}

final class Locked<T: Sendable>: Sendable {
  private let state: OSAllocatedUnfairLock<T>
  init(_ v: T) { state = OSAllocatedUnfairLock(initialState: v) }
  var value: T { state.withLock { $0 } }
  func mutate(_ f: @Sendable (inout T) -> Void) { state.withLock { f(&$0) } }
}
