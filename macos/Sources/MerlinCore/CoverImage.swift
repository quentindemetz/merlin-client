import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Cover pictures: the library keeps one JPEG per track or folder, at most
/// `librarySize` pixels on its longest side (enough for an iPod classic);
/// the speaker gets 128x128 crops made from those at sync time.
public enum CoverImage {
  public static let librarySize = 600

  public static func isImage(_ url: URL) -> Bool {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
    return CGImageSourceGetCount(src) > 0
  }

  /// Any image file -> JPEG no bigger than maxPixels, aspect kept.
  public static func normalize(_ src: URL, to dest: URL, maxPixels: Int = librarySize) throws {
    guard let source = CGImageSourceCreateWithURL(src as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
      throw MerlinError("\(src.lastPathComponent) is not an image")
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixels,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      throw MerlinError("can't read the image \(src.lastPathComponent)")
    }
    try writeJPEG(flatten(image, width: image.width, height: image.height, fill: false), to: dest)
  }

  /// A size x size crop filling the square (what the speaker shows).
  public static func square(_ src: URL, to dest: URL, size: Int = Media.coverSize) throws {
    guard let source = CGImageSourceCreateWithURL(src as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
      throw MerlinError("can't read the image \(src.lastPathComponent)")
    }
    try writeSpeakerJPEG(flatten(image, width: size, height: size, fill: true), to: dest)
  }

  /// How far apart, per colour component (0 to 255), covers that look the
  /// same can be.
  private static let sameThreshold = 6.0

  /// The badge with a track's number, relative to the cover's side.
  private enum Badge {
    static let diameter = 0.47
    static let margin = 0.04
    static let opacity = 0.72
    static let ringOpacity = 0.9
    static let ringWidth = 0.015625 // 1/64
    /// Around the number, relative to the badge.
    static let inset = 0.2
    static let longInset = 0.14
    /// Numbers longer than this get the smaller inset.
    static let shortDigits = 2
  }

  /// Whether two covers show the same picture: compared on 16x16
  /// thumbnails, so re-encoded copies of the same art still match.
  public static func looksSame(_ a: URL, _ b: URL) -> Bool {
    guard let x = fingerprint(a), let y = fingerprint(b), x.count == y.count else { return false }
    let diff = zip(x, y).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
    return Double(diff) / Double(x.count) <= sameThreshold
  }

  static func fingerprint(_ url: URL, side: Int = 16) -> [UInt8]? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let ctx = RGBA.context(width: side, height: side, packed: true) else { return nil }
    ctx.interpolationQuality = .medium
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
    guard let data = ctx.data else { return nil }
    let bytes = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: side * side * RGBA.bytesPerPixel)
    return bytes.enumerated().filter { $0.offset % RGBA.bytesPerPixel != RGBA.alphaOffset }.map(\.element)
  }

  /// Puts `number` on the cover, in a round badge at the bottom right
  /// (tracks of an album sharing its art stay apart on the speaker).
  public static func addNumber(_ number: Int, to url: URL) throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
      throw MerlinError("can't read the image \(url.lastPathComponent)")
    }
    let w = image.width, h = image.height
    guard let ctx = RGBA.context(width: w, height: h) else {
      throw MerlinError("can't draw the cover")
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let side = Double(min(w, h)), d = side * Badge.diameter, margin = side * Badge.margin
    let circle = CGRect(x: Double(w) - d - margin, y: margin, width: d, height: d) // CG's origin is bottom left
    ctx.setFillColor(CGColor(gray: 0, alpha: Badge.opacity))
    ctx.fillEllipse(in: circle)
    ctx.setStrokeColor(CGColor(gray: 1, alpha: Badge.ringOpacity))
    let ring = side * Badge.ringWidth
    ctx.setLineWidth(max(1, ring))
    ctx.strokeEllipse(in: circle.insetBy(dx: ring / 2, dy: ring / 2))
    let text = String(number)
    let box = circle.insetBy(dx: d * (text.count > Badge.shortDigits ? Badge.longInset : Badge.inset), dy: d * Badge.inset)
    Media.drawFitted(text, in: ctx, box: box)
    guard let out = ctx.makeImage() else { throw MerlinError("can't draw the cover") }
    try writeSpeakerJPEG(out, to: url)
  }

  /// A cover for the speaker. Its screen shows 16-bit colour (RGB565): the
  /// firmware's LVGL drops the low bits (5 for red and blue, 6 for green).
  /// A colour near the edge of one of those steps flips to the next with the
  /// slightest JPEG noise, so flat areas and edges speckle on the speaker. So
  /// every colour is moved to the middle of its step (which the screen
  /// can't tell apart from the original) and saved at quality 1.0, which is
  /// also the only quality where ImageIO keeps full colour resolution (4:4:4).
  /// About 0.5% of pixels still flip, against 15-19% for a quality 0.95 file.
  static func writeSpeakerJPEG(_ image: CGImage, to dest: URL) throws {
    try writeJPEG(snappedToRGB565(image), to: dest, quality: 1.0)
  }

  /// Each channel moved to the middle of its RGB565 step: red and blue to
  /// 8k + 4, green to 4k + 2.
  static func snappedToRGB565(_ image: CGImage) throws -> CGImage {
    let w = image.width, h = image.height
    guard let ctx = RGBA.context(width: w, height: h, packed: true),
          let data = ctx.data else {
      throw MerlinError("can't draw the cover")
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let px = data.assumingMemoryBound(to: UInt8.self)
    for i in stride(from: 0, to: w * h * RGBA.bytesPerPixel, by: RGBA.bytesPerPixel) {
      px[i] = Self.snap(px[i], bits: RGB565.redBits)
      px[i + 1] = Self.snap(px[i + 1], bits: RGB565.greenBits)
      px[i + 2] = Self.snap(px[i + 2], bits: RGB565.blueBits)
    }
    guard let out = ctx.makeImage() else { throw MerlinError("can't draw the cover") }
    return out
  }

  static func snap(_ v: UInt8, bits: Int) -> UInt8 {
    let step = 1 << (RGBA.bitsPerComponent - bits)
    return UInt8(min(Int(v) / step * step + step / 2, RGBA.maxComponent))
  }

  /// Draws on an opaque sRGB canvas (no alpha in JPEGs; transparent PNGs
  /// get a white background).
  static func flatten(_ image: CGImage, width: Int, height: Int, fill: Bool) throws -> CGImage {
    guard let ctx = RGBA.context(width: width, height: height) else {
      throw MerlinError("can't draw the cover")
    }
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.interpolationQuality = .high
    var rect = CGRect(x: 0, y: 0, width: width, height: height)
    if fill {
      let scale = max(Double(width) / Double(image.width), Double(height) / Double(image.height))
      let w = Double(image.width) * scale, h = Double(image.height) * scale
      rect = CGRect(x: (Double(width) - w) / 2, y: (Double(height) - h) / 2, width: w, height: h)
    }
    ctx.draw(image, in: rect)
    guard let out = ctx.makeImage() else { throw MerlinError("can't draw the cover") }
    return out
  }

  static func writeJPEG(_ image: CGImage, to dest: URL, quality: Double = 0.9) throws {
    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let out = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw MerlinError("can't write \(dest.lastPathComponent)")
    }
    CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw MerlinError("can't write \(dest.lastPathComponent)") }
  }
}
