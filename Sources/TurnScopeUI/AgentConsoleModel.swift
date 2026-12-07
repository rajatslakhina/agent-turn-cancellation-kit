import Observation
import TurnScope

/// One tool call as the console shows it.
public struct ToolRowState: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let effect: ToolEffect
    public var committed = false
    public var outcome: ToolOutcome?
}

/// One turn as the console shows it.
public struct TurnViewState: Identifiable, Equatable, Sendable {
    public let id: TurnID
    public let prompt: String
    public var text = ""
    public var tools: [ToolRowState] = []
    public var stopReason: StopReason?
    public var outcome: TurnOutcome?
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

    public let autoStop: AutoStop
    public let followUp: Bool
    private let session: AgentSession
    private let ledger: EffectLedger
    private var didAutoStop = false

    public init(autoStop: AutoStop, followUp: Bool, configuration: AgentSession.Configuration) {
        let ledger = EffectLedger()
        self.ledger = ledger
        self.autoStop = autoStop
        self.followUp = followUp
        self.session = AgentSession(
            id: "demo",
            model: DemoScenario.model(),
            tools: DemoScenario.tools(ledger: ledger),
            configuration: configuration
        )
    }

    public var isRunning: Bool { runningTurn != nil }

    public func send(_ prompt: String) {
        Task { await start(prompt) }
    }

    public func stop() {
        guard let turn = runningTurn else { return }
        Task { await session.stop(turn) }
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

        for await event in handle.events {
            guard let index = turns.lastIndex(where: { $0.id == handle.id }) else { continue }
            switch event {
            case .started:
                break
            case .textDelta(let delta):
                turns[index].text += delta
                deltas += 1
                if autoStop == .duringStream, deltas == 3 { autoStopOnce(handle.id) }
            case .toolStarted(let call, let effect):
                turns[index].tools.append(ToolRowState(id: call.id, name: call.name, effect: effect))
                if autoStop == .beforeCommit, call.name == DemoScenario.inviteTool {
                    Task {
                        try? await Task.sleep(for: .milliseconds(400))  // inside its 1.2 s preparation window
                        autoStopOnce(handle.id)
                    }
                }
            case .toolCommitted(let call):
                updateTool(call.id, inTurn: index) { $0.committed = true }
                if autoStop == .afterCommit, call.name == DemoScenario.inviteTool { autoStopOnce(handle.id) }
            case .toolFinished(let call, let outcome):
                if !turns[index].tools.contains(where: { $0.id == call.id }) {
                    turns[index].tools.append(ToolRowState(id: call.id, name: call.name, effect: .pure))
                }
                updateTool(call.id, inTurn: index) { $0.outcome = outcome }
            case .stopRequested(let reason):
                turns[index].stopReason = reason
            case .ended(let outcome):
                turns[index].outcome = outcome
            }
        }

        if runningTurn == handle.id { runningTurn = nil }
        await refresh()

        if followUp, case .stopped = turns.last?.outcome, !turns.contains(where: { $0.prompt == DemoScenario.followUpPrompt }) {
            try? await Task.sleep(for: .milliseconds(600))
            await start(DemoScenario.followUpPrompt)
        }
    }

    private func autoStopOnce(_ turn: TurnID) {
        guard !didAutoStop else { return }
        didAutoStop = true
        Task { await session.stop(turn) }
    }

    private func updateTool(_ id: String, inTurn index: Int, _ change: (inout ToolRowState) -> Void) {
        guard turns.indices.contains(index),
              let toolIndex = turns[index].tools.firstIndex(where: { $0.id == id }) else { return }
        change(&turns[index].tools[toolIndex])
    }

    private func refresh() async {
        let transcript = await session.transcript
        nextRequest = transcript.wireMessages
        violations = WireFormat.violations(in: nextRequest)
        invitesSent = ledger.count(for: DemoScenario.inviteTool)
        tablesHeld = ledger.count(for: DemoScenario.holdTool)
    }
}
