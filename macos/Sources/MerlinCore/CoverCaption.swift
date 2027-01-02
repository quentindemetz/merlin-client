import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// An album's name and artist, drawn in a dark band at the bottom of its
/// speaker cover: the speaker shows pictures only.
enum CoverCaption {
  // All relative to the cover's side.
  private static let margin = 0.04
  private static let bandOpacity = 0.72
  /// The name takes the biggest size at which it fits these limits.
  private static let maxTitleSize = 0.15
  private static let minTitleSize = 0.09
  private static let sizeStep = 0.005
  private static let maxTitleHeight = 0.36
  private static let maxTitleLines = 3
  private static let artistSize = 0.085
  private static let artistOpacity = 0.85

  /// Draws the caption on the cover at `url`. What's too long is cut: the
  /// name in the middle of its last line, as its end often tells volumes
  /// apart ("... (vol. 2)"), the artist at the end.
  static func add(title: String, artist: String?, to url: URL) throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
      throw MerlinError("can't read the image \(url.lastPathComponent)")
    }
    guard let ctx = RGBA.context(width: image.width, height: image.height) else { throw MerlinError("can't draw the cover") }
    let cover = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    ctx.draw(image, in: cover)

    let side = min(cover.width, cover.height), pad = side * margin
    let width = cover.width - 2 * pad
    let name = titleLines(oneLine(title), side: side, width: width)
    let by = artist.map(oneLine).flatMap { $0.isEmpty ? nil : line($0, size: side * artistSize, width: width, cut: .end) }
    let height = (name + [by].compactMap { $0 }).reduce(0) { $0 + lineHeight($1) } + 2 * pad

    ctx.setFillColor(CGColor(gray: 0, alpha: bandOpacity))
    ctx.fill(CGRect(x: 0, y: 0, width: cover.width, height: height))
    var top = height - pad // CG's origin is bottom left
    for l in name { top = draw(l, in: ctx, top: top, width: cover.width) }
    if let by {
      ctx.setAlpha(artistOpacity)
      _ = draw(by, in: ctx, top: top, width: cover.width)
    }
    guard let out = ctx.makeImage() else { throw MerlinError("can't draw the cover") }
    try CoverImage.writeSpeakerJPEG(out, to: url)
  }

  private static func oneLine(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

  private static func titleLines(_ title: String, side: Double, width: Double) -> [CTLine] {
    for size in stride(from: maxTitleSize, to: minTitleSize, by: -sizeStep) {
      let wordsFit = title.split(separator: " ").allSatisfy {
        lineWidth(CTLineCreateWithAttributedString(Media.attributed(String($0), side * size))) <= width
      }
      guard wordsFit, let lines = wrap(title, size: side * size, width: width) else { continue }
      if lines.reduce(0, { $0 + lineHeight($1) }) <= side * maxTitleHeight { return lines }
    }
    return wrap(title, size: side * minTitleSize, width: width, cut: true) ?? []
  }

  /// The text in at most maxTitleLines lines; if it needs more, nil, or with
  /// `cut` the last one shortened.
  private static func wrap(_ text: String, size: Double, width: Double, cut: Bool = false) -> [CTLine]? {
    let string = Media.attributed(text, size)
    let setter = CTTypesetterCreateWithAttributedString(string)
    var lines: [CTLine] = [], start = 0
    while start < string.length {
      let count = max(1, CTTypesetterSuggestLineBreak(setter, start, width))
      if lines.count == maxTitleLines - 1, start + count < string.length {
        guard cut else { return nil }
        let rest = (text as NSString).substring(from: start)
        return lines + [line(rest, size: size, width: width, cut: .middle)]
      }
      lines.append(CTTypesetterCreateLine(setter, CFRange(location: start, length: count)))
      start += count
    }
    return lines
  }

  private static func line(_ text: String, size: Double, width: Double, cut: CTLineTruncationType) -> CTLine {
    let whole = CTLineCreateWithAttributedString(Media.attributed(text, size))
    let ellipsis = CTLineCreateWithAttributedString(Media.attributed("…", size))
    return CTLineCreateTruncatedLine(whole, width, cut, ellipsis) ?? whole
  }

  /// Without the space a wrapped line ends with.
  private static func lineWidth(_ line: CTLine) -> Double {
    CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
  }

  private static func metrics(_ line: CTLine) -> (ascent: CGFloat, descent: CGFloat) {
    var ascent: CGFloat = 0, descent: CGFloat = 0
    CTLineGetTypographicBounds(line, &ascent, &descent, nil)
    return (ascent, descent)
  }

  private static func lineHeight(_ line: CTLine) -> Double {
    let m = metrics(line)
    return ceil(m.ascent + m.descent)
  }

  /// Centered; returns the top of the next line.
  private static func draw(_ line: CTLine, in ctx: CGContext, top: Double, width: Double) -> Double {
    ctx.textPosition = CGPoint(x: (width - lineWidth(line)) / 2, y: top - metrics(line).ascent)
    CTLineDraw(line, ctx)
    return top - lineHeight(line)
  }
}
