/// Everything a session has said and done, including turns that were stopped half-way.
///
/// A stopped turn is kept, not thrown away: its partial text and every tool call it started are
/// recorded, so the next request tells the model exactly what did and did not happen. A transcript
/// is `Codable`; `AgentSession(…, restoring:)` resumes from one.
public struct Transcript: Sendable, Codable, Equatable {
    public private(set) var turns: [TurnRecord] = []

    public init() {}

    /// Appends `record`, then drops the oldest turns beyond `limit` (at least one turn is kept).
    /// Each turn is self-contained (its `tool_use` and `tool_result` blocks never span turns), so
    /// dropping whole turns from the front keeps the wire history valid.
    mutating func append(_ record: TurnRecord, retainingAtMost limit: Int) {
        turns.append(record)
        let overflow = turns.count - Limits.atLeastOne(limit)
        if overflow > 0 { turns.removeFirst(overflow) }
    }

    /// The Messages-API-shaped history the next request would carry.
    public var wireMessages: [WireMessage] { WireFormat.messages(for: turns) }

    /// Real-world effects an app may need to surface, reconcile or compensate: calls that completed after
    /// a stop, and calls whose outcome is unknown (including those recovered after the app was terminated).
    public var effectsNeedingAttention: [EffectNeedingAttention] {
        turns.flatMap { turn in
            turn.iterations.flatMap { iteration in
                iteration.toolCalls.compactMap { call -> EffectNeedingAttention? in
                    let outcome = iteration.outcome(for: call)
                    switch outcome {
                    case .completedAfterStop, .outcomeUnknown:
                        return EffectNeedingAttention(turn: turn.id, call: call, outcome: outcome)
                    default:
                        return nil
                    }
                }
            }
        }
    }

    /// The transcript as it must be read after the app was terminated mid-turn (a checkpoint written by
    /// `AgentSession` while a turn was running). Every unfinished turn is marked failed, and every call
    /// without a result gets an honest one: `.outcomeUnknown` if it had committed, otherwise `.skipped`.
    public func recoveringUnfinishedTurns() -> Transcript {
        var recovered = self
        for turnIndex in recovered.turns.indices where recovered.turns[turnIndex].outcome == nil {
            for iterationIndex in recovered.turns[turnIndex].iterations.indices {
                var iteration = recovered.turns[turnIndex].iterations[iterationIndex]
                for call in iteration.toolCalls where iteration.results[call.id] == nil {
                    iteration.results[call.id] = Self.recoveredOutcome(for: call, in: iteration)
                }
                recovered.turns[turnIndex].iterations[iterationIndex] = iteration
            }
            recovered.turns[turnIndex].outcome = .failed("the app stopped before this turn finished")
        }
        return recovered
    }

    private static func recoveredOutcome(for call: ToolCall, in iteration: IterationRecord) -> ToolOutcome {
        guard let key = iteration.dispatched[call.id] else {
            return .skipped(reason: "the app stopped before this tool was called.")
        }
        if iteration.committed.contains(call.id) { return .outcomeUnknown(idempotencyKey: key) }
        return .skipped(reason: "the app stopped while this tool was running, before any point of no return. "
            + "If it writes data, check for a write with idempotency key \(key) before retrying.")
    }
}

/// A tool call whose real-world effect needs the app's attention. See `Transcript.effectsNeedingAttention`.
public struct EffectNeedingAttention: Sendable, Equatable {
    public let turn: TurnID
    public let call: ToolCall
    public let outcome: ToolOutcome
}

/// One user turn: the prompt, every model iteration it ran, and how it ended.
public struct TurnRecord: Sendable, Codable, Equatable, Identifiable {
    public let id: TurnID
    public let prompt: String
    public internal(set) var iterations: [IterationRecord] = []
    /// `nil` only while the turn is still running (or in a checkpoint written while it was running).
    public internal(set) var outcome: TurnOutcome?

    public init(id: TurnID, prompt: String, iterations: [IterationRecord] = [], outcome: TurnOutcome? = nil) {
        self.id = id
        self.prompt = prompt
        self.iterations = iterations
        self.outcome = outcome
    }
}

/// One model response inside a turn, plus the results of the tools it asked for.
public struct IterationRecord: Sendable, Codable, Equatable {
    /// The assistant text received so far (all of it, if the response ended normally).
    public internal(set) var text: String = ""
    /// `true` if a stop cut the response off before the model's `.end` event.
    public internal(set) var interrupted: Bool = false
    public internal(set) var toolCalls: [ToolCall] = []
    /// Keyed by `ToolCall.id`. A call with no entry was never dispatched; see `outcome(for:)`.
    public internal(set) var results: [String: ToolOutcome] = [:]
    /// Calls that were handed to their tool, with the idempotency key each one used.
    public internal(set) var dispatched: [String: String] = [:]
    /// Calls that passed their point of no return while still running. Set in the checkpoint written at the
    /// commit moment; `Transcript.recoveringUnfinishedTurns()` turns such a call into `.outcomeUnknown`.
    public internal(set) var committed: Set<String> = []

    public init(
        text: String = "", interrupted: Bool = false,
        toolCalls: [ToolCall] = [], results: [String: ToolOutcome] = [:],
        dispatched: [String: String] = [:], committed: Set<String> = []
    ) {
        self.text = text
        self.interrupted = interrupted
        self.toolCalls = toolCalls
        self.results = results
        self.dispatched = dispatched
        self.committed = committed
    }

    /// The recorded outcome, or `.notStarted` for a call the turn never reached.
    public func outcome(for call: ToolCall) -> ToolOutcome {
        results[call.id] ?? .notStarted
    }
}
