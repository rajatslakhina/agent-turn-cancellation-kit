import Synchronization

/// Why a turn stopped.
///
/// The reason is recorded *before* the turn's task is cancelled, so code that later observes
/// cancellation can tell a user's tap from a deadline or a superseding prompt. The first reason
/// recorded wins: a deadline that fires after the user tapped Stop does not overwrite it.
public enum StopReason: String, Sendable, Codable, Equatable, CaseIterable {
    /// The user tapped Stop.
    case userStopped
    /// The user sent a new prompt while this turn was still running.
    case superseded
    /// The turn ran past `AgentSession.Configuration.turnDeadline`.
    case turnDeadline
    /// `AgentSession.close()` was called.
    case sessionClosed
}

extension StopReason {
    /// How a stop is described to the model. `nil` means the reason is not known.
    static func phrase(_ reason: StopReason?) -> String {
        switch reason {
        case .userStopped: return "the user stopped the turn"
        case .superseded: return "the user sent a new message, which replaced this turn"
        case .turnDeadline: return "the turn reached its time limit"
        case .sessionClosed: return "the conversation was closed"
        case nil: return "the turn was stopped"
        }
    }
}

/// Identifies one user turn inside one session. Turn numbers start at 1 and only grow.
public struct TurnID: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public let rawValue: UInt64
    public init(_ rawValue: UInt64) { self.rawValue = rawValue }
    public static func < (lhs: TurnID, rhs: TurnID) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { "turn-\(rawValue)" }
}

/// How a turn ended.
public enum TurnOutcome: Sendable, Codable, Equatable {
    case completed
    case stopped(StopReason)
    case failed(String)
}

/// What a running turn reports, in order, on `TurnHandle.events`. `.ended` is always the last event.
public enum TurnEvent: Sendable, Equatable {
    /// The turn's task began running (after any previous turn finished draining).
    case started
    case textDelta(String)
    case toolStarted(ToolCall, ToolEffect)
    /// The tool passed its point of no return (`ToolContext.commit()` returned).
    case toolCommitted(ToolCall)
    case toolFinished(ToolCall, ToolOutcome)
    case stopRequested(StopReason)
    case ended(TurnOutcome)
}

/// The one clock operation the library needs. Injected so tests can drive time by hand.
public protocol TurnClock: Sendable {
    func sleep(for duration: Duration) async throws
}

/// `ContinuousClock`, behind `TurnClock`. Durations are clamped to 1 ms ... 1 h first:
/// `ContinuousClock.sleep` traps on durations too large to represent in nanoseconds.
public struct SystemTurnClock: TurnClock {
    public init() {}
    public func sleep(for duration: Duration) async throws {
        try await ContinuousClock().sleep(for: Limits.clamp(duration))
    }
}

/// Bounds applied to every caller-supplied number, so no configuration can trap or grow without limit.
enum Limits {
    static let shortestDuration: Duration = .milliseconds(1)
    static let longestDuration: Duration = .seconds(3_600)

    /// Clamps to [1 ms, 1 h]. Any two clamped durations sum to at most 2 h, far from `Duration`'s range.
    static func clamp(_ duration: Duration) -> Duration {
        min(max(duration, shortestDuration), longestDuration)
    }

    static func atLeastOne(_ value: Int) -> Int { max(1, value) }

    /// Clamps a caller-supplied count to `1 ... ceiling`.
    static func count(_ value: Int, ceiling: Int) -> Int { min(max(1, value), ceiling) }
}

extension UInt64 {
    /// `self + 1`, stopping at `.max` instead of trapping.
    var incrementedSaturating: UInt64 { self == .max ? .max : self + 1 }
}

extension Int {
    /// `self + other`, clamped to `Int.min ... Int.max` instead of trapping (`Int` is 32-bit on some platforms).
    func addingSaturating(_ other: Int) -> Int {
        let (result, overflow) = addingReportingOverflow(other)
        guard overflow else { return result }
        return other > 0 ? .max : .min
    }
}

/// Write-once stop reason shared between the session (writer) and the turn (reader).
final class StopFlag: Sendable {
    private let state = Mutex<StopReason?>(nil)

    /// Records `reason` if no reason was recorded yet. Returns `true` if this call recorded it.
    func request(_ reason: StopReason) -> Bool {
        state.withLock { current in
            guard current == nil else { return false }
            current = reason
            return true
        }
    }

    var reason: StopReason? { state.withLock { $0 } }
}
