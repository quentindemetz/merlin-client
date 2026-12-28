import CoreGraphics
import Foundation
import ImageIO

// Cover art on the iPod, ported from libgpod (db-artwork-writer.c,
// ithumb-writer.c, the artwork tables of itdb_device.c).
//
// iPod_Control/Artwork/ArtworkDB lists images; each image (mhii) belongs to
// a track (its dbid) and has one thumbnail per size the iPod shows (mhod 2 >
// mhni > mhod 3 with the file name). The pixels themselves are in
// F<format>_<n>.ithmb files, as raw RGB565. Each track's mhit points back at
// its mhii.
//
//   mhfd
//     mhsd 1 > mhli > mhii > mhod 2 > mhni > mhod 3 ":F1028_1.ithmb"
//     mhsd 2 > mhla            (photo albums: empty here)
//     mhsd 3 > mhlf > mhif     (one per thumbnail format)
//
// As for the iTunesDB, the owner's images are kept as they are. Merlin's
// thumbnails go to their own .ithmb files, written fresh each time.

/// A cover size the iPod uses (all RGB565 little-endian on supported models).
public struct ArtworkFormat: Hashable, Sendable {
  public let id: Int
  public let width: Int
  public let height: Int
  /// Rows are padded to a multiple of this many bytes (0: none).
  public let rowAlignment: Int

  public init(id: Int, width: Int, height: Int, rowAlignment: Int = 0) {
    self.id = id
    self.width = width
    self.height = height
    self.rowAlignment = rowAlignment
  }

  var rowPixels: Int {
    let align = rowAlignment / RGB565.bytesPerPixel
    guard align > 0, !width.isMultiple(of: align) else { return width }
    return width + align - width % align
  }

  var byteSize: Int { rowPixels * height * RGB565.bytesPerPixel }

  // swiftlint:disable no_magic_numbers
  // Apple's ids and sizes, from the artwork tables of itdb_device.c.
  static let photo = [square(1017, 56), square(1016, 140)]
  static let nano = [square(1031, 42), square(1027, 100)]
  static let video = [square(1028, 100), square(1029, 200)]
  static let classic = [square(1061, 56), square(1055, 128), square(1068, 128), square(1060, 320)]
  static let nano4 = [square(1055, 128), square(1068, 128), square(1071, 240), square(1074, 50), square(1078, 80), square(1084, 240)]
  // swiftlint:enable no_magic_numbers

  private static func square(_ id: Int, _ side: Int) -> ArtworkFormat { ArtworkFormat(id: id, width: side, height: side) }

  /// "L565" in hexadecimal.
  private static let rgb565LittleEndian = "4C353635"
  /// What AlignRowBytes means, without a RowBytesAlignment.
  private static let defaultRowAlignment = 4

  /// SysInfoExtended's AlbumArt entries in RGB565 LE ("L565").
  static func fromSysInfoExtended(_ list: [[String: Any]]) -> [ArtworkFormat] {
    list.compactMap { d in
      guard (d["PixelFormat"] as? String)?.uppercased() == rgb565LittleEndian,
            let id = d["FormatId"] as? Int, let w = d["RenderWidth"] as? Int, let h = d["RenderHeight"] as? Int else { return nil }
      let align = (d["RowBytesAlignment"] as? Int) ?? ((d["AlignRowBytes"] as? Bool) == true ? defaultRowAlignment : 0)
      return ArtworkFormat(id: id, width: w, height: h, rowAlignment: align)
    }
  }
}

extension IPodGeneration {
  var coverFormats: [ArtworkFormat] {
    switch self {
    case .photo: ArtworkFormat.photo
    case .video1, .video2: ArtworkFormat.video
    case .nano1, .nano2: ArtworkFormat.nano
    case .nano3, .classic1, .classic2, .classic3: ArtworkFormat.classic
    case .nano4: ArtworkFormat.nano4
    default: []
    }
  }

  /// Several tracks can share one image (itdb_device_supports_sparse_artwork).
  var sparseArtwork: Bool { [.nano3, .nano4, .classic1, .classic2, .classic3].contains(self) }
}

/// One thumbnail of one cover, ready to write.
struct Thumbnail {
  let format: ArtworkFormat
  let pixels: [UInt8]
  let width: Int, height: Int // excluding padding on the right/bottom
  let hpad: Int, vpad: Int
}

enum CoverRenderer {
  static func image(_ url: URL) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
  }

  /// Scales to fit (no crop) and centres on black, like ithumb-writer.
  static func thumbnail(_ image: CGImage, _ f: ArtworkFormat) -> Thumbnail? {
    let iw = Double(image.width), ih = Double(image.height)
    guard iw > 0, ih > 0 else { return nil }
    let ws = Double(f.width) / iw, hs = Double(f.height) / ih
    var sw = f.width, sh = f.height
    if ws < hs { sh = min(Int((ih * ws).rounded(.up)), f.height) } else if ws > hs { sw = min(Int((iw * hs).rounded(.up)), f.width) }

    var rgba = [UInt8](repeating: 0, count: sw * sh * RGBA.bytesPerPixel)
    let drawn: Bool = rgba.withUnsafeMutableBytes { buf in
      guard let ctx = CGContext(data: buf.baseAddress, width: sw, height: sh, bitsPerComponent: RGBA.bitsPerComponent,
                                bytesPerRow: sw * RGBA.bytesPerPixel,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
      ctx.interpolationQuality = .high
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: sw, height: sh))
      return true
    }
    guard drawn else { return nil }

    let hpad = (f.width - sw) / 2, vpad = (f.height - sh) / 2
    let row = f.rowPixels
    var out = [UInt8](repeating: 0, count: f.byteSize) // black = 0x0000
    for y in 0..<sh {
      for x in 0..<sw {
        let p = (y * sw + x) * RGBA.bytesPerPixel
        let v = RGB565.pack(red: rgba[p], green: rgba[p + 1], blue: rgba[p + 2])
        let o = ((y + vpad) * row + x + hpad) * RGB565.bytesPerPixel
        Bytes.put16(&out, o, v)
      }
    }
    return Thumbnail(format: f, pixels: out, width: sw, height: sh, hpad: hpad, vpad: vpad)
  }
}

/// Where the fields are in the ArtworkDB's records, and the lengths of the
/// headers Merlin writes.
enum ArtworkLayout {
  enum MHFD {
    static let header = 0x84
    static let nextID = 28
    /// iTunes 7 wipes the database if it's 1.
    static let unknown2: UInt32 = 2
    static let unknown0x30: UInt8 = 2
  }

  enum MHSD {
    static let header = 0x60
    static let images: UInt16 = 1
    static let albums: UInt16 = 2
    static let files: UInt16 = 3
  }

  static let listHeader = 0x5C

  /// A thumbnail format.
  enum MHIF {
    static let header = 0x7C
    static let formatID = 16
  }

  /// An image.
  enum MHII {
    static let header = 0x98
    static let id = 16
    static let songID = 20
    /// The first id libgpod gives.
    static let firstID: UInt32 = 0x64
  }

  /// A thumbnail: its place in an .ithmb file.
  enum MHNI {
    static let header = 0x4C
  }

  enum MHOD {
    static let header = 24
    static let location: UInt16 = 2
    static let fileName: UInt16 = 3
    // A file name's: header, then length, encoding and the string.
    static let nameLength = 24
    static let nameEncoding = 28
    static let name = 36
    static let utf16: UInt8 = 2
    static let alignment = 4
  }
}

final class ArtworkDB {
  private typealias Layout = ArtworkLayout

  let root: Atom

  init(data: Data) throws {
    root = try AtomParser.parse([UInt8](data), root: "mhfd")
    guard imageList != nil else { throw ITunesDBError("ArtworkDB has no image list") }
  }

  /// write_mhfd for an iPod without artwork yet.
  init(formats: [ArtworkFormat]) {
    var w = ByteWriter()
    let sections = [(Layout.MHSD.images, "mhli"), (Layout.MHSD.albums, "mhla"), (Layout.MHSD.files, "mhlf")]
    w.tag("mhfd"); w.u32(Layout.MHFD.header); w.u32(0); w.u32(0)
    w.u32(Layout.MHFD.unknown2)
    w.u32(sections.count)
    w.u32(0)
    w.u32(0)          // next id
    w.u64(0); w.u64(0)
    w.u8(Layout.MHFD.unknown0x30)
    w.pad(to: Layout.MHFD.header)
    root = Atom(tag: "mhfd", header: w.bytes)
    for (index, list) in sections {
      root.children.append(Self.mhsd(index, Self.list(list)))
    }
    for f in formats { fileList?.children.append(Self.mhif(f)) }
  }

  func data() -> Data { Data(root.bytes) }

  func section(_ index: UInt16) -> Atom? { root.children.first { $0.tag == "mhsd" && $0.u16(Chunk.type) == index } }
  var imageList: Atom? { section(Layout.MHSD.images)?.children.first { $0.tag == "mhli" } }
  var fileList: Atom? { section(Layout.MHSD.files)?.children.first { $0.tag == "mhlf" } }

  var images: [Atom] { imageList?.children ?? [] }

  static func songID(_ mhii: Atom) -> UInt64 { mhii.u64(Layout.MHII.songID) }
  static func imageID(_ mhii: Atom) -> UInt32 { mhii.u32(Layout.MHII.id) }

  /// The .ithmb files an image's thumbnails are in (":F1028_1.ithmb" -> "F1028_1.ithmb").
  static func files(_ mhii: Atom) -> [String] {
    mhii.children.compactMap { mhod in
      guard mhod.tag == "mhod", mhod.u16(Chunk.type) == Layout.MHOD.location, mhod.payload.count >= Chunk.minimumHeader else { return nil }
      let p = mhod.payload
      let o = Int(Bytes.u32(p, Chunk.headerLength)) // the mhod 3 inside the mhni
      let start = o + Layout.MHOD.name
      guard start <= p.count, AtomParser.tag(p, o) == "mhod" else { return nil }
      let end = start + Int(Bytes.u32(p, o + Layout.MHOD.nameLength))
      guard end <= p.count else { return nil }
      let raw = Array(p[start..<end])
      let name = p[o + Layout.MHOD.nameEncoding] == Layout.MHOD.utf16
        ? MerlinCore.MHOD.string(utf16: raw) : String(decoding: raw, as: UTF8.self)
      return name.split(separator: ":").last.map(String.init)
    }
  }

  func ensureFormats(_ formats: [ArtworkFormat]) {
    guard let list = fileList else { return }
    let have = Set(list.children.map { Int($0.u32(Layout.MHIF.formatID)) })
    for f in formats where !have.contains(f.id) { list.children.append(Self.mhif(f)) }
  }

  /// Puts images in track order and numbers them like libgpod;
  /// returns old id -> new id so the tracks' links can follow.
  func renumber(trackOrder: [(dbid: UInt64, link: UInt32)]) -> [UInt32: UInt32] {
    guard let list = imageList else { return [:] }
    var rank: [UInt32: Int] = [:]
    var position: [UInt64: Int] = [:]
    for (i, t) in trackOrder.enumerated() {
      if t.link != 0, rank[t.link] == nil { rank[t.link] = i }
      if position[t.dbid] == nil { position[t.dbid] = i }
    }
    let keyed = list.children.enumerated().map { i, a -> (Int, Int, Atom) in
      (rank[Self.imageID(a)] ?? position[Self.songID(a)] ?? Int.max, i, a)
    }
    list.children = keyed.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    var map: [UInt32: UInt32] = [:]
    var next = Layout.MHII.firstID
    for a in list.children {
      map[Self.imageID(a)] = next
      a.set32(Layout.MHII.id, next)
      next += 1
    }
    root.set32(Layout.MHFD.nextID, list.children.isEmpty ? 0 : next - 1) // next_id: highest id used
    return map
  }

  // MARK: Builders

  static func mhsd(_ index: UInt16, _ list: Atom) -> Atom {
    var w = ByteWriter()
    w.tag("mhsd"); w.u32(Layout.MHSD.header); w.u32(0); w.u16(index)
    w.pad(to: Layout.MHSD.header)
    return Atom(tag: "mhsd", header: w.bytes, children: [list])
  }

  static func list(_ tag: String) -> Atom {
    var w = ByteWriter()
    w.tag(tag); w.u32(Layout.listHeader)
    w.pad(to: Layout.listHeader)
    return Atom(tag: tag, header: w.bytes)
  }

  static func mhif(_ f: ArtworkFormat) -> Atom {
    var w = ByteWriter()
    w.tag("mhif"); w.u32(Layout.MHIF.header); w.u32(Layout.MHIF.header); w.u32(0); w.u32(f.id)
    w.u32(f.width * f.height * RGB565.bytesPerPixel)
    w.pad(to: Layout.MHIF.header)
    return Atom(tag: "mhif", header: w.bytes)
  }

  /// write_mhii: one image, one location mhod per thumbnail.
  static func mhii(imageID: UInt32, songID: UInt64, originalSize: Int,
                   thumbs: [(Thumbnail, file: String, offset: Int)]) -> Atom {
    var w = ByteWriter()
    w.tag("mhii"); w.u32(Layout.MHII.header); w.u32(0); w.u32(thumbs.count)
    w.u32(imageID)
    w.u64(songID)
    w.u32(0); w.u32(0); w.u32(0) // unknown4, rating, unknown6
    w.u32(0); w.u32(0)           // dates
    w.u32(UInt32(clamping: originalSize))
    w.pad(to: Layout.MHII.header)
    let mhods = thumbs.map { location($0.0, file: $0.file, offset: $0.offset) }
    return Atom(tag: "mhii", header: w.bytes, children: mhods)
  }

  /// mhod type 2 holding an mhni (stored as payload: the mhod is opaque to
  /// the parser).
  static func location(_ t: Thumbnail, file: String, offset: Int) -> Atom {
    // mhod 3: the file name, UTF-16, padded to 4 bytes
    let name = Array(":\(file)".utf16)
    let nameBytes = name.count * MemoryLayout<UInt16>.size
    let end = Layout.MHOD.name + nameBytes, alignment = Layout.MHOD.alignment
    let paddedEnd = (end + alignment - 1) / alignment * alignment
    var s = ByteWriter()
    s.tag("mhod"); s.u32(Layout.MHOD.header); s.u32(paddedEnd)
    s.u16(Layout.MHOD.fileName); s.u8(0); s.u8(UInt8(paddedEnd - end))
    s.pad(to: Layout.MHOD.nameLength)
    s.u32(nameBytes)
    s.u8(Layout.MHOD.utf16)
    s.pad(to: Layout.MHOD.name)
    for u in name { s.u16(u) }
    s.pad(to: paddedEnd)

    var n = ByteWriter()
    n.tag("mhni"); n.u32(Layout.MHNI.header); n.u32(Layout.MHNI.header + s.bytes.count); n.u32(1)
    n.u32(UInt32(t.format.id))
    n.u32(UInt32(offset))
    n.u32(UInt32(t.pixels.count))
    n.u16(UInt16(t.vpad)); n.u16(UInt16(t.hpad))
    n.u16(UInt16(t.vpad + t.height)); n.u16(UInt16(t.hpad + t.width))
    n.pad(to: Layout.MHNI.header)
    n.bytes += s.bytes

    var m = ByteWriter()
    m.tag("mhod"); m.u32(Layout.MHOD.header); m.u32(Layout.MHOD.header + n.bytes.count); m.u16(Layout.MHOD.location)
    m.pad(to: Layout.MHOD.header)
    return Atom(tag: "mhod", header: m.bytes, payload: n.bytes)
  }
}
