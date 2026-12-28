import Foundation
import os

/// Runs blocking work (network calls, files, processes) on a Dispatch thread
/// and waits for it without blocking. Not `Task.detached`: that runs on
/// Swift's shared pool, which has one thread per core, so a few blocking calls
/// there hold up every other task of the app.
public func inBackground<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
  try await withCheckedThrowingContinuation { continuation in
    DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
  }
}

/// The same, for work that can't fail.
public func inBackground<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
  await withCheckedContinuation { continuation in
    DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
  }
}

/// Transforms the items several at a time, and returns the results in the
/// items' order. Blocking: run it off the main thread.
public func concurrentMap<Item: Sendable, T: Sendable>(_ items: [Item], _ transform: @Sendable (Item) -> T) -> [T] {
  let results = OSAllocatedUnfairLock<[Int: T]>(initialState: [:])
  DispatchQueue.concurrentPerform(iterations: items.count) { i in
    let result = transform(items[i])
    results.withLock { $0[i] = result }
  }
  let done = results.withLock { $0 }
  return items.indices.compactMap { done[$0] }
}
