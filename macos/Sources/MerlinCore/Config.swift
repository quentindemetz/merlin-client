import Foundation
import os

/// Local state: ~/.config/merlin by default (override with $MERLIN_HOME):
/// login, selected speaker, settings, logs, pending reports and caches.
public final class Config: Sendable {
  public let home: URL
  /// config.json's content, once read.
  private let cachedSettings = OSAllocatedUnfairLock<JSONObject?>(initialState: nil)

  public init(home: URL? = nil) {
    if let home {
      self.home = home
    } else if let env = ProcessInfo.processInfo.environment["MERLIN_HOME"], !env.isEmpty {
      self.home = URL(fileURLWithPath: env)
    } else {
      self.home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/merlin")
    }
  }

  public var settingID: String? {
    get { settings.id("setting_id") }
    set { saveSettings(["setting_id": newValue ?? NSNull()]) }
  }

  public var tokenStore: TokenStore { TokenStore(url: home.appendingPathComponent("tokens.json")) }
  public var cacheDir: URL { home.appendingPathComponent("cache") }
  public var ipodsDir: URL { home.appendingPathComponent("ipods") }
  public var logDir: URL { home.appendingPathComponent("logs") }
  public var isolationStateURL: URL { home.appendingPathComponent("isolation.json") }

  public var settings: JSONObject {
    cachedSettings.withLock { load(&$0) }
  }

  private func load(_ cached: inout JSONObject?) -> JSONObject {
    if let cached { return cached }
    let url = home.appendingPathComponent("config.json")
    let parsed = (try? Data(contentsOf: url)).flatMap { try? JSON.parse($0) as? JSONObject } ?? [:]
    cached = parsed
    return parsed
  }

  public func saveSettings(_ values: JSONObject) {
    // Merged under the lock, so two saves at once both count.
    cachedSettings.withLock { cached in
      let merged = load(&cached).merging(values) { _, new in new }
      cached = merged
      try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      try? JSON.data(merged, pretty: true).write(to: home.appendingPathComponent("config.json"), options: .atomic)
    }
  }
}

/// Persists OAuth tokens (never the password) in a 0600 JSON file.
public struct TokenStore: Sendable {
  public let url: URL

  public func load() -> JSONObject? {
    (try? Data(contentsOf: url)).flatMap { try? JSON.parse($0) as? JSONObject }
  }

  public func save(_ tokens: JSONObject?) {
    guard let tokens else {
      try? FileManager.default.removeItem(at: url)
      return
    }
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard let data = try? JSON.data(tokens, pretty: true) else { return }
    FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
  }
}
