import CryptoKit
import Foundation

// The iPod's music database (iPod_Control/iTunes/iTunesDB), ported from
// libgpod (itdb_itunesdb.c, itdb_hash58.c) — the library Amarok uses for
// iPods. Unlike libgpod, which rebuilds every record from its own model,
// records we don't need to change (the owner's tracks, playlists, smart
// playlists...) are kept: only Merlin's tracks and playlists, the master
// playlist and its indexes and the album/artist lists are regenerated. That
// way nothing iTunes wrote and we don't understand is lost. What libgpod
// recomputes on every write we recompute too: track ids (from 52, in
// track-list order, with every playlist remapped), album/artist/composer
// ids, the database version, and short track headers padded to its layout.
//
// Layout: little-endian chunks "mhXX" with a header length at +4 and either
// a total length (records) or a child count (lists: mhlt, mhlp, mhla, mhli)
// at +8.
//
//   mhbd                      database
//     mhsd type 1 > mhlt      tracks:     mhit > mhod (title, path, ...)
//     mhsd type 3 > mhlp      playlists (podcast-grouped copy)
//     mhsd type 2 > mhlp      playlists:  mhyp > mhod..., mhip > mhod 100
//     mhsd type 4 > mhla      albums:     mhia > mhod 200/201
//     mhsd type 8 > mhli      artists:    mhii > mhod 300
//     mhsd 5, 6, 10, ...      kept as is

public struct ITunesDBError: Error, CustomStringConvertible {
  public let description: String
  init(_ d: String) { description = d }
}

/// One chunk, its raw header and either parsed children or raw bytes.
final class Atom {
  var tag: String
  var header: [UInt8]
  var children: [Atom]
  /// Bytes after the header (and after the children) that aren't parsed.
  var payload: [UInt8]

  init(tag: String, header: [UInt8], children: [Atom] = [], payload: [UInt8] = []) {
    self.tag = tag
    self.header = header
    self.children = children
    self.payload = payload
  }

  /// Lists (a child count at +8, no length), in the iTunesDB and the ArtworkDB.
  static let lists: Set<String> = ["mhlt", "mhlp", "mhla", "mhli", "mhlf"]
  var isList: Bool { Self.lists.contains(tag) }

  func u8(_ o: Int) -> UInt8 { o < header.count ? header[o] : 0 }
  func u16(_ o: Int) -> UInt16 { o + 2 <= header.count ? Bytes.u16(header, o) : 0 }
  func u32(_ o: Int) -> UInt32 { o + MemoryLayout<UInt32>.size <= header.count ? Bytes.u32(header, o) : 0 }
  func u64(_ o: Int) -> UInt64 { o + MemoryLayout<UInt64>.size <= header.count ? Bytes.u64(header, o) : 0 }
  func set8(_ o: Int, _ v: UInt8) { if o < header.count { header[o] = v } }
  func set16(_ o: Int, _ v: UInt16) { if o + 2 <= header.count { Bytes.put16(&header, o, v) } }
  func set32(_ o: Int, _ v: UInt32) { if o + MemoryLayout<UInt32>.size <= header.count { Bytes.put32(&header, o, v) } }
  func set64(_ o: Int, _ v: UInt64) { if o + MemoryLayout<UInt64>.size <= header.count { Bytes.put64(&header, o, v) } }

  /// mhsd type / mhod type.
  var type: UInt32 { u32(Chunk.type) }

  func serialize(into out: inout [UInt8]) {
    let start = out.count
    out += header
    for c in children { c.serialize(into: &out) }
    out += payload
    Bytes.put32(&out, start + Chunk.length, UInt32(isList ? children.count : out.count - start))
  }

  var bytes: [UInt8] {
    var out: [UInt8] = []
    serialize(into: &out)
    return out
  }
}

// MARK: - Parsing

enum AtomParser {
  static func parse(_ data: [UInt8], root: String = "mhbd") throws -> Atom {
    guard data.count >= Chunk.minimumHeader, tag(data, 0) == root else {
      if root != "mhbd" { throw ITunesDBError("not an ArtworkDB (missing \(root) header)") }
      throw ITunesDBError(data.starts(with: Array("dbhm".utf8))
        ? "this iPod's database is big-endian (not an iPod Merlin supports)"
        : "not an iTunesDB (missing mhbd header)")
    }
    let (root, _) = try atom(data, at: 0, limit: data.count)
    return root
  }

  static func tag(_ d: [UInt8], _ o: Int) -> String {
    String(decoding: d[o..<o + Chunk.headerLength], as: UTF8.self)
  }

  private static func atom(_ d: [UInt8], at o: Int, limit: Int) throws -> (Atom, Int) {
    guard o + Chunk.minimumHeader <= limit else { throw corrupt("truncated chunk", o) }
    let tag = tag(d, o)
    guard tag.hasPrefix("mh") else { throw corrupt("unexpected data \"\(tag)\"", o) }
    let hlen = Int(Bytes.u32(d, o + Chunk.headerLength))
    guard hlen >= Chunk.minimumHeader, o + hlen <= limit else { throw corrupt("bad \(tag) header length \(hlen)", o) }
    let header = Array(d[o..<o + hlen])
    let atom = Atom(tag: tag, header: header)

    if Atom.lists.contains(tag) {
      // A list has no length of its own: its items follow the header.
      let count = Int(Bytes.u32(d, o + Chunk.length))
      var p = o + hlen
      for _ in 0..<count {
        let (child, next) = try self.atom(d, at: p, limit: limit)
        atom.children.append(child)
        p = next
      }
      return (atom, p)
    }

    let total = Int(Bytes.u32(d, o + Chunk.length))
    guard total >= hlen, o + total <= limit else { throw corrupt("bad \(tag) length \(total)", o) }
    let end = o + total
    switch tag {
    case "mhbd", "mhit", "mhyp", "mhip", "mhia", "mhii", "mhfd":
      var p = o + hlen
      while p + Chunk.minimumHeader <= end, d[p] == UInt8(ascii: "m"), d[p + 1] == UInt8(ascii: "h") {
        let (child, next) = try self.atom(d, at: p, limit: end)
        atom.children.append(child)
        p = next
      }
      atom.payload = Array(d[p..<end])
    case "mhsd":
      var p = o + hlen
      if p + Chunk.minimumHeader <= end, Atom.lists.contains(self.tag(d, p)) {
        let (list, next) = try self.atom(d, at: p, limit: end)
        atom.children = [list]
        p = next
      }
      atom.payload = Array(d[p..<end])
    default: // mhod and anything unknown: opaque
      atom.payload = Array(d[(o + hlen)..<end])
    }
    return (atom, end)
  }

  private static func corrupt(_ what: String, _ offset: Int) -> ITunesDBError {
    ITunesDBError("iTunesDB looks damaged (\(what) at byte \(offset))")
  }
}

// MARK: - Records

enum MHOD {
  static let title: UInt32 = 1, path: UInt32 = 2, album: UInt32 = 3, artist: UInt32 = 4, genre: UInt32 = 5
  static let filetype: UInt32 = 6, composer: UInt32 = 12, tvShow: UInt32 = 19, albumArtist: UInt32 = 22
  static let sortArtist: UInt32 = 23, sortTitle: UInt32 = 27, sortAlbum: UInt32 = 28, sortAlbumArtist: UInt32 = 29
  static let sortComposer: UInt32 = 30
  /// What comes before the positions in a library index.
  static let indexHeader = 48
  static let libraryIndex: UInt32 = 52, jumpTable: UInt32 = 53, playlist: UInt32 = 100
  static let albumAlbum: UInt32 = 200, albumArtistName: UInt32 = 201, albumSortArtist: UInt32 = 202
  static let artistName: UInt32 = 300

  static let header = 24
  /// String types use a 16-byte sub-header: encoding (1 = UTF-16LE,
  /// 2 = UTF-8), byte length, two unknowns.
  static let stringHeader = 16
  static let stringLength = 4
  static let utf16: UInt32 = 1
  static let utf8: UInt32 = 2

  /// The start of an mhod whose content takes `payload` bytes.
  private static func start(_ type: UInt32, payload: Int) -> [UInt8] {
    var w = ByteWriter()
    w.tag("mhod"); w.u32(header); w.u32(header + payload); w.u32(type)
    w.pad(to: header)
    return w.bytes
  }

  static func atom(_ type: UInt32, _ payload: [UInt8]) -> Atom {
    Atom(tag: "mhod", header: start(type, payload: payload.count), payload: payload)
  }

  static func string(_ type: UInt32, _ value: String) -> Atom {
    let units = Array(value.utf16)
    var p = ByteWriter()
    p.u32(utf16); p.u32(units.count * MemoryLayout<UInt16>.size); p.u32(1); p.u32(0)
    for unit in units { p.u16(unit) }
    return atom(type, p.bytes)
  }

  static func stringValue(_ a: Atom) -> String? {
    guard a.tag == "mhod", a.payload.count >= stringHeader else { return nil }
    let encoding = Bytes.u32(a.payload, 0)
    let length = min(Int(Bytes.u32(a.payload, stringLength)), a.payload.count - stringHeader)
    guard length >= 0 else { return nil }
    let raw = Array(a.payload[stringHeader..<(stringHeader + length)])
    return encoding == utf8 ? String(decoding: raw, as: UTF8.self) : string(utf16: raw)
  }

  static func string(utf16 raw: [UInt8]) -> String {
    let unit = MemoryLayout<UInt16>.size
    return String(decoding: (0..<raw.count / unit).map { Bytes.u16(raw, $0 * unit) }, as: UTF16.self)
  }

  /// The position mhod that follows each playlist item.
  static func position(_ pos: Int) -> Atom {
    var p = ByteWriter()
    p.u32(pos)
    p.pad(to: positionPayload)
    return atom(playlist, p.bytes)
  }

  static let positionPayload = 20

  /// libgpod's hard-coded playlist preferences mhod (iTunes shows nothing
  /// without it).
  static func playlistPrefs() -> Atom {
    var p = ByteWriter()
    for v in ITunesDBTables.playlistPrefs { p.u32(v) }
    p.pad(to: ITunesDBTables.playlistPrefsPayload)
    return atom(playlist, p.bytes)
  }
}

extension Atom {
  func string(_ type: UInt32) -> String? {
    children.first { $0.tag == "mhod" && $0.type == type }.flatMap(MHOD.stringValue)
  }

  // mhit fields
  var trackID: UInt32 { u32(MHIT.id) }
  var dbid: UInt64 { u64(MHIT.dbid) }
  var playCount: UInt32 { u32(MHIT.playCount) }
  var trackNumber: UInt32 { u32(MHIT.trackNumber) }
  var discNumber: UInt32 { u32(MHIT.discNumber) }
  var albumID: UInt32 { u32(MHIT.albumID) }
  var artistID: UInt32 { u32(MHIT.artistID) }
  var composerID: UInt32 { u32(MHIT.composerID) }

  // mhyp fields
  var isMaster: Bool { tag == "mhyp" && u8(MHYP.isMaster) == 1 }
  var playlistID: UInt64 { u64(MHYP.id) }
  /// mhip: the track it points to.
  var itemTrackID: UInt32 { u32(MHIP.trackID) }
  // mhia / mhii
  var itemID: UInt32 { u32(MHIA.id) }
}

/// What a Merlin track looks like in the database.
public struct ITunesTrack: Equatable {
  public var title: String
  public var album: String
  public var artist: String
  /// The artist the iPod files the album under; empty: the track's artist.
  public var albumArtist: String
  public var genre: String
  public var trackNumber: Int
  public var trackCount: Int
  public var size: Int
  public var durationMS: Int
  public var bitrate: Int // kbit/s
  public var sampleRate: Int
  /// ":iPod_Control:Music:F03:ABCD.mp3"
  public var ipodPath: String
  public var dbid: UInt64

  public init(title: String, album: String, artist: String, albumArtist: String = "", genre: String, trackNumber: Int,
              trackCount: Int, size: Int, durationMS: Int, bitrate: Int, sampleRate: Int, ipodPath: String, dbid: UInt64) {
    self.title = title
    self.album = album
    self.artist = artist
    self.albumArtist = albumArtist
    self.genre = genre
    self.trackNumber = trackNumber
    self.trackCount = trackCount
    self.size = size
    self.durationMS = durationMS
    self.bitrate = bitrate
    self.sampleRate = sampleRate
    self.ipodPath = ipodPath
    self.dbid = dbid
  }
}

/// A playlist to write: a name and track dbids in order.
public struct ITunesPlaylist: Equatable {
  public var name: String
  public var id: UInt64
  public var trackDBIDs: [UInt64]
  public init(name: String, id: UInt64, trackDBIDs: [UInt64]) {
    self.name = name
    self.id = id
    self.trackDBIDs = trackDBIDs
  }
}

/// 1 January 1904, where the iPod's clock starts, to 1970.
private let secondsFrom1904To1970 = 2_082_844_800.0

/// Seconds since 1904 in local time, the iPod's clock.
func macTime(_ date: Date = Date()) -> UInt32 {
  let t = date.timeIntervalSince1970 + secondsFrom1904To1970 + Double(TimeZone.current.secondsFromGMT(for: date))
  return UInt32(clamping: Int64(t))
}

public final class ITunesDB {
  let root: Atom

  public init(data: Data) throws {
    root = try AtomParser.parse([UInt8](data))
    guard trackList != nil else { throw ITunesDBError("iTunesDB has no track list") }
    guard masterPlaylist != nil else { throw ITunesDBError("iTunesDB has no master playlist") }
  }

  /// An empty database, like libgpod's itdb_init_ipod: master playlist
  /// named after the iPod.
  public init(name: String) {
    var w = ByteWriter()
    w.tag("mhbd"); w.u32(MHBD.header); w.u32(0); w.u32(1)
    w.u32(Self.version)
    w.u32(0)           // children, set below
    w.u64(Self.randomID())
    w.u16(1)           // platform: Mac
    w.u16(0)
    w.u64(Self.randomID()) // id_0x24
    w.u32(0)
    w.u16(0)           // hashing scheme
    w.pad(to: MHBD.language)
    w.tag("en")
    w.u64(Self.randomID()) // library persistent id
    w.pad(to: MHBD.timeZone)
    w.i32(TimeZone.current.secondsFromGMT())
    w.pad(to: MHBD.header)
    root = Atom(tag: "mhbd", header: w.bytes)
    // Same sections and order as libgpod: tracks, podcast playlists,
    // playlists, albums, artists, two empty track lists (6, 10) and the
    // empty special playlists (5).
    for (type, list) in [(MHSD.tracks, "mhlt"), (MHSD.podcasts, "mhlp"), (MHSD.playlists, "mhlp"), (MHSD.albums, "mhla"),
                         (MHSD.artists, "mhli"), (MHSD.emptyTracks6, "mhlt"), (MHSD.emptyTracks10, "mhlt"),
                         (MHSD.smartPlaylists, "mhlp")] {
      root.children.append(Self.mhsd(type, Self.list(list)))
    }
    root.set32(MHBD.sectionCount, UInt32(root.children.count))
    let mpl = Self.playlist(name: name, id: Self.randomID(), master: true, mhips: [])
    for list in playlistLists { list.children = [mpl] }
  }

  public func data() -> Data { Data(root.bytes) }

  // MARK: Structure

  func section(_ type: UInt32) -> Atom? { root.children.first { $0.tag == "mhsd" && $0.type == type } }
  var trackList: Atom? { section(MHSD.tracks)?.children.first { $0.tag == "mhlt" } }
  /// Type 2 (normal) and type 3 (podcasts grouped) playlist lists.
  var playlistLists: [Atom] { [MHSD.playlists, MHSD.podcasts].compactMap { section($0)?.children.first { $0.tag == "mhlp" } } }
  var albumList: Atom? { section(MHSD.albums)?.children.first { $0.tag == "mhla" } }
  var artistList: Atom? { section(MHSD.artists)?.children.first { $0.tag == "mhli" } }
  var masterPlaylist: Atom? { section(MHSD.playlists)?.children.first?.children.first(where: \.isMaster) }

  public var trackCount: Int { trackList?.children.count ?? 0 }
  public var name: String? { masterPlaylist?.string(MHOD.title) }
  public var hashingScheme: UInt16 { root.u16(MHBD.hashingScheme) }
  /// Any hash72/hashAB bytes: written by a model whose checksum we can't make.
  public var hasNewerChecksum: Bool {
    root.header.count >= MHBD.hashABEnd && (root.header[MHBD.hash72..<MHBD.hash72End].contains { $0 != 0 }
      || root.header[MHBD.hashAB..<MHBD.hashABEnd].contains { $0 != 0 })
  }

  public var playlistNames: [String] {
    section(MHSD.playlists)?.children.first?.children.filter { !$0.isMaster }.compactMap { $0.string(MHOD.title) } ?? []
  }

  func track(dbid: UInt64) -> Atom? { trackList?.children.first { $0.dbid == dbid } }
  public var dbids: [UInt64] { trackList?.children.map(\.dbid) ?? [] }
  public func playlistID(named name: String) -> UInt64? {
    section(MHSD.playlists)?.children.first?.children.first { $0.string(MHOD.title) == name }?.playlistID
  }
  public func trackTitle(dbid: UInt64) -> String? { track(dbid: dbid)?.string(MHOD.title) }
  public func trackPath(dbid: UInt64) -> String? { track(dbid: dbid)?.string(MHOD.path) }
  public func trackString(dbid: UInt64, _ type: UInt32) -> String? { track(dbid: dbid)?.string(type) }
  public func playlistTrackIDs(named name: String) -> [UInt32] {
    guard let pl = section(MHSD.playlists)?.children.first?.children.first(where: { $0.string(MHOD.title) == name }) else { return [] }
    return pl.children.filter { $0.tag == "mhip" }.map(\.itemTrackID)
  }
  public func trackID(dbid: UInt64) -> UInt32? { track(dbid: dbid)?.trackID }

  // MARK: Artwork links

  /// mhit fields that point at the ArtworkDB: artwork count (0x7C), size of
  /// the original image (0x80), has-artwork flag (0xA4: 1 yes, 2 no) and
  /// the mhii id (0x160).
  func setArtwork(dbid: UInt64, imageID: UInt32?, originalSize: Int) {
    guard let t = track(dbid: dbid) else { return }
    t.set16(MHIT.artworkCount, imageID == nil ? 0 : 1)
    t.set32(MHIT.artworkSize, imageID == nil ? 0 : UInt32(clamping: originalSize))
    t.set8(MHIT.hasArtwork, imageID == nil ? MHIT.artworkNo : MHIT.artworkYes)
    t.set32(MHIT.imageID, imageID ?? 0)
  }

  /// Tracks in database order: dbid and artwork link.
  var artworkLinks: [(dbid: UInt64, link: UInt32)] {
    (trackList?.children ?? []).map { ($0.dbid, $0.u32(MHIT.imageID)) }
  }

  /// After the ArtworkDB's image ids were renumbered.
  func remapArtworkLinks(_ map: [UInt32: UInt32]) {
    for t in trackList?.children ?? [] where t.header.count >= MHIT.imageIDEnd {
      let link = t.u32(MHIT.imageID)
      if link != 0, let new = map[link] { t.set32(MHIT.imageID, new) }
    }
  }

  // MARK: Play Counts / On-The-Go

  /// Merges the iPod's "Play Counts" file (one entry per track, in database
  /// order) into the tracks, as libgpod does when it reads the database.
  public func applyPlayCounts(_ data: Data) throws {
    let d = [UInt8](data)
    guard d.count >= MHDP.entryCount + MemoryLayout<UInt32>.size, AtomParser.tag(d, 0) == "mhdp" else { throw ITunesDBError("not a Play Counts file") }
    let hlen = Int(Bytes.u32(d, Chunk.headerLength)), elen = Int(Bytes.u32(d, MHDP.entryLength)), count = Int(Bytes.u32(d, MHDP.entryCount))
    guard hlen >= MHDP.minimumHeader, elen >= MHDP.minimumEntry else { throw ITunesDBError("unexpected Play Counts layout") }
    let tracks = trackList?.children ?? []
    for i in 0..<min(count, tracks.count) {
      let o = hlen + i * elen
      guard o + elen <= d.count else { break }
      let t = tracks[i]
      let plays = Bytes.u32(d, o), played = Bytes.u32(d, o + MHDP.lastPlayed), bookmark = Bytes.u32(d, o + MHDP.bookmark)
      t.set32(MHIT.playCount, t.playCount &+ plays)
      if played != 0 { t.set32(MHIT.lastPlayed, played) }
      if bookmark != 0 { t.set32(MHIT.bookmark, bookmark) }
      if elen >= MHDP.entryWithRating { t.set8(MHIT.rating, UInt8(clamping: Bytes.u32(d, o + MHDP.rating))) }
      if elen >= MHDP.entryWithSkips {
        t.set32(MHIT.skipCount, t.u32(MHIT.skipCount) &+ Bytes.u32(d, o + MHDP.skipCount))
        let skipped = Bytes.u32(d, o + MHDP.lastSkipped)
        if skipped != 0 { t.set32(MHIT.lastSkipped, skipped) }
      }
    }
  }

  /// An On-The-Go playlist file: track positions in database order.
  public func onTheGoTracks(_ data: Data) throws -> [UInt64] {
    let d = [UInt8](data)
    guard d.count >= MHPO.entryCount + MemoryLayout<UInt32>.size, AtomParser.tag(d, 0) == "mhpo" else { throw ITunesDBError("not an On-The-Go playlist file") }
    let hlen = Int(Bytes.u32(d, Chunk.headerLength)), elen = Int(Bytes.u32(d, MHPO.entryLength)), count = Int(Bytes.u32(d, MHPO.entryCount))
    guard hlen >= MHPO.minimumHeader, elen >= MemoryLayout<UInt32>.size else { throw ITunesDBError("unexpected On-The-Go playlist layout") }
    let tracks = trackList?.children ?? []
    return (0..<count).compactMap { i in
      let o = hlen + i * elen
      guard o + MemoryLayout<UInt32>.size <= d.count else { return nil }
      let n = Int(Bytes.u32(d, o))
      return n < tracks.count ? tracks[n].dbid : nil
    }
  }

  // MARK: Editing

  /// Replaces the tracks in `remove` and the playlists in `removePlaylists`
  /// with `tracks` and `playlists`. A track whose dbid is both removed and
  /// re-added keeps its play count, rating and bookmark. Everything else is
  /// left as it was. The master playlist and its sort indexes, and the
  /// album and artist lists, are brought up to date.
  public func replace(tracks newTracks: [ITunesTrack], removing remove: Set<UInt64>,
                      playlists newPlaylists: [ITunesPlaylist], removingPlaylists removePlaylists: Set<UInt64>) {
    guard let list = trackList else { return }
    upgradeLayout()
    let id0x24 = root.u64(MHBD.id0x24)
    let now = macTime()

    // Old headers of the tracks being rewritten, for their play counts.
    var previous: [UInt64: Atom] = [:]
    for t in list.children where remove.contains(t.dbid) { previous[t.dbid] = t }
    // A rewritten track keeps its id until the renumbering below, so
    // playlists pointing at it follow it.
    let readded = Set(newTracks.map(\.dbid))
    let removedIDs = Set(previous.values.filter { !readded.contains($0.dbid) }.map(\.trackID))
    list.children.removeAll { remove.contains($0.dbid) }
    var reusable = Dictionary(previous.values.map { ($0.dbid, $0.trackID) }, uniquingKeysWith: { a, _ in a })

    // Provisional ids for new tracks, after the highest.
    var nextID = max((list.children + Array(previous.values)).map(\.trackID).max() ?? 0, Self.firstTrackID - 1) + 1
    let taken = Set(list.children.map(\.trackID))
    var added: [Atom] = []
    for t in newTracks {
      var id = reusable.removeValue(forKey: t.dbid) ?? nextID
      if taken.contains(id) || added.contains(where: { $0.trackID == id }) { id = nextID }
      if id == nextID { nextID += 1 }
      added.append(Self.track(t, id: id, id0x24: id0x24, added: now, previous: previous[t.dbid]))
    }
    list.children += added

    // Drop the replaced playlists, and removed tracks from the others.
    for pls in playlistLists {
      pls.children.removeAll { !$0.isMaster && removePlaylists.contains($0.playlistID) }
      for pl in pls.children where !pl.isMaster { Self.removeItems(of: removedIDs, from: pl) }
    }
    renumberTracks()
    rebuildAlbumsAndArtists()

    let byDBID = Dictionary(list.children.map { ($0.dbid, $0.trackID) }, uniquingKeysWith: { a, _ in a })
    for pls in playlistLists {
      for p in newPlaylists {
        let mhips = p.trackDBIDs.compactMap { byDBID[$0] }.enumerated().map { Self.item(trackID: $1, position: $0, time: now) }
        pls.children.append(Self.playlist(name: p.name, id: p.id, master: false, mhips: mhips))
      }
      if let mpl = pls.children.first(where: \.isMaster) { rebuildMaster(mpl, time: now) }
    }
  }

  static let version: UInt32 = 0x30 // iTunes 9.2, what libgpod writes for every model
  static let firstTrackID: UInt32 = 52 // libgpod's FIRST_IPOD_ID

  /// Brings a database another program wrote to the layout libgpod writes:
  /// its version, album and artist lists present, and track headers at
  /// least as long as libgpod's (shorter ones lack the album/artist ids).
  func upgradeLayout() {
    root.set32(MHBD.version, Self.version)
    if section(MHSD.albums) == nil {
      let at = root.children.firstIndex { $0.tag == "mhsd" && $0.type == MHSD.tracks }.map { $0 + 1 } ?? root.children.count
      root.children.insert(Self.mhsd(MHSD.albums, Self.list("mhla")), at: at)
    }
    if section(MHSD.artists) == nil {
      let at = root.children.firstIndex { $0.tag == "mhsd" && $0.type == MHSD.albums }.map { $0 + 1 } ?? root.children.count
      root.children.insert(Self.mhsd(MHSD.artists, Self.list("mhli")), at: at)
    }
    root.set32(MHBD.sectionCount, UInt32(root.children.count))
    let id0x24 = root.u64(MHBD.id0x24)
    for t in trackList?.children ?? [] where t.header.count < MHIT.header {
      let old = t.header.count
      t.header += [UInt8](repeating: 0, count: MHIT.header - old)
      t.set32(Chunk.headerLength, UInt32(MHIT.header))
      // The fixed values libgpod's mk_mhit puts past the old end.
      if old <= MHIT.id0x24 { t.set64(MHIT.id0x24, id0x24) }
      if old <= MHIT.sizeCopy { t.set32(MHIT.sizeCopy, t.u32(MHIT.size)) }
      if old <= MHIT.unknown0x134 { t.set64(MHIT.unknown0x134, MHIT.unknown0x134Value) }
      if old <= MHIT.unknown0x16C { t.set32(MHIT.unknown0x16C, 1) }
    }
  }

  /// Numbers the tracks from 52 in track-list order, as libgpod does on
  /// every write, and points every playlist item at the new ids. Items
  /// pointing at no track are dropped.
  private func renumberTracks() {
    guard let list = trackList else { return }
    var map: [UInt32: UInt32] = [:]
    for (i, t) in list.children.enumerated() {
      let id = Self.firstTrackID + UInt32(i)
      map[t.trackID] = id
      t.set32(MHIT.id, id)
    }
    let lists = root.children.filter { $0.tag == "mhsd" }.compactMap { $0.children.first { $0.tag == "mhlp" } }
    for pl in lists.flatMap(\.children) where pl.tag == "mhyp" {
      // Podcast group headers (flag at +16) point at no track.
      let items = pl.children.filter { $0.tag == "mhip" && $0.u32(MHIP.groupFlag) == 0 }
      Self.removeItems(of: Set(items.map(\.itemTrackID).filter { map[$0] == nil }), from: pl)
      for item in pl.children where item.tag == "mhip" && item.u32(MHIP.groupFlag) == 0 {
        if let id = map[item.itemTrackID] { item.set32(MHIP.trackID, id) }
      }
    }
  }

  /// Rebuilds the album list (mhla) and artist list (mhli) from the tracks
  /// and sets each track's album, artist and composer ids, numbered from 1
  /// in track-list order like libgpod's prepare_itdb_for_write.
  private func rebuildAlbumsAndArtists() {
    guard let tracks = trackList?.children else { return }
    var albumIDs: [String: UInt32] = [:], artistIDs: [String: UInt32] = [:], composerIDs: [String: UInt32] = [:]
    var albums: [Atom] = [], artists: [Atom] = []
    for t in tracks where t.header.count >= MHIT.composerIDEnd {
      let artist = t.string(MHOD.artist).nonEmpty
      var albumID: UInt32 = 0
      if let album = t.string(MHOD.album).nonEmpty {
        // Same album: same name and TV show, and same album artist (else artist).
        let by = t.string(MHOD.albumArtist).nonEmpty ?? artist
        let key = [album, t.string(MHOD.tvShow) ?? "", by ?? ""].joined(separator: "\u{0}")
        if let id = albumIDs[key] {
          albumID = id
        } else {
          albumID = UInt32(albums.count + 1)
          albumIDs[key] = albumID
          let sortBy = t.string(MHOD.sortAlbumArtist).nonEmpty ?? t.string(MHOD.sortArtist).nonEmpty
          albums.append(Self.albumItem(id: albumID, album: album, artist: by, sortArtist: sortBy))
        }
      }
      t.set32(MHIT.albumID, albumID)

      var artistID: UInt32 = 0
      if let artist {
        if let id = artistIDs[artist] {
          artistID = id
        } else {
          artistID = UInt32(artists.count + 1)
          artistIDs[artist] = artistID
          artists.append(Self.artistItem(id: artistID, artist: artist))
        }
      }
      t.set32(MHIT.artistID, artistID)

      var composerID: UInt32 = 0
      if let composer = t.string(MHOD.composer).nonEmpty {
        composerID = composerIDs[composer] ?? UInt32(composerIDs.count + 1)
        composerIDs[composer] = composerID
      }
      t.set32(MHIT.composerID, composerID)
    }
    albumList?.children = albums
    artistList?.children = artists
  }

  /// Every track belongs to the master playlist, which also carries the
  /// sorted indexes the iPod uses for its Songs/Artists/Albums menus
  /// (mhod 52, jump tables in mhod 53). The iPod reads those indexes as
  /// positions in the track list, so the master playlist must list the
  /// tracks in exactly that order (as libgpod does).
  private func rebuildMaster(_ mpl: Atom, time: UInt32) {
    let members = trackList?.children ?? []
    let kept = mpl.children.filter { $0.tag == "mhod" && $0.type != MHOD.libraryIndex && $0.type != MHOD.jumpTable && !Self.isPositionMHOD($0) }
    var indexes: [Atom] = []
    if !members.isEmpty {
      let keys = members.enumerated().map { SortKeys(track: $1, index: $0) }
      for kind in SortKeys.Kind.allCases {
        indexes += Self.libraryIndex(kind, keys)
      }
    }
    let mhips = members.enumerated().map { Self.item(trackID: $1.trackID, position: $0, time: time) }
    mpl.children = kept + indexes + mhips
    mpl.set32(Chunk.childCount, UInt32(kept.count + indexes.count))
    mpl.set32(MHYP.itemCount, UInt32(mhips.count))
  }

  /// Removes the playlist items pointing at removed tracks. Old databases
  /// put the position mhod after the mhip rather than inside it.
  private static func removeItems(of removed: Set<UInt32>, from pl: Atom) {
    guard !removed.isEmpty else { return }
    var out: [Atom] = []
    var dropNextPosition = false
    for c in pl.children {
      if c.tag == "mhip" {
        dropNextPosition = removed.contains(c.itemTrackID)
        if !dropNextPosition { out.append(c) }
        dropNextPosition = dropNextPosition && c.children.isEmpty
        continue
      }
      if dropNextPosition && isPositionMHOD(c) {
        dropNextPosition = false
        continue
      }
      dropNextPosition = false
      out.append(c)
    }
    if out.count != pl.children.count {
      pl.children = out
      pl.set32(MHYP.itemCount, UInt32(out.filter { $0.tag == "mhip" }.count))
    }
  }

  private static func isPositionMHOD(_ a: Atom) -> Bool {
    a.tag == "mhod" && a.type == MHOD.playlist && Int(a.u32(Chunk.length)) == MHOD.header + MHOD.positionPayload
  }

  // MARK: Builders (libgpod's mk_* functions)

  static func randomID() -> UInt64 {
    var id: UInt64 = 0
    while id == 0 { id = UInt64.random(in: 1...UInt64.max) }
    return id
  }

  static func mhsd(_ type: UInt32, _ list: Atom) -> Atom {
    var w = ByteWriter()
    w.tag("mhsd"); w.u32(MHSD.header); w.u32(0); w.u32(type)
    w.pad(to: MHSD.header)
    return Atom(tag: "mhsd", header: w.bytes, children: [list])
  }

  static func list(_ tag: String) -> Atom {
    var w = ByteWriter()
    w.tag(tag); w.u32(MHList.header); w.u32(0)
    w.pad(to: MHList.header)
    return Atom(tag: tag, header: w.bytes)
  }

  /// mk_mhit, for an MP3 (0x248-byte header as written for every model).
  /// Album, artist and composer ids are set by rebuildAlbumsAndArtists.
  static func track(_ t: ITunesTrack, id: UInt32, id0x24: UInt64, added: UInt32, previous: Atom?) -> Atom {
    var w = ByteWriter()
    w.tag("mhit"); w.u32(MHIT.header); w.u32(0); w.u32(0)
    w.u32(id)
    w.u32(1)                                    // visible
    w.u32(MHIT.fileTypeMP3)
    w.u8(0); w.u8(1)                            // type1, type2 (MP3)
    w.u8(0)                                     // compilation
    w.u8(previous?.u8(MHIT.rating) ?? 0) // rating
    w.u32(added)                                // modified
    w.u32(UInt32(clamping: t.size))
    w.u32(UInt32(clamping: t.durationMS))
    w.u32(UInt32(clamping: t.trackNumber))
    w.u32(UInt32(clamping: t.trackCount))
    w.u32(0)                                    // year
    w.u32(UInt32(clamping: t.bitrate))
    w.u32(UInt32(clamping: t.sampleRate) << 16)    // 16.16 fixed point
    w.u32(0); w.u32(0); w.u32(0); w.u32(0)      // volume, start, stop, soundcheck
    w.u32(previous?.playCount ?? 0) // play count
    w.u32(previous?.u32(MHIT.playCount2) ?? 0) // play count 2
    w.u32(previous?.u32(MHIT.lastPlayed) ?? 0) // last played
    w.u32(1); w.u32(1)                          // disc 1 of 1
    w.u32(0)                                    // drm user id
    w.u32(previous?.u32(MHIT.added) ?? added) // added
    w.u32(previous?.u32(MHIT.bookmark) ?? 0) // bookmark
    w.u64(t.dbid)
    w.u8(0)                                     // checked
    w.u8(0)                                     // app rating
    w.u16(0)                                    // BPM
    w.u16(0)                                    // artwork count
    w.u16(MHIT.unknown126MP3)
    w.u32(0)                                    // artwork size
    w.u32(0)
    w.f32(Float(t.sampleRate))
    w.u32(0)                                    // released
    w.u16(MHIT.unknown144MP3)
    w.u16(0)                                    // explicit
    w.u32(0); w.u32(0)
    w.u32(previous?.u32(MHIT.skipCount) ?? 0) // skip count
    w.u32(previous?.u32(MHIT.lastSkipped) ?? 0) // last skipped
    w.u8(MHIT.artworkNo)
    w.u8(0)                                     // skip when shuffling
    w.u8(1)                                     // remember playback position (stories)
    w.u8(0)
    w.u64(t.dbid)                               // dbid2
    w.u8(0); w.u8(0)                            // lyrics, movie
    w.u8(1)                                     // mark unplayed: no bullet
    w.u8(0)
    w.u32(0); w.u32(0)                          // unk180, pregap
    w.u64(UInt64(Double(t.durationMS) / Double(Units.millisecondsPerSecond) * Double(t.sampleRate))) // sample count
    w.u32(0); w.u32(0); w.u32(0)                // unk196, postgap, unk204
    w.u32(MHIT.mediaTypeAudio)
    // Season, episode, gapless flags; the album, artist, composer and image
    // ids are set later.
    w.pad(to: MHIT.id0x24)
    w.u64(id0x24)
    w.u32(UInt32(clamping: t.size))
    w.pad(to: MHIT.unknown0x134)
    w.u64(MHIT.unknown0x134Value)
    w.pad(to: MHIT.unknown0x168)
    w.u32(1)
    w.pad(to: MHIT.header)

    var mhods = [MHOD.string(MHOD.title, t.title)]
    if !t.artist.isEmpty { mhods.append(MHOD.string(MHOD.artist, t.artist)) }
    if !t.album.isEmpty { mhods.append(MHOD.string(MHOD.album, t.album)) }
    if !t.albumArtist.isEmpty { mhods.append(MHOD.string(MHOD.albumArtist, t.albumArtist)) }
    mhods.append(MHOD.string(MHOD.filetype, "MPEG audio file"))
    mhods.append(MHOD.string(MHOD.path, t.ipodPath))
    if !t.genre.isEmpty { mhods.append(MHOD.string(MHOD.genre, t.genre)) }
    let atom = Atom(tag: "mhit", header: w.bytes, children: mhods)
    atom.set32(Chunk.childCount, UInt32(mhods.count))
    return atom
  }

  /// mk_mhyp + title + preferences mhods.
  static func playlist(name: String, id: UInt64, master: Bool, mhips: [Atom]) -> Atom {
    var w = ByteWriter()
    w.tag("mhyp"); w.u32(MHYP.header); w.u32(0)
    w.u32(2)                         // mhods
    w.u32(UInt32(mhips.count))
    w.u8(master ? 1 : 0); w.u8(0); w.u8(0); w.u8(0)
    w.u32(macTime())
    w.u64(id)
    w.u32(0)
    w.u16(1)                         // string mhod count
    w.u16(0)                         // podcast flag
    w.u32(MHYP.sortManual)
    w.pad(to: MHYP.header)
    return Atom(tag: "mhyp", header: w.bytes,
                children: [MHOD.string(MHOD.title, name), MHOD.playlistPrefs()] + mhips)
  }

  /// mk_mhip with its position mhod inside (iTunes 4.9+ layout).
  static func item(trackID: UInt32, position: Int, time: UInt32) -> Atom {
    var w = ByteWriter()
    w.tag("mhip"); w.u32(MHIP.header); w.u32(0)
    w.u32(1)          // children
    w.u32(0); w.u32(0) // podcast group flag, group id
    w.u32(trackID)
    w.u32(time)
    w.pad(to: MHIP.header)
    return Atom(tag: "mhip", header: w.bytes, children: [MHOD.position(position)])
  }

  // MARK: Library indexes (mhod 52/53)

  struct SortKeys {
    enum Kind: UInt32, CaseIterable { case title = 0x03, artist = 0x05, album = 0x04, genre = 0x07, composer = 0x12 }
    let index: Int
    let title: String, album: String, artist: String, genre: String, composer: String
    let trackNumber: UInt32, disc: UInt32

    init(track t: Atom, index: Int) {
      self.index = index
      title = t.string(MHOD.sortTitle).nonEmpty ?? t.string(MHOD.title) ?? ""
      album = t.string(MHOD.sortAlbum).nonEmpty ?? t.string(MHOD.album) ?? ""
      artist = t.string(MHOD.sortArtist).nonEmpty ?? Self.sortArtist(t.string(MHOD.artist) ?? "")
      genre = t.string(MHOD.genre) ?? ""
      composer = t.string(MHOD.sortComposer).nonEmpty ?? t.string(MHOD.composer) ?? ""
      trackNumber = t.trackNumber
      disc = t.discNumber
    }

    private static let article = "the "
    /// What digits, and titles without letters, are filed under.
    private static let digitsLetter = UInt16(UInt8(ascii: "0"))

    /// "The Beatles" sorts as "Beatles, The", like iTunes.
    static func sortArtist(_ a: String) -> String {
      a.lowercased().hasPrefix(article) ? String(a.dropFirst(article.count)) + ", The" : a
    }

    func key(_ kind: Kind) -> String {
      switch kind {
      case .title: title
      case .album: album
      case .artist: artist
      case .genre: genre
      case .composer: composer
      }
    }

    /// libgpod's sort order for each index.
    static func ordered(_ kind: Kind, _ a: SortKeys, _ b: SortKeys) -> Bool {
      func cmp(_ x: String, _ y: String) -> ComparisonResult {
        x.compare(y, options: [.caseInsensitive], range: nil, locale: Locale.current)
      }
      var fields: [(SortKeys) -> String] = []
      switch kind {
      case .title: return cmp(a.title, b.title) == .orderedAscending
      case .album: fields = [\.album]
      case .artist: fields = [\.artist, \.album]
      case .genre: fields = [\.genre, \.artist, \.album]
      case .composer: fields = [\.composer, \.album]
      }
      for f in fields {
        let r = cmp(f(a), f(b))
        if r != .orderedSame { return r == .orderedAscending }
      }
      if a.disc != b.disc { return a.disc < b.disc }
      if a.trackNumber != b.trackNumber { return a.trackNumber < b.trackNumber }
      return cmp(a.title, b.title) == .orderedAscending
    }

    /// First letter or digit, upper-cased; "0" for digits and no letter.
    static func jumpLetter(_ s: String) -> UInt16 {
      guard let c = s.unicodeScalars.first(where: { CharacterSet.alphanumerics.contains($0) }) else { return digitsLetter }
      guard CharacterSet.letters.contains(c) else { return digitsLetter }
      return String(c).uppercased().utf16.first ?? digitsLetter
    }
  }

  static func libraryIndex(_ kind: SortKeys.Kind, _ keys: [SortKeys]) -> [Atom] {
    let sorted = keys.enumerated().sorted { l, r in
      SortKeys.ordered(kind, l.element, r.element) || (!SortKeys.ordered(kind, r.element, l.element) && l.offset < r.offset)
    }.map(\.element)

    var p = ByteWriter()
    p.u32(kind.rawValue); p.u32(sorted.count)
    p.pad(to: MHOD.indexHeader)
    var jumps: [(letter: UInt16, start: UInt32, count: UInt32)] = []
    for (i, k) in sorted.enumerated() {
      p.u32(UInt32(k.index))
      let letter = SortKeys.jumpLetter(k.key(kind))
      if jumps.last?.letter == letter { jumps[jumps.count - 1].count += 1 } else { jumps.append((letter, UInt32(i), 1)) }
    }
    let index = MHOD.atom(MHOD.libraryIndex, p.bytes)

    var jp = ByteWriter()
    jp.u32(kind.rawValue); jp.u32(UInt32(jumps.count)); jp.zeros32(2)
    for j in jumps { jp.u16(j.letter); jp.u16(0); jp.u32(j.start); jp.u32(j.count) }
    return [index, MHOD.atom(MHOD.jumpTable, jp.bytes)]
  }

  // MARK: Checksum (itdb_hash58.c)

  /// The iPod classic and the nano 3G/4G refuse a database without this
  /// HMAC-SHA1, keyed from the iPod's FireWire GUID.
  public static func writeHash58(_ db: inout Data, firewireID: [UInt8]) throws {
    guard db.count >= MHBD.hash58End else { throw ITunesDBError("iTunesDB too small for a checksum") }
    var bytes = [UInt8](db)
    let hash = MHBD.hash58..<MHBD.hash58End
    // Computed as if these were 0, then they're put back.
    let ignored = [MHBD.databaseID..<MHBD.databaseIDEnd, MHBD.unknown0x32..<MHBD.language]
    let saved = ignored.map { Array(bytes[$0]) }
    for range in ignored + [hash] { bytes.replaceSubrange(range, with: repeatElement(0, count: range.count)) }
    Bytes.put16(&bytes, MHBD.hashingScheme, 1) // hash58
    bytes.replaceSubrange(hash, with: hash58(firewireID: firewireID, data: bytes))
    for (range, value) in zip(ignored, saved) { bytes.replaceSubrange(range, with: value) }
    db = Data(bytes)
  }

  private static let firewireIDLength = 8
  /// HMAC (RFC 2104): SHA-1's block, and the inner and outer pads.
  private static let hmacBlock = 64
  private static let hmacInnerPad: UInt8 = 0x36
  private static let hmacOuterPad: UInt8 = 0x5C

  static func hash58(firewireID fw: [UInt8], data: [UInt8]) -> [UInt8] {
    func gcd(_ a: Int, _ b: Int) -> Int {
      var a = a, b = b
      while true {
        a %= b; if a == 0 { return b }
        b %= a; if b == 0 { return a }
      }
    }
    func lcm(_ a: Int, _ b: Int) -> Int { a == 0 || b == 0 ? 1 : (a * b) / gcd(a, b) }

    let id = fw + [UInt8](repeating: 0, count: max(0, firewireIDLength - fw.count))
    // Each pair of bytes gives four, looked up from its lowest common multiple.
    let y = stride(from: 0, to: firewireIDLength, by: 2).flatMap { i -> [UInt8] in
      let multiple = Bytes.bigEndian(UInt16(lcm(Int(id[i]), Int(id[i + 1]))))
      return multiple.flatMap { [Hash58Tables.t1[Int($0)], Hash58Tables.t2[Int($0)]] }
    }
    var key = [UInt8](Insecure.SHA1.hash(data: Hash58Tables.fixed + y))
    key += [UInt8](repeating: 0, count: hmacBlock - key.count)
    var inner = Insecure.SHA1()
    inner.update(data: key.map { $0 ^ hmacInnerPad })
    inner.update(data: data)
    let innerHash = [UInt8](inner.finalize())
    var outer = Insecure.SHA1()
    outer.update(data: key.map { $0 ^ hmacOuterPad })
    outer.update(data: innerHash)
    return [UInt8](outer.finalize())
  }
}

private extension Optional where Wrapped == String {
  var nonEmpty: String? { self.flatMap { $0.isEmpty ? nil : $0 } }
}

// MARK: - Album and artist lists

extension ITunesDB {
  /// mk_mhia: one album of the mhla (mhsd 4), referenced at mhit+0x120.
  static func albumItem(id: UInt32, album: String, artist: String?, sortArtist: String?) -> Atom {
    var w = ByteWriter()
    w.tag("mhia"); w.u32(MHIA.header); w.u32(0); w.u32(0); w.u32(id); w.u64(randomID()); w.u32(MHIA.unknownValue)
    w.pad(to: MHIA.header)
    var mhods = [MHOD.string(MHOD.albumAlbum, album)]
    if let artist { mhods.append(MHOD.string(MHOD.albumArtistName, artist)) }
    if let sortArtist { mhods.append(MHOD.string(MHOD.albumSortArtist, sortArtist)) }
    let atom = Atom(tag: "mhia", header: w.bytes, children: mhods)
    atom.set32(Chunk.childCount, UInt32(mhods.count))
    return atom
  }

  /// mk_mhii: one artist of the mhli (mhsd 8), referenced at mhit+0x1E0.
  static func artistItem(id: UInt32, artist: String) -> Atom {
    var w = ByteWriter()
    w.tag("mhii"); w.u32(MHIA.artistHeader); w.u32(0); w.u32(1); w.u32(id); w.u64(randomID()); w.u32(MHIA.unknownValue)
    w.pad(to: MHIA.artistHeader)
    return Atom(tag: "mhii", header: w.bytes, children: [MHOD.string(MHOD.artistName, artist)])
  }
}
