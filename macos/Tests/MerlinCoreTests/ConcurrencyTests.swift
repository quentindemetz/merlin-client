import Foundation
@testable import MerlinCore
import Testing

@Suite struct ConcurrencyTests {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("merlin-concurrency-\(UUID().uuidString)")

  init() throws { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

  /// More blocking jobs than cores, each waiting for all the others: on
  /// Swift's shared pool (one thread per core) they'd never all run at once.
  @Test func blockingWorkDoesntWaitForAFreeCore() async {
    let jobs = ProcessInfo.processInfo.activeProcessorCount + 2
    let running = Locked(0)
    let met = await withTaskGroup(of: Bool.self) { group in
      for _ in 0..<jobs {
        group.addTask {
          await inBackground {
            running.mutate { $0 += 1 }
            let deadline = Date().addingTimeInterval(10)
            while running.value < jobs, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            return running.value == jobs
          }
        }
      }
      return await group.reduce(into: []) { $0.append($1) }
    }
    #expect(met == Array(repeating: true, count: jobs))
  }

  @Test func backgroundErrorsReachTheCaller() async {
    await #expect(throws: CancellationError.self) { try await inBackground { throw CancellationError() } }
  }

  @Test func concurrentMapKeepsTheOrder() {
    #expect(concurrentMap(Array(0..<200)) { $0 * 2 } == (0..<200).map { $0 * 2 })
    #expect(concurrentMap([Int]()) { $0 }.isEmpty)
  }

  @Test func settingsSavedAtOnceAreAllKept() {
    let config = Config(home: dir)
    DispatchQueue.concurrentPerform(iterations: 50) { config.saveSettings(["key\($0)": $0]) }
    let read = Config(home: dir).settings
    #expect(read.count == 50)
    #expect((0..<50).allSatisfy { read.int("key\($0)") == $0 })
  }

  // MARK: Tokens (file:// URLs stand in for Merlin's servers)

  /// A backend whose access token has expired; echo gets a line per request.
  func expiredBackend(echo: @escaping @Sendable (String) -> Void) throws -> (Backend, TokenStore) {
    let store = TokenStore(url: dir.appendingPathComponent("tokens.json"))
    store.save(["access_token": "old", "refresh_token": "r1", "expires_at": 0])
    let tokenURL = dir.appendingPathComponent("token")
    try Data(#"{"access_token": "new", "refresh_token": "r2", "expires_in": 3600}"#.utf8).write(to: tokenURL)
    try Data(#"{"id": 1}"#.utf8).write(to: dir.appendingPathComponent("thing"))
    let log = HttpLog(dir: dir.appendingPathComponent("logs"), echo: echo)
    return (Backend(tokenStore: store, httpLog: log, apiBase: URL(fileURLWithPath: dir.path, isDirectory: true), tokenURL: tokenURL), store)
  }

  @Test func requestsAtOnceRefreshTheTokenOnce() throws {
    let refreshes = Locked(0)
    let (backend, store) = try expiredBackend { line in
      if line.hasPrefix("POST") { refreshes.mutate { $0 += 1 } }
    }
    let answers = concurrentMap(Array(0..<8)) { _ in (try? backend.get("thing") as? JSONObject)?.int("id") }
    #expect(answers == Array(repeating: 1, count: 8))
    #expect(refreshes.value == 1)
    #expect(store.load()?.str("access_token") == "new")
  }

  @Test func loggingOutDuringARefreshSticks() throws {
    let current = Locked<Backend?>(nil)
    let (backend, store) = try expiredBackend { line in
      if line.hasPrefix("POST") { current.value?.logout() } // the new tokens are on their way
    }
    current.mutate { $0 = backend }
    _ = try backend.get("thing")
    #expect(!backend.isLoggedIn)
    #expect(store.load() == nil)
  }
}
