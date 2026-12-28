import Foundation

/// Conversion factors.
public enum Units {
  public static let secondsPerMinute = 60
  public static let secondsPerHour = 3600
  public static let secondsPerDay = 86_400
  public static let millisecondsPerSecond = 1000
  static let nanosecondsPerSecond = 1_000_000_000.0
  static let bytesPerMegabyte = 1_000_000
  public static let bytesPerMebibyte = 1_048_576
  static let bitsPerByte = 8
  static let hexRadix = 16
}

/// Integers as they are laid out in files and network frames: little-endian,
/// at any offset (ID3 has its own big-endian ones).
enum Bytes {
  static func load<T: FixedWidthInteger>(_ b: [UInt8], _ o: Int, as type: T.Type = T.self) -> T {
    precondition(o >= 0 && o + MemoryLayout<T>.size <= b.count, "read past the end")
    return b.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: o, as: T.self)) }
  }

  static func store<T: FixedWidthInteger>(_ b: inout [UInt8], _ o: Int, _ v: T) {
    precondition(o >= 0 && o + MemoryLayout<T>.size <= b.count, "write past the end")
    b.withUnsafeMutableBytes { $0.storeBytes(of: v.littleEndian, toByteOffset: o, as: T.self) }
  }

  static func littleEndian<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
  static func bigEndian<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.bigEndian) { Array($0) } }

  static func u16(_ b: [UInt8], _ o: Int) -> UInt16 { load(b, o) }
  static func u32(_ b: [UInt8], _ o: Int) -> UInt32 { load(b, o) }
  static func u64(_ b: [UInt8], _ o: Int) -> UInt64 { load(b, o) }
  static func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { store(&b, o, v) }
  static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { store(&b, o, v) }
  static func put64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) { store(&b, o, v) }
}

/// Appends little-endian fields, like libgpod's put32lint & co.
struct ByteWriter {
  var bytes: [UInt8] = []
  mutating func tag(_ s: String) { bytes += Array(s.utf8) }
  mutating func u8(_ v: UInt8) { bytes.append(v) }
  mutating func u16(_ v: UInt16) { bytes += Bytes.littleEndian(v) }
  mutating func u32(_ v: UInt32) { bytes += Bytes.littleEndian(v) }
  mutating func u32(_ v: Int) { u32(UInt32(v)) }
  mutating func i32(_ v: Int) { u32(UInt32(truncatingIfNeeded: v)) }
  mutating func u64(_ v: UInt64) { bytes += Bytes.littleEndian(v) }
  mutating func f32(_ v: Float) { u32(v.bitPattern) }
  mutating func zeros32(_ n: Int) { bytes += [UInt8](repeating: 0, count: MemoryLayout<UInt32>.size * n) }
  mutating func zeros16(_ n: Int) { bytes += [UInt8](repeating: 0, count: MemoryLayout<UInt16>.size * n) }
  /// Zeros up to a field's offset, or to the end of the header.
  mutating func pad(to offset: Int) {
    precondition(offset >= bytes.count, "already past \(offset)")
    bytes += [UInt8](repeating: 0, count: offset - bytes.count)
  }
}
