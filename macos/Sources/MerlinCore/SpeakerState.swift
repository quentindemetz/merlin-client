import CryptoKit
import Foundation

/// The files a speaker holds as far as this Mac knows: what earlier syncs
/// put (or found) there. Asking the speaker about each file takes it about
/// 0.2 s, minutes for a whole library, so files known to be there are taken
/// as such. If the speaker then misses one, it refuses the playlist and Sync
/// starts over, checking everything.
///
/// Files it holds that aren't known yet are recognised by name and size: names
/// are unique ids, and a new cover or tag changes the size. Comparing contents
/// takes the speaker about 1 s per 1.6 MB, so that's for `doubtful` files.
struct SpeakerState: Codable, Equatable {
  var cardSize: UInt32
  /// File name -> SHA-256 of its content (hex).
  var files: [String: String] = [:]

  /// How long it last took to rebuild its library.
  var playlistSeconds: Double?

  /// Recorded in place of the hash when what the speaker holds is unsure (an
  /// upload that didn't finish): only comparing contents settles it.
  static let unsure = ""

  /// Whether the size isn't enough to tell that the speaker has this content:
  /// something else was sent under that name.
  func isDoubtful(_ name: String, sha256: String) -> Bool {
    files[name].map { $0 != sha256 } ?? false
  }

  static func url(_ cacheDir: URL, mac: String) -> URL {
    let name = mac.filter { $0.isLetter || $0.isNumber }
    return cacheDir.appendingPathComponent("speaker_state-\(name).json")
  }

  /// Another card size means another (or a reformatted) card: nothing is known.
  static func load(_ url: URL, cardSize: UInt32) -> SpeakerState {
    guard let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(SpeakerState.self, from: data),
      s.cardSize == cardSize
    else { return SpeakerState(cardSize: cardSize) }
    return s
  }

  func save(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(self).write(to: url, options: .atomic)
  }

  static func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
