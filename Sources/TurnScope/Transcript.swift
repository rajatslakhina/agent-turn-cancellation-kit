/// Everything a session has said and done, including turns that were stopped half-way.
///
/// A stopped turn is kept, not thrown away: its partial text and every tool call it started are
/// recorded, so the next request tells the model exactly what did and did not happen.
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
}

/// One user turn: the prompt, every model iteration it ran, and how it ended.
public struct TurnRecord: Sendable, Codable, Equatable, Identifiable {
    public let id: TurnID
    public let prompt: String
    public internal(set) var iterations: [IterationRecord] = []
    /// `nil` only while the turn is still running.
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
    /// The assistant text received so far (all of it, if the stream finished).
    public internal(set) var text: String = ""
    /// `true` if the stream was cut off by a stop before the model finished.
    public internal(set) var interrupted: Bool = false
    public internal(set) var toolCalls: [ToolCall] = []
    /// Keyed by `ToolCall.id`. A call with no entry was never dispatched; see `outcome(for:)`.
    public internal(set) var results: [String: ToolOutcome] = [:]

    public init(
        text: String = "", interrupted: Bool = false,
        toolCalls: [ToolCall] = [], results: [String: ToolOutcome] = [:]
    ) {
        self.text = text
        self.interrupted = interrupted
        self.toolCalls = toolCalls
        self.results = results
    }

    /// The recorded outcome, or `.notStarted` for a call the turn never reached.
    public func outcome(for call: ToolCall) -> ToolOutcome {
        results[call.id] ?? .notStarted
    }
}
