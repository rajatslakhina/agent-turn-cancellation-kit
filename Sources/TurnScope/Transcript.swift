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

    /// Real-world effects an app may need to surface, reconcile or compensate. One rule: a call that completed
    /// after a stop, or any call whose result handed the model a retry key because its effect is uncertain
    /// (interrupted, timed out with a key, unknown, failed after commit or while writing idempotently, or still
    /// running when the app was terminated).
    public var effectsNeedingAttention: [EffectNeedingAttention] {
        turns.flatMap { turn in
            turn.iterations.flatMap { iteration in
                iteration.toolCalls.compactMap { call -> EffectNeedingAttention? in
                    let outcome = iteration.outcome(for: call)
                    if case .completedAfterStop = outcome {
                        return EffectNeedingAttention(turn: turn.id, call: call, outcome: outcome)
                    }
                    return iteration.handsOutRetryKey(for: call)
                        ? EffectNeedingAttention(turn: turn.id, call: call, outcome: outcome) : nil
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
        switch iteration.dispatchedEffects[call.id] {
        case .pure:
            return .skipped(reason: "the app stopped while this read-only tool was running. It had no effect.")
        case .idempotent:
            return .skipped(reason: "the app stopped while this tool was running. The request may have reached the server. "
                + IdempotencyKey.retryInstruction(key))
        case .sideEffecting, nil:
            // Checkpoints are saved asynchronously, so the commit may have happened after the last saved one.
            return .skipped(reason: "the app stopped while this action was running. The last saved checkpoint shows no "
                + "point of no return, but it may have been reached after that. Check for a write with idempotency key "
                + "\(key) before retrying, and pass \"\(IdempotencyKey.inputField)\": \"\(key)\" in the retry's input.")
        }
    }

    /// Keys still open for a retry, mapped to the tool each was issued for. A key opens when a result hands it
    /// to the model (an uncertain outcome) and closes once a call that used it is known to have taken effect,
    /// so a later, different request can't reuse a key whose retry already succeeded. A retry that provably did
    /// nothing leaves the key open: the original write is still uncertain.
    var retryableKeys: [String: String] { Self.retryableKeys(in: turns) }

    static func retryableKeys(in turns: [TurnRecord]) -> [String: String] {
        var keys: [String: String] = [:]
        for turn in turns {
            for iteration in turn.iterations {
                for call in iteration.toolCalls {
                    guard let key = iteration.dispatched[call.id], let outcome = iteration.results[call.id] else { continue }
                    if iteration.handsOutRetryKey(for: call) {
                        keys[key] = call.name
                    } else if outcome.effectHappened {
                        keys[key] = nil
                    }
                }
            }
        }
        return keys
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
    /// `true` if the turn failed during this response (a transport error or a limit), so its text may be partial.
    public internal(set) var failed: Bool = false
    public internal(set) var toolCalls: [ToolCall] = []
    /// Keyed by `ToolCall.id`. A call with no entry was never dispatched; see `outcome(for:)`.
    public internal(set) var results: [String: ToolOutcome] = [:]
    /// Calls that were handed to their tool, with the idempotency key each one used.
    public internal(set) var dispatched: [String: String] = [:]
    /// The effect class of each dispatched call, so recovery can word an unfinished call honestly.
    public internal(set) var dispatchedEffects: [String: ToolEffect] = [:]
    /// Calls that passed their point of no return. Set in the checkpoint written at the commit moment and kept
    /// when the call finishes. For a call with no result (a checkpoint taken mid-call),
    /// `Transcript.recoveringUnfinishedTurns()` turns it into `.outcomeUnknown`.
    public internal(set) var committed: Set<String> = []

    public init(
        text: String = "", interrupted: Bool = false,
        toolCalls: [ToolCall] = [], results: [String: ToolOutcome] = [:],
        dispatched: [String: String] = [:], dispatchedEffects: [String: ToolEffect] = [:], committed: Set<String> = []
    ) {
        self.dispatchedEffects = dispatchedEffects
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

    /// Whether this call's result handed the model an idempotency key for a retry: an outcome that carries
    /// its key, a failure whose text ends with the retry instruction for its key (after commit, an idempotent
    /// tool's error, a side-effecting contract violation), or a writing call recovered after app termination.
    func handsOutRetryKey(for call: ToolCall) -> Bool {
        guard let key = dispatched[call.id], let outcome = results[call.id] else { return false }
        if outcome.retryKey == key { return true }
        if case .failed(let message) = outcome, message.hasSuffix(IdempotencyKey.retryInstruction(key)) { return true }
        return wasRunningWrite(call)
    }

    /// A non-pure call that was dispatched and then lost its result to app termination (`.skipped` is the only
    /// outcome a dispatched call can get without finishing; failed turns skip only calls never dispatched).
    func wasRunningWrite(_ call: ToolCall) -> Bool {
        guard dispatched[call.id] != nil, dispatchedEffects[call.id] != .pure, case .skipped? = results[call.id] else {
            return false
        }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case text, interrupted, failed, toolCalls, results, dispatched, dispatchedEffects, committed
    }

    /// Tolerant decoding: fields added after v2.0 (`dispatchedEffects`, `failed`) default when absent, so a
    /// checkpoint written by an older version still restores after an upgrade.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        interrupted = try container.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
        failed = try container.decodeIfPresent(Bool.self, forKey: .failed) ?? false
        toolCalls = try container.decodeIfPresent([ToolCall].self, forKey: .toolCalls) ?? []
        results = try container.decodeIfPresent([String: ToolOutcome].self, forKey: .results) ?? [:]
        dispatched = try container.decodeIfPresent([String: String].self, forKey: .dispatched) ?? [:]
        dispatchedEffects = try container.decodeIfPresent([String: ToolEffect].self, forKey: .dispatchedEffects) ?? [:]
        committed = try container.decodeIfPresent(Set<String>.self, forKey: .committed) ?? []
    }
}
