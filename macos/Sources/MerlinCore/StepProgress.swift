import Foundation

/// What a sync with the speaker goes through, in order.
public enum SyncStep: CaseIterable, Sendable {
  /// Ask Merlin for a plan, convert and download what's needed.
  case prepare
  /// Join the speaker's Wi-Fi.
  case connect
  /// Look up which files the speaker already has.
  case check
  case artwork
  case audio
  /// The speaker rebuilds its library, then gets its settings.
  case playlist
  /// Back to the usual network, and the report to Merlin.
  case finish
}

/// What a copy to an iPod goes through, in order.
public enum IPodStep: CaseIterable, Sendable {
  /// Convert what the iPod can't play.
  case prepare
  /// Look up which files the iPod already has.
  case check
  case audio
  case artwork
  /// Write the iPod's music database.
  case database
  /// Delete files no longer used, and flush the disk.
  case cleanup

  public static let copying = allCases
  public static let removing = [database, cleanup]
}

public typealias SyncProgress = StepProgress<SyncStep>
public typealias IPodProgress = StepProgress<IPodStep>

/// Where a transfer stands, step by step.
public struct StepProgress<ID: Hashable & CaseIterable & Sendable>: Equatable, Sendable {
  public enum Status: Equatable, Sendable { case waiting, running, done, failed, stopped }

  public struct Step: Equatable, Sendable, Identifiable {
    public let id: ID
    public internal(set) var status = Status.waiting
    public internal(set) var filesDone = 0
    public internal(set) var filesTotal = 0
    /// Bytes of the files done so far, plus what was sent of the current one.
    public internal(set) var bytesDone = 0
    public internal(set) var bytesTotal = 0
    /// What is being handled: a track's title and artist, usually.
    public internal(set) var current: String?
    /// Estimated for a running step, and for a waiting one when it's known.
    public internal(set) var secondsLeft: Double?
    /// For a step whose progress can't be followed: when it started, and how
    /// long it took last time.
    public internal(set) var startedAt: Date?
    public internal(set) var expectedSeconds: Double?
    /// How it went, once done.
    public internal(set) var summary: String?
    /// The summary tells of something that went wrong.
    public internal(set) var hasWarning = false

    /// 0 to 1; nil when there's no telling.
    public var fraction: Double? {
      if bytesTotal > 0 { return min(Double(bytesDone) / Double(bytesTotal), 1) }
      return filesTotal > 0 ? min(Double(filesDone) / Double(filesTotal), 1) : nil
    }
  }

  public private(set) var steps: [Step]
  /// A hitch being dealt with (the speaker stopped answering).
  public internal(set) var notice: String?

  public init(_ steps: [ID] = Array(ID.allCases)) { self.steps = steps.map { Step(id: $0) } }

  /// A step by name.
  public internal(set) subscript(_ step: ID) -> Step {
    get { steps[index(step)] }
    set { steps[index(step)] = newValue }
  }

  private func index(_ step: ID) -> Int {
    guard let i = steps.firstIndex(where: { $0.id == step }) else { preconditionFailure("\(step) isn't part of this transfer") }
    return i
  }

  public var running: Step? { steps.first { $0.status == .running } }

  /// Time left for several steps together: nil until something is known.
  func secondsLeft(_ ids: [ID]) -> Double? {
    let left = ids.map { self[$0] }.filter { $0.status != .done }
    guard left.contains(where: { $0.secondsLeft != nil }) else { return nil }
    return left.reduce(0) { $0 + ($1.secondsLeft ?? 0) }
  }

  /// Starts a step: those before it are over. Going back to a step (the
  /// speaker missed files) starts the next ones afresh too.
  mutating func begin(_ step: ID) {
    let start = index(step)
    for i in steps.indices {
      if i < start {
        if steps[i].status == .running { steps[i].status = .done }
      } else {
        let expected = steps[i].expectedSeconds
        steps[i] = Step(id: steps[i].id)
        steps[i].expectedSeconds = expected
      }
    }
    self[step].status = .running
    self[step].startedAt = Date()
    notice = nil
  }

  mutating func complete(_ step: ID, _ summary: String? = nil, warning: Bool = false) {
    self[step].status = .done
    self[step].summary = summary
    self[step].hasWarning = warning
    self[step].current = nil
    self[step].secondsLeft = nil
    notice = nil
  }

  /// The running step ends there, and the next ones won't happen.
  mutating func stop(_ status: Status) {
    for i in steps.indices where steps[i].status == .running || steps[i].status == .waiting {
      if steps[i].status == .running { steps[i].status = status }
      steps[i].secondsLeft = nil
      steps[i].expectedSeconds = nil
    }
    notice = nil
  }
}

extension SyncProgress {
  /// Time left for the whole transfer, once it's known what has to be sent.
  public var secondsLeft: Double? {
    guard self[.check].status == .done, self[.playlist].status == .waiting else { return nil }
    return secondsLeft([.artwork, .audio]).map { $0 + (self[.playlist].expectedSeconds ?? 0) }
  }
}

extension IPodProgress {
  public var secondsLeft: Double? {
    // Removing has no such steps.
    guard steps.contains(where: { $0.id == .check && $0.status == .done }) else { return nil }
    return secondsLeft([.audio, .artwork])
  }
}

/// Time left for jobs whose relative costs are known: the actual pace so far,
/// starting from the expected one.
struct PaceEstimator {
  /// How many seconds' worth of evidence the expected pace is.
  private static let priorWeight = 2.0

  private(set) var costLeft: Double
  private var costDone = 0.0, spent = 0.0

  /// total: the expected time for everything, in seconds.
  init(total: Double) { costLeft = total }

  mutating func record(cost: Double, seconds: Double) {
    costLeft = max(costLeft - cost, 0)
    costDone += cost
    spent += seconds
  }

  var secondsLeft: Double { secondsLeft(doing: 0) }

  /// The same with part of the current job done: that much of its cost.
  func secondsLeft(doing cost: Double) -> Double { max(costLeft - cost, 0) * (spent + Self.priorWeight) / (costDone + Self.priorWeight) }
}

/// How a track is called on screen: its title, and its artist if known.
func trackLabel(_ title: String?, _ artist: String?) -> String {
  guard let title, !title.isEmpty else { return "Untitled" }
  guard let artist, !artist.isEmpty, artist != title else { return title }
  return "\(title) · \(artist)"
}

/// "1 track", "12 tracks".
public func counted(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
