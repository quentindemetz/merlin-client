import Foundation

/// Just enough ID3v2 to put a cover in an MP3: the tag is rebuilt with its
/// frames kept as they are, except picture frames (APIC / PIC), which are
/// replaced by the given JPEG. A file without a tag gets an ID3v2.3 one.
/// A tag that can't be parsed is replaced by one holding only the picture.
public enum ID3 {
  /// The tag's own header: "ID3", version (2 bytes), flags, size (4 bytes).
  private enum Header {
    static let length = 10
    static let magic = Array("ID3".utf8)
    static let major = 3
    static let minor = 4
    static let flags = 5
    static let size = 6..<length
    /// Not a version number.
    static let invalidVersion: UInt8 = 0xFF
  }

  private enum Flag {
    static let unsynchronised: UInt8 = 0x80
    static let extendedHeader: UInt8 = 0x40
    static let footer: UInt8 = 0x10
  }

  private static let v22: UInt8 = 2, v23: UInt8 = 3, v24: UInt8 = 4

  /// The lengths of the parts of a frame's header.
  private struct FrameHeader {
    let id: Int, size: Int, total: Int
    // swiftlint:disable:next no_magic_numbers
    init(major: UInt8) { (id, size, total) = major == v22 ? (3, 3, 6) : (4, 4, 10) }
  }

  /// In a picture frame.
  private enum Picture {
    static let latin1: UInt8 = 0
    /// UTF-16 with a byte order mark, and big-endian without.
    static let utf16Encodings: Set<UInt8> = [1, 2]
    static let frontCover: UInt8 = 3
    static let minimumBody = 4
    /// v2.2: encoding, 3-letter format, type.
    static let v22Description = 5
  }

  /// "Syncsafe" sizes use 7 bits of each byte.
  private static let syncsafeBits = 7
  private static let syncsafeMask = 0x7F
  private static let sizeLength = 4

  struct Tag {
    var major: UInt8 = v23
    var frames: [[UInt8]] = [] // raw frames (header + body)
    var end = 0 // where the audio starts
  }

  /// Sets the front cover (nil removes every picture). Streams the audio, so
  /// big files are fine; `scratch` is where the new file is written before
  /// it replaces the old one.
  public static func setCover(_ jpeg: Data?, in url: URL, scratch: URL) throws {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let head = try handle.read(upToCount: Header.length) ?? Data()
    var tag = Tag()
    if let size = tagSize(head) {
      let body = [UInt8](try handle.read(upToCount: size) ?? Data())
      tag = parse(head: [UInt8](head), body: body)
    }
    tag.frames.removeAll { isPicture($0, major: tag.major) }
    if let jpeg { tag.frames.append(pictureFrame(jpeg, major: tag.major)) }

    FileManager.default.createFile(atPath: scratch.path, contents: nil)
    let out = try FileHandle(forWritingTo: scratch)
    do {
      try out.write(contentsOf: Data(serialize(tag)))
      try handle.seek(toOffset: UInt64(tag.end))
      while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        try out.write(contentsOf: chunk)
      }
      try out.close()
    } catch {
      try? out.close()
      try? FileManager.default.removeItem(at: scratch)
      throw error
    }
    _ = try FileManager.default.replaceItemAt(url, withItemAt: scratch)
  }

  /// The pictures in the file's tag (JPEG/PNG bytes), for checks.
  public static func pictures(in url: URL) -> [Data] {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? handle.close() }
    let head = (try? handle.read(upToCount: Header.length)) ?? Data()
    guard let size = tagSize(head), let body = try? handle.read(upToCount: size) else { return [] }
    let tag = parse(head: [UInt8](head), body: [UInt8](body))
    return tag.frames.filter { isPicture($0, major: tag.major) }.compactMap { pictureData($0, major: tag.major) }
  }

  // MARK: Reading

  /// The size of the tag body after the 10-byte header, if there is a tag.
  static func tagSize(_ head: Data) -> Int? {
    let h = [UInt8](head)
    guard h.count == Header.length, h.starts(with: Header.magic), h[Header.major] != Header.invalidVersion,
          h[Header.minor] != Header.invalidVersion, h[Header.size].allSatisfy({ $0 <= syncsafeMask }) else { return nil }
    return syncsafe(h[Header.size])
  }

  static func parse(head: [UInt8], body raw: [UInt8]) -> Tag {
    let major = head[Header.major], flags = head[Header.flags]
    var tag = Tag(major: major, end: Header.length + raw.count + (major == v24 && flags & Flag.footer != 0 ? Header.length : 0))
    guard (v22...v24).contains(major) else {
      tag.major = v23 // unknown version: start over
      return tag
    }
    var body = raw
    if major < v24 && flags & Flag.unsynchronised != 0 { body = deunsynchronise(body) }
    var pos = 0
    if flags & Flag.extendedHeader != 0 && major >= v23 { // extended header: dropped
      guard body.count >= sizeLength else { return tag }
      // v2.3 doesn't count the size itself.
      pos = major == v23 ? sizeLength + be(body[0..<sizeLength]) : syncsafe(body[0..<sizeLength])
    }
    let header = FrameHeader(major: major)
    var frames: [[UInt8]] = []
    while pos + header.total <= body.count {
      let id = body[pos..<pos + header.id]
      guard id.allSatisfy({ isFrameIDCharacter($0) }) else { break } // padding
      let sizeBytes = body[pos + header.id..<pos + header.id + header.size]
      let size = major == v24 ? syncsafe(sizeBytes) : be(sizeBytes)
      let end = pos + header.total + size
      guard size >= 0, end <= body.count else { return Tag(major: major, frames: [], end: tag.end) } // damaged
      frames.append(Array(body[pos..<end]))
      pos = end
    }
    tag.frames = frames
    return tag
  }

  private static func isFrameIDCharacter(_ c: UInt8) -> Bool {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(c)
  }

  static func isPicture(_ frame: [UInt8], major: UInt8) -> Bool {
    major == v22 ? frame.starts(with: Array("PIC".utf8)) : frame.starts(with: Array("APIC".utf8))
  }

  static func pictureData(_ frame: [UInt8], major: UInt8) -> Data? {
    let body = Array(frame.dropFirst(FrameHeader(major: major).total))
    guard body.count > Picture.minimumBody else { return nil }
    let utf16 = Picture.utf16Encodings.contains(body[0])
    var i: Int
    if major == v22 {
      i = Picture.v22Description
    } else {
      guard let zero = body[1...].firstIndex(of: 0) else { return nil }
      i = zero + 1 + 1 // MIME, type
    }
    // Description, terminated by one or two zero bytes.
    while i < body.count {
      if utf16 {
        if i + 1 < body.count, body[i] == 0, body[i + 1] == 0 { i += 2; break }
        i += 2
      } else {
        if body[i] == 0 { i += 1; break }
        i += 1
      }
    }
    return i <= body.count ? Data(body[i...]) : nil
  }

  // MARK: Writing

  static func pictureFrame(_ jpeg: Data, major: UInt8) -> [UInt8] {
    if major == v22 {
      // Encoding, format, type, empty description
      let body = [Picture.latin1] + Array("JPG".utf8) + [Picture.frontCover, 0] + [UInt8](jpeg)
      return Array("PIC".utf8) + toBE(body.count).suffix(FrameHeader(major: major).size) + body
    }
    let body = [Picture.latin1] + Array("image/jpeg".utf8) + [0, Picture.frontCover, 0] + [UInt8](jpeg)
    let size = major == v24 ? toSyncsafe(body.count) : toBE(body.count)
    return Array("APIC".utf8) + size + [0, 0] + body
  }

  static let padding = 512

  static func serialize(_ tag: Tag) -> [UInt8] {
    let frames = tag.frames.flatMap { $0 }
    return Header.magic + [tag.major, 0, 0] + toSyncsafe(frames.count + padding) + frames + [UInt8](repeating: 0, count: padding)
  }

  // MARK: Integers

  static func syncsafe(_ b: ArraySlice<UInt8>) -> Int { b.reduce(0) { $0 << syncsafeBits | (Int($1) & syncsafeMask) } }
  static func be(_ b: ArraySlice<UInt8>) -> Int { b.reduce(0) { $0 << Units.bitsPerByte | Int($1) } }
  static func toSyncsafe(_ n: Int) -> [UInt8] {
    (0..<sizeLength).reversed().map { UInt8(n >> ($0 * syncsafeBits) & syncsafeMask) }
  }
  static func toBE(_ n: Int) -> [UInt8] { Bytes.bigEndian(UInt32(n)) }

  /// The byte unsynchronisation puts a 0 after.
  private static let syncByte: UInt8 = 0xFF

  /// Undoes ID3v2.3 unsynchronisation (FF 00 -> FF).
  static func deunsynchronise(_ b: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(b.count)
    var i = 0
    while i < b.count {
      out.append(b[i])
      if b[i] == syncByte, i + 1 < b.count, b[i + 1] == 0 { i += 1 }
      i += 1
    }
    return out
  }
}
