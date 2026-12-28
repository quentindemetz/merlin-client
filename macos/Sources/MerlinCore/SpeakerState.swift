import CryptoKit
import Foundation

/// The files a speaker holds as far as this Mac knows: what earlier syncs
/// put (or found) there. Asking the speaker about each file takes it about
/// 0.2 s, minutes for a whole library, so files known to be there are taken
/// as such. If the speaker then misses one, it refuses the playlist and Sync
/// starts over, checking everything.
struct SpeakerState: Codable, Equatable {
  var cardSize: UInt32
  /// File name -> SHA-256 of its content (hex).
  var files: [String: String] = [:]

  static func url(_ cacheDir: URL, mac: String) -> URL {
    let name = mac.filter { $0.isLetter || $0.isNumber }
    return cacheDir.appendingPathComponent("speaker_state-\(name).json")
  }

  /// Another card size means another (or a reformatted) card: nothing is known.
  static func load(_ url: URL, cardSize: UInt32) -> SpeakerState {
    guard let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(SpeakerState.self, from: data),
          s.cardSize == cardSize else { return SpeakerState(cardSize: cardSize) }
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
