import CoreGraphics

/// 8-bit RGBA bitmaps, as Core Graphics draws them.
enum RGBA {
  static let bytesPerPixel = 4
  static let alphaOffset = 3
  static let bitsPerComponent = 8
  static let maxComponent = 255

  /// An opaque sRGB canvas (rows as long as Core Graphics likes unless packed).
  static func context(width: Int, height: Int, packed: Bool = false) -> CGContext? {
    guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent,
              bytesPerRow: packed ? width * bytesPerPixel : 0, space: sRGB,
              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
  }
}

/// The 16-bit colour of the iPod's and the speaker's screens.
enum RGB565 {
  static let redBits = 5
  static let greenBits = 6
  static let blueBits = 5
  static let bytesPerPixel = 2

  static func pack(red: UInt8, green: UInt8, blue: UInt8) -> UInt16 {
    UInt16(top(red, redBits)) << (greenBits + blueBits) | UInt16(top(green, greenBits)) << blueBits | UInt16(top(blue, blueBits))
  }

  private static func top(_ v: UInt8, _ bits: Int) -> UInt8 { v >> (RGBA.bitsPerComponent - bits) }
}
