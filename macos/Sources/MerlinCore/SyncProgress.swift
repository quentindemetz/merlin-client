import Foundation

/// What a sync goes through, in order.
public enum SyncStep: Int, CaseIterable, Sendable {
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

/// Where a sync stands, step by step.
public struct SyncProgress: Equatable, Sendable {
  public enum Status: Equatable, Sendable { case waiting, running, done, failed, stopped }

  public struct Step: Equatable, Sendable, Identifiable {
    public let id: SyncStep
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

  public private(set) var steps = SyncStep.allCases.map { Step(id: $0) }
  /// A hitch being dealt with (the speaker stopped answering).
  public internal(set) var notice: String?

  public init() {}

  /// A step by name.
  public internal(set) subscript(_ step: SyncStep) -> Step {
    get { steps[step.rawValue] }
    set { steps[step.rawValue] = newValue }
  }

  public var running: Step? { steps.first { $0.status == .running } }

  /// Time left for the whole transfer, once it's known what has to be sent.
  public var secondsLeft: Double? {
    guard self[.check].status == .done, let left = [self[.artwork], self[.audio]].reduce(nil as Double?, { sum, step in
      step.status == .done ? sum ?? 0 : step.secondsLeft.map { (sum ?? 0) + $0 } ?? sum
    }) else { return nil }
    let playlist = self[.playlist]
    return playlist.status == .waiting ? left + (playlist.expectedSeconds ?? 0) : nil
  }

  /// Starts a step: those before it are over. Going back to a step (the
  /// speaker missed files) starts the next ones afresh too.
  mutating func begin(_ step: SyncStep) {
    for i in steps.indices {
      if i < step.rawValue {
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

  mutating func complete(_ step: SyncStep, _ summary: String? = nil, warning: Bool = false) {
    self[step].status = .done
    self[step].summary = summary
    self[step].hasWarning = warning
    self[step].current = nil
    self[step].secondsLeft = nil
    notice = nil
  }

  /// The running step ends there.
  mutating func stop(_ status: Status) {
    for i in steps.indices where steps[i].status == .running {
      steps[i].status = status
      steps[i].secondsLeft = nil
    }
    notice = nil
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

  var secondsLeft: Double { costLeft * (spent + Self.priorWeight) / (costDone + Self.priorWeight) }
}

/// "1 track", "12 tracks".
public func counted(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
