import AudioToolbox
import Foundation

/// What goes on the iPod: the library's folders (except the ones left out
/// for this iPod). A folder becomes an album and a playlist; tracks get
/// their artist, or the folder's section. The album is filed under one
/// album artist (the tracks' common artist, else "Various Artists") so the
/// iPod doesn't split it by performer.
public struct IPodContent {
  public struct Item: Equatable {
    public let uuid: String
    public let title: String
    public let album: String
    public let artist: String
    public var albumArtist = ""
    public let trackNumber: Int
    public let trackCount: Int
    public let source: URL
    /// The track's cover, else its folder's.
    public var cover: URL?
  }

  public struct Folder: Equatable {
    public let uuid: String
    public let name: String
    public let items: [String] // uuids
  }

  public var items: [Item] = []
  public var folders: [Folder] = []
  /// Tracks whose audio file is missing from the library folder.
  public var missing: [String] = []

  public static let genre = "Merlin"
  public static let variousArtists = "Various Artists"

  public init() {}

  public static func target(_ device: IPodDevice) -> String { target(syncID: device.syncID) }
  public static func target(syncID: String) -> String { "ipod:\(syncID)" }

  /// converted: where MP3 copies of non-MP3 files are cached (nil: such
  /// files are left out).
  /// onConverted: see DeviceAudio.
  public static func build(library: MediaLibrary, target: String, converted: URL? = nil, cancel: CancelToken? = nil,
                           onConverted: (@Sendable (Int, Int, String) -> Void)? = nil,
                           say: @escaping (String) -> Void = { _ in }) throws -> IPodContent {
    var content = IPodContent()
    let synced = library.syncedFolders(target)
    var sendable = DeviceAudio.Result()
    if let converted {
      let audio = DeviceAudio(library: library, cacheDir: converted)
      sendable = try audio.files(for: synced.flatMap(\.1), device: .ipod, cancel: cancel, onConverted: onConverted, say: say)
      audio.prune(keeping: Set(library.allTracks().map(\.id)))
    } else {
      for t in synced.flatMap(\.1) where t.isMP3 { sendable.files[t.id] = library.url(t.audio) }
    }
    var names: [String: Int] = [:]
    for (folder, _) in synced { names[SpeakerPlaylist.normalized(folder.title), default: 0] += 1 }

    for (folder, tracks) in synced {
      let folderCover = folder.cover.map(library.url).flatMap(nonEmpty)
      let artists = Set(tracks.map { $0.artist ?? folder.section })
      let albumArtist = artists.count == 1 ? artists.first! : variousArtists
      var uuids: [String] = []
      for (i, t) in tracks.enumerated() {
        guard let src = sendable.files[t.id].flatMap(nonEmpty) else {
          content.missing.append(t.title)
          continue
        }
        var item = Item(uuid: t.id, title: t.title, album: folder.title, artist: t.artist ?? folder.section,
                        trackNumber: i + 1, trackCount: tracks.count, source: src)
        item.albumArtist = albumArtist
        item.cover = t.cover.map(library.url).flatMap(nonEmpty) ?? folderCover
        content.items.append(item)
        uuids.append(t.id)
      }
      guard !uuids.isEmpty else { continue }
      // Two folders with the same name: say which section each is in.
      let name = names[SpeakerPlaylist.normalized(folder.title), default: 0] > 1 ? "\(folder.title) (\(folder.section))" : folder.title
      content.folders.append(Folder(uuid: folder.id, name: name, items: uuids))
    }
    return content
  }

  private static func nonEmpty(_ url: URL) -> URL? {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
    return size > 0 ? url : nil
  }
}

/// Duration, bitrate and sample rate of an audio file, with Core Audio
/// (what libgpod's callers read from the tags).
public struct AudioFacts: Equatable {
  public let durationMS: Int
  public let bitrate: Int // kbit/s
  public let sampleRate: Int

  private static let bitsPerKilobit = 1000

  public static func read(_ url: URL) throws -> AudioFacts {
    var file: AudioFileID?
    guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else {
      throw MerlinError("\(url.lastPathComponent) is not a readable audio file")
    }
    defer { AudioFileClose(file) }
    var duration: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    AudioFileGetProperty(file, kAudioFilePropertyEstimatedDuration, &size, &duration)
    var bitrate: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    AudioFileGetProperty(file, kAudioFilePropertyBitRate, &size, &bitrate)
    var format = AudioStreamBasicDescription()
    size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &format)
    return AudioFacts(durationMS: Int((duration * Double(Units.millisecondsPerSecond)).rounded()), bitrate: Int(bitrate) / bitsPerKilobit, sampleRate: Int(format.mSampleRate))
  }
}

/// Copies Merlin content to an iPod and updates its database: Merlin's
/// tracks and playlists are replaced, everything else is kept. What Merlin
/// put on the iPod is remembered in iPod_Control/iTunes/Merlin.json.
public final class IPodTransfer: @unchecked Sendable {
  public struct Summary: Equatable {
    public var copied = 0
    public var kept = 0
    public var removed = 0
    public var playlists = 0
    public var covers = 0
  }

  let device: IPodDevice
  private let out: SyncOutput
  let cancel: CancelToken?
  let fm = FileManager.default

  private var progress = IPodProgress()
  /// Called from the transfer's thread as things move on (often: once per
  /// chunk copied).
  private let onProgress: ((IPodProgress) -> Void)?

  public init(device: IPodDevice, out: SyncOutput, cancel: CancelToken? = nil, onProgress: ((IPodProgress) -> Void)? = nil) {
    self.device = device
    self.onProgress = onProgress
    self.out = out
    self.cancel = cancel
  }

  var manifestURL: URL { device.itunesDir.appendingPathComponent("Merlin.json") }

  // MARK: Progress

  private func update(_ change: (inout IPodProgress) -> Void) {
    change(&progress)
    onProgress?(progress)
  }

  /// Marks the step under way when the job fails.
  private func tracked<T>(_ job: () throws -> T) throws -> T {
    do {
      return try job()
    } catch {
      update { $0.stop(error is CancellationError ? .stopped : .failed) }
      throw error
    }
  }

  // MARK: Manifest

  struct Manifest {
    struct Track { var dbid: UInt64; var path: String; var sourceSize: Int }
    var tracks: [String: Track] = [:]
    var playlists: [String: UInt64] = [:] // folder uuid -> playlist id
    var artworkFiles: [String] = []       // Merlin's .ithmb files

    init() {}

    init(_ json: JSONObject) {
      for (uuid, value) in json.obj("tracks") ?? [:] {
        guard let t = value as? JSONObject, let dbid = t.str("dbid").flatMap({ UInt64($0, radix: Units.hexRadix) }), let path = t.str("path") else { continue }
        tracks[uuid] = Track(dbid: dbid, path: path, sourceSize: t.int("source_size"))
      }
      for (uuid, value) in json.obj("playlists") ?? [:] {
        if let id = (value as? String).flatMap({ UInt64($0, radix: Units.hexRadix) }) { playlists[uuid] = id }
      }
      artworkFiles = (json["artwork_files"] as? [String]) ?? []
    }

    var json: JSONObject {
      ["version": 1,
       "tracks": tracks.mapValues { ["dbid": String($0.dbid, radix: Units.hexRadix), "path": $0.path, "source_size": $0.sourceSize] as JSONObject },
       "playlists": playlists.mapValues { String($0, radix: Units.hexRadix) },
       "artwork_files": artworkFiles]
    }
  }

  func loadManifest() -> Manifest {
    guard let data = try? Data(contentsOf: manifestURL), let json = try? JSON.parse(data) as? JSONObject else { return Manifest() }
    return Manifest(json)
  }

  // MARK: Database

  /// Reads the database, or makes an empty one for an iPod never used with
  /// iTunes (libgpod's itdb_init_ipod).
  public func loadDatabase() throws -> ITunesDB {
    if let data = try? Data(contentsOf: device.databaseURL) {
      do {
        return try ITunesDB(data: data)
      } catch {
        throw MerlinError("can't read this iPod's music database: \(error)")
      }
    }
    say("No music database on this iPod yet; creating one.")
    try fm.createDirectory(at: device.itunesDir, withIntermediateDirectories: true)
    return ITunesDB(name: device.volumeName)
  }

  private static let folderNameLength = 3
  /// How many folders a new iPod gets.
  private static let folderCount = 20

  /// The F00...Fnn folders music goes into.
  func musicFolders() throws -> [String] {
    try fm.createDirectory(at: device.musicDir, withIntermediateDirectories: true)
    var dirs = ((try? fm.contentsOfDirectory(atPath: device.musicDir.path)) ?? [])
      .filter { $0.count == Self.folderNameLength && $0.uppercased().hasPrefix("F") && Int($0.dropFirst()) != nil }.sorted()
    if dirs.isEmpty {
      dirs = (0..<Self.folderCount).map { String(format: "F%02d", $0) }
      for d in dirs { try fm.createDirectory(at: device.musicDir.appendingPathComponent(d), withIntermediateDirectories: true) }
    }
    return dirs
  }

  func fileURL(_ ipodPath: String) -> URL {
    device.mountPoint.appendingPathComponent(ipodPath.split(separator: ":").joined(separator: "/"))
  }

  // MARK: Transfer

  /// How many missing tracks the log names.
  private static let namesListed = 5
  /// What copying is expected to take at first; the actual pace takes over
  /// within seconds.
  private static let fileSeconds = 0.2
  private static let coverSeconds = 0.03
  private static let bytesPerSecond = 8_000_000.0

  private static func copyCost(_ item: IPodContent.Item) -> Double { fileSeconds + Double(size(item.source)) / bytesPerSecond }

  /// Copies the library's folders chosen for this iPod.
  /// converted: where MP3 copies of non-MP3 files are cached.
  @discardableResult
  public func run(library: MediaLibrary, converted: URL) throws -> Summary {
    try tracked {
      progress = IPodProgress()
      update { $0.begin(.prepare) }
      let started = monotonic()
      let content = try IPodContent.build(library: library, target: IPodContent.target(device), converted: converted, cancel: cancel,
                                          onConverted: { [self] done, total, title in
        update {
          $0[.prepare].filesDone = done
          $0[.prepare].filesTotal = total
          $0[.prepare].current = title.isEmpty ? nil : title
          $0[.prepare].secondsLeft = done > 0 ? (monotonic() - started) / Double(done) * Double(total - done) : nil
        }
      }, say: { [self] in say($0) })
      say("\(content.items.count) track(s) in \(content.folders.count) folder(s) from your library")
      let tracks = counted(content.items.count, "track"), missing = content.missing
      if !missing.isEmpty {
        say("warning: \(missing.count) track(s) can't be converted or have no file, skipped: "
          + missing.prefix(Self.namesListed).joined(separator: ", ") + (missing.count > Self.namesListed ? "…" : ""))
      }
      update {
        $0.complete(.prepare, missing.isEmpty ? tracks : "\(tracks) · \(missing.count) left out: couldn't be converted or found",
                    warning: !missing.isEmpty)
      }
      return try run(content)
    }
  }

  @discardableResult
  public func run(_ content: IPodContent) throws -> Summary { try tracked { try transfer(content) } }

  private func transfer(_ content: IPodContent) throws -> Summary {
    update {
      $0.begin(.check)
      $0[.check].filesTotal = content.items.count
    }
    let db = try loadDatabase()
    if let problem = device.problem(existing: db) { throw MerlinError(problem) }
    var manifest = loadManifest()
    var summary = Summary()

    // The iPod's own records refer to tracks by position: fold them in now,
    // before positions change (libgpod does the same when reading).
    let onTheGo = try readDeviceRecords(db)

    let folders = try musicFolders()
    let inDB = Set(db.dbids)
    var tracks: [ITunesTrack] = []
    var toCopy: [(IPodContent.Item, String)] = []
    var obsolete: [String] = [] // ipod paths to delete once the database is written
    var newManifest = Manifest()
    var covers: [(dbid: UInt64, album: String, url: URL)] = []

    var skipped = 0
    for (i, item) in content.items.enumerated() {
      try cancel.check()
      update { $0[.check].filesDone = i }
      let size = Self.size(item.source)
      let previous = manifest.tracks[item.uuid]
      var path: String
      if let p = previous, inDB.contains(p.dbid), p.sourceSize == size, Self.size(fileURL(p.path)) == size {
        path = p.path
        summary.kept += 1
      } else {
        path = try newPath(folders)
        if let p = previous { obsolete.append(p.path) }
        toCopy.append((item, path))
      }
      let facts: AudioFacts
      do {
        facts = try AudioFacts.read(item.source)
      } catch {
        say("  skipped \(item.title): \(error.userMessage)")
        toCopy.removeAll { $0.0.uuid == item.uuid }
        skipped += 1
        continue
      }
      let dbid = previous?.dbid ?? ITunesDB.randomID()
      tracks.append(ITunesTrack(title: item.title, album: item.album, artist: item.artist,
                                albumArtist: item.albumArtist, genre: IPodContent.genre,
                                trackNumber: item.trackNumber, trackCount: item.trackCount, size: size,
                                durationMS: facts.durationMS, bitrate: facts.bitrate, sampleRate: facts.sampleRate,
                                ipodPath: path, dbid: dbid))
      newManifest.tracks[item.uuid] = Manifest.Track(dbid: dbid, path: path, sourceSize: size)
      if let cover = item.cover { covers.append((dbid, item.album, cover)) }
    }
    for (uuid, t) in manifest.tracks where newManifest.tracks[uuid] == nil {
      obsolete.append(t.path)
      summary.removed += 1
    }

    let needed = toCopy.reduce(Int64(0)) { $0 + Int64(Self.size($1.0.source)) }
    let freed = obsolete.reduce(Int64(0)) { $0 + Int64(Self.size(fileURL($1))) }
    let margin: Int64 = 20 << 20
    if needed - freed + margin > device.freeSpace {
      throw MerlinError("not enough space on the iPod: \(Self.megabytes(needed)) needed, \(Self.megabytes(device.freeSpace)) free")
    }

    showPlan(toCopy, bytes: Int(needed), skipped: skipped, covers: covers.count)

    // Copy, and undo the copies if anything fails before the database is written.
    var copied: [URL] = []
    do {
      try copyFiles(toCopy, copied: &copied)
      summary.copied = toCopy.count

      var playlists: [ITunesPlaylist] = []
      let wanted = Set(tracks.map(\.dbid))
      for f in content.folders {
        let ids = f.items.compactMap { newManifest.tracks[$0]?.dbid }.filter(wanted.contains)
        guard !ids.isEmpty else { continue }
        let id = manifest.playlists[f.uuid] ?? ITunesDB.randomID()
        newManifest.playlists[f.uuid] = id
        playlists.append(ITunesPlaylist(name: f.name, id: id, trackDBIDs: ids))
      }
      summary.playlists = playlists.count
      for (i, ids) in onTheGo.enumerated() {
        playlists.append(ITunesPlaylist(name: "On-The-Go \(i + 1)", id: ITunesDB.randomID(), trackDBIDs: ids))
      }

      let merlinDBIDs = Set(manifest.tracks.values.map(\.dbid))
      db.replace(tracks: tracks, removing: merlinDBIDs, playlists: playlists,
                 removingPlaylists: Set(manifest.playlists.values))

      // Covers: thumbnails and ArtworkDB first, then the iTunesDB.
      newManifest.artworkFiles = manifest.artworkFiles
      let art = try makeCovers(db, covers, merlin: merlinDBIDs.union(tracks.map(\.dbid)), oldFiles: manifest.artworkFiles)
      update { $0.begin(.database) }
      let backup = try art.flatMap(commitArtwork)
      do {
        try write(db)
      } catch {
        if let art { rollbackArtwork(art, backup: backup) }
        throw error
      }
      if let art {
        finishArtwork(art)
        newManifest.artworkFiles = art.fileNames
        summary.covers = art.images
      }
    } catch {
      for url in copied { try? fm.removeItem(at: url) }
      throw error
    }

    update {
      $0.complete(.database, "\(counted(db.trackCount, "track")) on the iPod")
      $0.begin(.cleanup)
    }
    manifest = newManifest
    try JSON.data(manifest.json, pretty: true).write(to: manifestURL, options: .atomic)
    clearDeviceRecords()
    for path in Set(obsolete) where !manifest.tracks.values.contains(where: { $0.path == path }) {
      try? fm.removeItem(at: fileURL(path))
    }
    Darwin.sync()
    update { $0.complete(.cleanup) }
    return summary
  }

  private static func pace(_ toCopy: [(IPodContent.Item, String)]) -> PaceEstimator {
    PaceEstimator(total: toCopy.reduce(0) { $0 + copyCost($1.0) })
  }

  /// What the check found, and what the next steps will do.
  private func showPlan(_ toCopy: [(IPodContent.Item, String)], bytes: Int, skipped: Int, covers: Int) {
    let toSend = toCopy.isEmpty ? "Everything is already there" : "\(counted(toCopy.count, "track")) to copy"
    update {
      $0.complete(.check, skipped > 0 ? "\(toSend) · \(skipped) left out: unreadable" : toSend, warning: skipped > 0)
      $0[.audio].filesTotal = toCopy.count
      $0[.audio].bytesTotal = bytes
      $0[.audio].secondsLeft = Self.pace(toCopy).secondsLeft
      $0[.artwork].filesTotal = covers
      if !device.coverFormats.isEmpty { $0[.artwork].secondsLeft = Double(covers) * coverCost }
      $0[.audio].status = .running // not begin(): the totals are known
    }
  }

  private func copyFiles(_ toCopy: [(IPodContent.Item, String)], copied: inout [URL]) throws {
    var pace = Self.pace(toCopy)
    for (i, (item, path)) in toCopy.enumerated() {
      try cancel.check()
      let dest = fileURL(path)
      copied.append(dest)
      let label = trackLabel(item.title, item.artist), size = Self.size(item.source)
      let cost = Self.copyCost(item), started = monotonic(), before = progress[.audio].bytesDone
      update { $0[.audio].current = label }
      try copy(item.source, to: dest, label: "  [\(i + 1)/\(toCopy.count)] \(label)") { done in
        update {
          $0[.audio].bytesDone = before + done
          $0[.audio].secondsLeft = pace.secondsLeft(doing: cost * Double(done) / Double(max(size, 1)))
        }
      }
      pace.record(cost: cost, seconds: monotonic() - started)
      update {
        $0[.audio].filesDone = i + 1
        $0[.audio].bytesDone = before + size
        $0[.audio].secondsLeft = pace.secondsLeft
      }
    }
    update { $0.complete(.audio, toCopy.isEmpty ? "Nothing new to copy" : "\(counted(toCopy.count, "track")) copied") }
  }

  private var coverCost: Double {
    Self.coverSeconds + Double(device.coverFormats.reduce(0) { $0 + $1.byteSize }) / Self.bytesPerSecond
  }

  /// The covers are a bonus: without them, the copy goes on.
  private func makeCovers(_ db: ITunesDB, _ covers: [(dbid: UInt64, album: String, url: URL)], merlin: Set<UInt64>,
                          oldFiles: [String]) throws -> IPodArtworkUpdate? {
    update { $0[.artwork].status = .running }
    if !covers.isEmpty { say("Preparing covers…") }
    var pace = PaceEstimator(total: Double(covers.count) * coverCost)
    var started = monotonic()
    do {
      let art = try prepareArtwork(db, covers: covers, merlin: merlin, oldFiles: oldFiles) { i in
        if i > 0 { pace.record(cost: coverCost, seconds: monotonic() - started) }
        started = monotonic()
        update {
          $0[.artwork].filesDone = i
          $0[.artwork].current = covers[i].album
          $0[.artwork].secondsLeft = pace.secondsLeft
        }
      }
      if covers.isEmpty || art?.images == 0 {
        update { $0.complete(.artwork, "No covers to add") }
      } else if let art {
        update { $0.complete(.artwork, "\(counted(art.images, "cover")) ready") }
      } else {
        let unsupported = device.coverFormats.isEmpty
        update { $0.complete(.artwork, unsupported ? "This iPod doesn't show covers" : "Covers left out", warning: !unsupported) }
      }
      return art
    } catch let e as CancellationError {
      throw e
    } catch {
      say("warning: covers left out (\(error.userMessage))")
      update { $0.complete(.artwork, "Covers left out", warning: true) }
      return nil
    }
  }

  /// Takes everything Merlin put on the iPod off it.
  @discardableResult
  public func removeAll() throws -> Int { try tracked(removeEverything) }

  private func removeEverything() throws -> Int {
    progress = IPodProgress(IPodStep.removing)
    update { $0.begin(.database) }
    let db = try loadDatabase()
    if let problem = device.problem(existing: db) { throw MerlinError(problem) }
    let manifest = loadManifest()
    let onTheGo = try readDeviceRecords(db)
    let removed = Set(manifest.tracks.values.map(\.dbid))
    let otg = onTheGo.enumerated().map { ITunesPlaylist(name: "On-The-Go \($0 + 1)", id: ITunesDB.randomID(), trackDBIDs: $1) }
    db.replace(tracks: [], removing: removed, playlists: otg, removingPlaylists: Set(manifest.playlists.values))
    let art = try? prepareArtwork(db, covers: [], merlin: removed, oldFiles: manifest.artworkFiles)
    let backup = try art.flatMap(commitArtwork)
    do {
      try write(db)
    } catch {
      if let art { rollbackArtwork(art, backup: backup) }
      throw error
    }
    update {
      $0.complete(.database, "\(counted(db.trackCount, "track")) left on the iPod")
      $0.begin(.cleanup)
      $0[.cleanup].filesTotal = manifest.tracks.count
    }
    if let art { finishArtwork(art) }
    try? fm.removeItem(at: manifestURL)
    clearDeviceRecords()
    for t in manifest.tracks.values {
      try? fm.removeItem(at: fileURL(t.path))
      update { $0[.cleanup].filesDone += 1 }
    }
    Darwin.sync()
    update { $0.complete(.cleanup, "\(counted(manifest.tracks.count, "Merlin track")) removed") }
    return manifest.tracks.count
  }

  /// What Merlin put on the iPod last time, if anything.
  public func merlinTrackCount() -> Int { loadManifest().tracks.count }

  /// Applies "Play Counts" and returns the On-The-Go playlists (as dbids).
  func readDeviceRecords(_ db: ITunesDB) throws -> [[UInt64]] {
    let playCounts = device.itunesDir.appendingPathComponent("Play Counts")
    if let data = try? Data(contentsOf: playCounts), !data.isEmpty {
      do { try db.applyPlayCounts(data) } catch { say("  note: ignored the iPod's play counts (\(error))") }
    }
    var lists: [[UInt64]] = []
    for url in onTheGoFiles() {
      guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
      if let ids = try? db.onTheGoTracks(data), !ids.isEmpty { lists.append(ids) }
    }
    return lists
  }

  private static let maxOnTheGoPlaylists = 20

  private func onTheGoFiles() -> [URL] {
    var urls = [device.itunesDir.appendingPathComponent("OTGPlaylistInfo")]
    for i in 1...Self.maxOnTheGoPlaylists { urls.append(device.itunesDir.appendingPathComponent("OTGPlaylistInfo_\(i)")) }
    return urls.filter { fm.fileExists(atPath: $0.path) }
  }

  /// libgpod's itdb_rename_files: play counts are now in the database.
  private func clearDeviceRecords() {
    let playCounts = device.itunesDir.appendingPathComponent("Play Counts")
    if fm.fileExists(atPath: playCounts.path) {
      let bak = device.itunesDir.appendingPathComponent("Play Counts.bak")
      try? fm.removeItem(at: bak)
      try? fm.moveItem(at: playCounts, to: bak)
    }
    for url in onTheGoFiles() { try? fm.removeItem(at: url) }
  }

  /// Serializes, signs if needed, checks the result reads back, keeps a
  /// backup and replaces the database atomically.
  private func write(_ db: ITunesDB) throws {
    var data = db.data()
    if device.checksum(existing: db) == .hash58 {
      guard let fw = device.firewireID else { throw MerlinError("can't sign the database: unknown FireWire ID") }
      try ITunesDB.writeHash58(&data, firewireID: fw)
    }
    let check = try ITunesDB(data: data)
    guard check.trackCount == db.trackCount else { throw MerlinError("the new database doesn't read back correctly; nothing was changed") }

    let url = device.databaseURL
    if fm.fileExists(atPath: url.path) {
      let original = device.itunesDir.appendingPathComponent("iTunesDB.before-merlin")
      if !fm.fileExists(atPath: original.path) { try fm.copyItem(at: url, to: original) }
      let previous = device.itunesDir.appendingPathComponent("iTunesDB.merlin-previous")
      try? fm.removeItem(at: previous)
      try fm.copyItem(at: url, to: previous)
    }
    let tmp = device.itunesDir.appendingPathComponent("iTunesDB.merlin-new")
    try data.write(to: tmp)
    let fd = open(tmp.path, O_RDONLY)
    if fd >= 0 { fsync(fd); close(fd) }
    if fm.fileExists(atPath: url.path) {
      _ = try fm.replaceItemAt(url, withItemAt: tmp)
    } else {
      try fm.moveItem(at: tmp, to: url)
    }
    say("Music database updated (\(db.trackCount) tracks on the iPod).")
  }

  private static let randomLetters = 5
  private static let maxNameAttempts = 1000

  /// A new file name, iTunes-style: Music/Fxx/ABCD.mp3.
  private func newPath(_ folders: [String]) throws -> String {
    let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    for _ in 0..<Self.maxNameAttempts {
      let dir = folders.randomElement()!
      let name = "MRL" + String((0..<Self.randomLetters).map { _ in letters.randomElement()! }) + ".mp3"
      let path = ":iPod_Control:Music:\(dir):\(name)"
      if !fm.fileExists(atPath: fileURL(path).path) { return path }
    }
    throw MerlinError("could not find a free file name on the iPod")
  }

  private func copy(_ src: URL, to dest: URL, label: String, onBytes: (Int) -> Void) throws {
    let input = try FileHandle(forReadingFrom: src)
    defer { try? input.close() }
    fm.createFile(atPath: dest.path, contents: nil)
    let output = try FileHandle(forWritingTo: dest)
    defer { try? output.close() }
    let total = max(Self.size(src), 1)
    var done = 0
    while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
      try cancel.check()
      try output.write(contentsOf: chunk)
      done += chunk.count
      onBytes(done)
      out.print("\r\(label) \(done * 100 / total)%")
    }
    try output.synchronize()
    out.print("\r\(label) copied\n")
  }

  func say(_ s: String) { out.print(s + "\n") }

  static func size(_ url: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
  }

  static func megabytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
}
