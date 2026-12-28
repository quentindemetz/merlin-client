import Foundation

/// What an iPod held the last time it was connected, kept on the Mac so it
/// can be browsed without plugging the iPod in.
public struct IPodSnapshot: Codable, Equatable, Identifiable, Sendable {
  public struct Track: Codable, Equatable, Identifiable, Sendable {
    /// Position in the iPod's track list.
    public let id: Int
    public var title: String
    public var artist: String?
    public var album: String?
    public var albumArtist: String?
    public var trackNumber: Int
    public var discNumber: Int
    public var durationMS: Int
    public var size: Int
    public var plays: Int
    /// The library track it was copied from, if Merlin put it there.
    public var libraryID: String?
  }

  public struct Playlist: Codable, Equatable, Sendable {
    public var name: String
    /// Track ids (positions), in playing order.
    public var tracks: [Int]
  }

  public struct Album: Equatable, Sendable {
    public let name: String
    public let artist: String?
    public let tracks: [Track]
  }

  /// The iPod's syncID.
  public let id: String
  public var name: String
  public var modelName: String
  public var date: Date
  public var freeSpace: Int64
  public var totalSpace: Int64
  public var tracks: [Track]
  public var playlists: [Playlist]

  /// Reads a mounted iPod, without changing anything on it.
  public static func read(_ device: IPodDevice, date: Date = Date()) throws -> IPodSnapshot {
    let fm = FileManager.default
    let transfer = IPodTransfer(device: device, out: SilentOutput())
    let hasDatabase = fm.fileExists(atPath: device.databaseURL.path)
    let db = hasDatabase ? try ITunesDB(data: Data(contentsOf: device.databaseURL)) : ITunesDB(name: device.volumeName)
    let onTheGo = try transfer.readDeviceRecords(db)
    let sources = Dictionary(transfer.loadManifest().tracks.map { ($1.dbid, $0) }, uniquingKeysWith: { a, _ in a })

    let atoms = db.trackList?.children ?? []
    let tracks = atoms.enumerated().map { i, t in
      Track(id: i, title: t.text(MHOD.title) ?? "(untitled)", artist: t.text(MHOD.artist), album: t.text(MHOD.album),
            albumArtist: t.text(MHOD.albumArtist), trackNumber: Int(t.trackNumber), discNumber: Int(t.discNumber),
            durationMS: Int(t.u32(MHIT.duration)), size: Int(t.u32(MHIT.size)), plays: Int(t.playCount), libraryID: sources[t.dbid])
    }
    let byTrackID = Dictionary(atoms.enumerated().map { ($1.trackID, $0) }, uniquingKeysWith: { a, _ in a })
    let byDBID = Dictionary(atoms.enumerated().map { ($1.dbid, $0) }, uniquingKeysWith: { a, _ in a })
    var playlists = (db.section(MHSD.playlists)?.children.first?.children ?? []).filter { !$0.isMaster }.map { p in
      Playlist(name: p.text(MHOD.title) ?? "(untitled)",
               tracks: p.children.filter { $0.tag == "mhip" }.compactMap { byTrackID[$0.itemTrackID] })
    }
    for (i, ids) in onTheGo.enumerated() {
      playlists.append(Playlist(name: "On-The-Go \(i + 1)", tracks: ids.compactMap { byDBID[$0] }))
    }
    let snapshot = IPodSnapshot(id: device.syncID, name: device.volumeName, modelName: device.modelName, date: date,
                                freeSpace: device.freeSpace, totalSpace: device.totalSpace, tracks: tracks, playlists: playlists)
    // Unplugged meanwhile: missing files would pass for an empty iPod.
    guard fm.fileExists(atPath: (hasDatabase ? device.databaseURL : device.control).path) else {
      throw MerlinError("\(device.volumeName) was disconnected")
    }
    return snapshot
  }

  /// What the next copy would change, going by the folders checked for this
  /// iPod in the library.
  public struct Changes: Equatable, Sendable {
    public var added: [String] = [] // library track ids
    public var removed: [String] = []
    /// Size of all the checked tracks, and the space Merlin can use on the
    /// iPod (what's free, and what its own tracks take).
    public var size: Int64 = 0
    public var room: Int64 = 0
    public var isEmpty: Bool { added.isEmpty && removed.isEmpty }
  }

  public func changes(library: MediaLibrary) -> Changes {
    let wanted = library.syncedFolders(IPodContent.target(syncID: id)).flatMap(\.1)
    let here = tracks.filter { $0.libraryID != nil }
    let hereIDs = Set(here.compactMap(\.libraryID)), wantedIDs = Set(wanted.map(\.id))
    return Changes(added: wanted.map(\.id).filter { !hereIDs.contains($0) },
                   removed: here.compactMap(\.libraryID).filter { !wantedIDs.contains($0) },
                   size: wanted.reduce(0) { $0 + Int64($1.size) },
                   room: freeSpace + here.reduce(0) { $0 + Int64($1.size) })
  }

  /// Albums by name, their tracks in disc and track order. Tracks without
  /// an album come last, under an empty name.
  public var albums: [Album] {
    struct Key: Hashable { let album: String, artist: String }
    return Dictionary(grouping: tracks) { Key(album: $0.album ?? "", artist: $0.album == nil ? "" : $0.albumArtist ?? "") }
      .map { key, tracks in
        let artists = Set(tracks.map(\.artist))
        let artist = !key.artist.isEmpty ? key.artist : artists.count == 1 ? tracks.first?.artist : nil
        return Album(name: key.album, artist: artist, tracks: tracks.sorted {
          ($0.discNumber, $0.trackNumber, $0.id) < ($1.discNumber, $1.trackNumber, $1.id)
        })
      }
      .sorted { a, b in
        if a.name.isEmpty != b.name.isEmpty { return b.name.isEmpty }
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.tracks[0].id < b.tracks[0].id : order == .orderedAscending
      }
  }
}

/// The snapshots on disk, one JSON file per iPod.
public struct IPodSnapshotStore: Sendable {
  public let dir: URL
  public init(dir: URL) { self.dir = dir }

  /// Most recently seen first. Unreadable files are ignored.
  public func load() -> [IPodSnapshot] {
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "json" }
      .compactMap { try? JSONDecoder().decode(IPodSnapshot.self, from: Data(contentsOf: $0)) }
      .sorted { $0.date > $1.date }
  }

  public func save(_ snapshot: IPodSnapshot) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // The id can be a volume name: keep it a single, valid file name.
    let name = snapshot.id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "ipod"
    try JSONEncoder().encode(snapshot).write(to: dir.appendingPathComponent(name + ".json"), options: .atomic)
  }
}

private final class SilentOutput: SyncOutput {
  func print(_ s: String) {}
}

private extension Atom {
  /// A string field, nil when empty.
  func text(_ type: UInt32) -> String? { string(type).flatMap { $0.isEmpty ? nil : $0 } }
}
