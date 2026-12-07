import Observation
import TurnScope

/// One tool call as the console shows it.
public struct ToolRowState: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// `nil` for a tool the session doesn't know (the model asked for a name that isn't registered).
    public let effect: ToolEffect?
    public var committed = false
    public var outcome: ToolOutcome?
}

/// A piece of a turn, in the order it happened: a run of assistant text, or one tool call.
public enum TurnItem: Identifiable, Equatable, Sendable {
    case text(index: Int, String)
    case tool(ToolRowState)

    public var id: String {
        switch self {
        case .text(let index, _): return "text-\(index)"
        case .tool(let tool): return "tool-\(tool.id)"
        }
    }
}

/// One turn as the console shows it.
public struct TurnViewState: Identifiable, Equatable, Sendable {
    public let id: TurnID
    public let prompt: String
    public var items: [TurnItem] = []
    /// `true` if a stop cut the model off mid-response (the transcript marks that text as interrupted).
    public var textCutOff = false
    public var stopReason: StopReason?
    public var outcome: TurnOutcome?
}

/// What the console's launch options select. Owned by the app; see the demo's `DemoApp.swift`.
public struct ConsoleOptions: Sendable {
    public var autoStop: AutoStop = .off
    /// After a stopped turn, ask "Did the invite go out?".
    public var followUp = false
    /// Make `search_restaurants` overrun its deadline.
    public var slowSearch = false
    public init(autoStop: AutoStop = .off, followUp: Bool = false, slowSearch: Bool = false) {
        self.autoStop = autoStop
        self.followUp = followUp
        self.slowSearch = slowSearch
    }
}

/// Drives `AgentConsoleView`: owns the session, folds each turn's events into view state, and after
/// every turn re-reads the transcript to show the exact history the next request will carry.
@MainActor
@Observable
public final class AgentConsoleModel {
    public private(set) var turns: [TurnViewState] = []
    public private(set) var nextRequest: [WireMessage] = []
    public private(set) var violations: [WireViolation] = []
    public private(set) var invitesSent = 0
    public private(set) var tablesHeld = 0
    public private(set) var runningTurn: TurnID?
    /// Set when a scripted scenario finishes, to the turn it stopped, so the view can bring it into view.
    public private(set) var focusTurn: TurnID?

    public let options: ConsoleOptions
    private let session: AgentSession
    private let ledger: EffectLedger
    private let clock: any TurnClock
    private var didAutoStop = false
    private var didAutoStart = false

    public init(options: ConsoleOptions, configuration: AgentSession.Configuration, clock: any TurnClock = SystemTurnClock()) {
        let ledger = EffectLedger()
        self.ledger = ledger
        self.options = options
        self.clock = clock
        self.session = AgentSession(
            id: "demo",
            model: DemoScenario.model(clock: clock),
            tools: DemoScenario.tools(ledger: ledger, clock: clock, slowSearch: options.slowSearch),
            clock: clock,
            configuration: configuration
        )
    }

    public var isRunning: Bool { runningTurn != nil }

    /// Turns that completed after an earlier turn in this session was stopped: observed proof that a
    /// stop ended only its own turn.
    public var completedAfterAStop: Int {
        guard let firstStop = turns.firstIndex(where: { if case .stopped = $0.outcome { true } else { false } }) else { return 0 }
        return turns[turns.index(after: firstStop)...].filter { $0.outcome == .completed }.count
    }

    public func send(_ prompt: String) {
        Task { await start(prompt) }
    }

    /// Sends the scripted first prompt, at most once per model, however often the view appears.
    public func autoStartOnce() {
        guard !didAutoStart else { return }
        didAutoStart = true
        send(DemoScenario.firstPrompt)
    }

    public func stop() {
        guard let turn = runningTurn else { return }
        Task { await session.stop(turn) }
    }

    /// Re-reads the ledger. Called on every event, and periodically by the view, because a tool reported
    /// as `.outcomeUnknown` keeps running and may perform its effect after its turn has ended.
    public func refreshLedger() {
        invitesSent = ledger.count(for: DemoScenario.inviteTool)
        tablesHeld = ledger.count(for: DemoScenario.holdTool)
    }

    private func start(_ prompt: String) async {
        let handle: TurnHandle
        do {
            handle = try await session.send(prompt)
        } catch {
            return  // empty prompt or closed session: nothing to show
        }
        turns.append(TurnViewState(id: handle.id, prompt: prompt))
        runningTurn = handle.id
        var deltas = 0
        var streaming = false  // live hint only; the final cut-off flag comes from the transcript (`reconcile`)

        for await event in handle.events {
            guard let index = turns.lastIndex(where: { $0.id == handle.id }) else { continue }
            switch event {
            case .started:
                break
            case .textDelta(let delta):
                appendText(delta, toTurn: index)
                streaming = true
                deltas += 1
                if options.autoStop == .duringStream, deltas == 3 { autoStopOnce(handle.id) }
            case .toolStarted(let call, let effect):
                streaming = false
                turns[index].items.append(.tool(ToolRowState(id: call.id, name: call.name, effect: effect)))
                switch (options.autoStop, call.name) {
                case (.beforeCommit, DemoScenario.inviteTool),  // inside its 1.2 s preparation window
                     (.duringSearch, DemoScenario.searchTool),
                     (.duringHold, DemoScenario.holdTool):
                    autoStopOnce(handle.id)
                default:
                    break
                }
            case .toolCommitted(let call):
                updateTool(call.id, inTurn: index) { $0.committed = true }
                if options.autoStop == .afterCommit, call.name == DemoScenario.inviteTool { autoStopOnce(handle.id) }
            case .toolFinished(let call, let outcome):
                streaming = false
                if !turns[index].items.contains(where: { $0.id == "tool-\(call.id)" }) {
                    // An unknown tool finishes without starting.
                    turns[index].items.append(.tool(ToolRowState(id: call.id, name: call.name, effect: nil)))
                }
                updateTool(call.id, inTurn: index) { $0.outcome = outcome }
            case .stopRequested(let reason):
                turns[index].stopReason = reason
            case .ended(let outcome):
                turns[index].outcome = outcome
            }
            refreshLedger()
        }
        _ = streaming

        if runningTurn == handle.id { runningTurn = nil }
        await refreshRequest()
        reconcile(handle.id)

        guard case .stopped = turns.last?.outcome, options.autoStop != .off else { return }
        if options.followUp, !turns.contains(where: { $0.prompt == DemoScenario.followUpPrompt }) {
            try? await clock.sleep(for: .milliseconds(600))
            await start(DemoScenario.followUpPrompt)
        }
        focusTurn = turns.first { if case .stopped = $0.outcome { true } else { false } }?.id
    }

    private func appendText(_ delta: String, toTurn index: Int) {
        if case .text(let textIndex, let text)? = turns[index].items.last {
            // `last` matched, so the array is non-empty and `count - 1` is a valid index.
            turns[index].items[turns[index].items.count - 1] = .text(index: textIndex, text + delta)
        } else {
            turns[index].items.append(.text(index: turns[index].items.count, delta))
        }
    }

    private func autoStopOnce(_ turn: TurnID) {
        guard !didAutoStop else { return }
        didAutoStop = true
        Task { await session.stop(turn) }
    }

    private func updateTool(_ id: String, inTurn index: Int, _ change: (inout ToolRowState) -> Void) {
        guard turns.indices.contains(index),
              let itemIndex = turns[index].items.firstIndex(where: { $0.id == "tool-\(id)" }),
              case .tool(var tool) = turns[index].items[itemIndex] else { return }
        change(&tool)
        turns[index].items[itemIndex] = .tool(tool)
    }

    /// After a turn ends, align the view with the recorded turn: whether its text was cut off comes from the
    /// transcript (a stop after the model's `.end` does not cut anything off), and calls the model requested
    /// but the turn never dispatched get a row showing the `tool_result` the model will receive for them.
    private func reconcile(_ turnID: TurnID) {
        guard let record = lastTranscript?.turns.first(where: { $0.id == turnID }),
              let index = turns.lastIndex(where: { $0.id == turnID }) else { return }
        turns[index].textCutOff = record.iterations.contains(where: \.interrupted)
        for iteration in record.iterations {
            for call in iteration.toolCalls where !turns[index].items.contains(where: { $0.id == "tool-\(call.id)" }) {
                var row = ToolRowState(id: call.id, name: call.name, effect: DemoScenario.effect(of: call.name))
                row.outcome = iteration.outcome(for: call)
                turns[index].items.append(.tool(row))
            }
        }
    }

    private var lastTranscript: Transcript?

    private func refreshRequest() async {
        let transcript = await session.transcript
        lastTranscript = transcript
        nextRequest = transcript.wireMessages
        violations = WireFormat.violations(in: nextRequest)
        refreshLedger()
    }
}
