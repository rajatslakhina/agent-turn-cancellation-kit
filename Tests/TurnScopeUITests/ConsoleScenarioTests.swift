import XCTest
import TurnScope
@testable import TurnScopeUI

/// Real time, scaled down 20×: the scripted pauses keep their relative order, so each auto-stop lands
/// in the same window it does in the app (e.g. inside `send_invites`' preparation), just faster.
private struct ScaledClock: TurnClock {
    func sleep(for duration: Duration) async throws {
        try await ContinuousClock().sleep(for: duration * 0.05)
    }
}

/// Drives `AgentConsoleModel` through each launch-argument scenario the README and screenshots describe.
@MainActor
final class ConsoleScenarioTests: XCTestCase {
    private func run(
        _ options: ConsoleOptions, grace: Duration = .seconds(3),
        until done: @MainActor (AgentConsoleModel) -> Bool
    ) async -> AgentConsoleModel {
        var configuration = AgentSession.Configuration()
        configuration.postCommitGrace = grace
        let model = AgentConsoleModel(options: options, configuration: configuration, clock: ScaledClock())
        model.autoStartOnce()
        model.autoStartOnce()  // a second appearance of the view must not send the prompt again
        let start = ContinuousClock.now
        while !done(model), ContinuousClock.now - start < .seconds(10) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(done(model), "scenario did not finish")
        return model
    }

    private func tool(_ name: String, in turn: TurnViewState?) -> ToolRowState? {
        for case .tool(let tool) in turn?.items ?? [] where tool.name == name { return tool }
        return nil
    }

    private func finished(_ count: Int) -> @MainActor (AgentConsoleModel) -> Bool {
        { $0.turns.count == count && $0.turns.allSatisfy { $0.outcome != nil } && !$0.isRunning }
    }

    func testAutoStartSendsThePromptOnlyOnce() async {
        let model = await run(ConsoleOptions(), until: finished(1))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.turns.count, 1)
    }

    func testStopAfterCommitLetsTheInviteFinishAndTheFollowUpQuotesIt() async {
        let model = await run(ConsoleOptions(autoStop: .afterCommit, followUp: true)) { model in
            model.focusTurn != nil
        }
        XCTAssertEqual(model.turns.map(\.outcome), [.stopped(.userStopped), .completed])
        let invite = tool(DemoScenario.inviteTool, in: model.turns.first)
        XCTAssertEqual(invite?.committed, true)
        XCTAssertEqual(invite?.outcome, .completedAfterStop("Calendar invite sent to 4 people"))
        XCTAssertEqual(model.invitesSent, 1)
        XCTAssertEqual(model.completedAfterAStop, 1)
        XCTAssertEqual(model.focusTurn, model.turns.first?.id)
        guard case .text(_, let reply)? = model.turns.last?.items.first else { return XCTFail("no follow-up reply") }
        XCTAssertTrue(reply.contains("Completed before the stop took effect"), reply)
        XCTAssertEqual(model.violations, [])
    }

    func testStopBeforeCommitMeansTheInviteIsNeverSent() async {
        let model = await run(ConsoleOptions(autoStop: .beforeCommit, followUp: true)) { $0.focusTurn != nil }
        let invite = tool(DemoScenario.inviteTool, in: model.turns.first)
        XCTAssertEqual(invite?.committed, false)
        XCTAssertEqual(invite?.outcome, .abandonedBeforeCommit)
        XCTAssertEqual(tool(DemoScenario.holdTool, in: model.turns.first)?.outcome,
                       .succeeded("Held a table for 4 at Sora Kitchen, Friday 7:30 pm"))
        try? await Task.sleep(for: .milliseconds(200))  // longer than the tool's scaled preparation + send
        model.refreshLedger()
        XCTAssertEqual(model.invitesSent, 0)
        XCTAssertEqual(model.tablesHeld, 1)
    }

    func testStopDuringStreamKeepsTheCutOffText() async {
        let model = await run(ConsoleOptions(autoStop: .duringStream), until: finished(1))
        XCTAssertEqual(model.turns.first?.outcome, .stopped(.userStopped))
        XCTAssertEqual(model.turns.first?.textCutOff, true, "read from the transcript's `interrupted` flag")
        XCTAssertNil(tool(DemoScenario.searchTool, in: model.turns.first))
    }

    func testStopDuringSearchDiscardsThePureTool() async {
        let model = await run(ConsoleOptions(autoStop: .duringSearch), until: finished(1))
        XCTAssertEqual(tool(DemoScenario.searchTool, in: model.turns.first)?.outcome, .discarded)
    }

    func testStopDuringHoldReportsTheIdempotentToolAsRetryable() async {
        let model = await run(ConsoleOptions(autoStop: .duringHold), until: finished(1))
        XCTAssertEqual(tool(DemoScenario.holdTool, in: model.turns.first)?.outcome,
                       .interrupted(idempotencyKey: "demo/1/toolu_2"))
        let invite = tool(DemoScenario.inviteTool, in: model.turns.first)
        XCTAssertEqual(invite?.outcome, .notStarted, "never dispatched, shown as a NOT RUN row")
        XCTAssertEqual(invite?.effect, .sideEffecting)
        XCTAssertEqual(model.violations, [], "the undispatched send_invites still gets a tool_result")
    }

    func testSlowSearchTimesOutAndTheTurnCarriesOn() async {
        let model = await run(ConsoleOptions(slowSearch: true), until: finished(1))
        XCTAssertEqual(tool(DemoScenario.searchTool, in: model.turns.first)?.outcome, .timedOut(idempotencyKey: nil))
        XCTAssertEqual(model.turns.first?.outcome, .completed)
        guard case .text(_, let reply)? = model.turns.first?.items.dropFirst(2).first else { return XCTFail("no reply") }
        XCTAssertTrue(reply.hasPrefix("The search timed out"), "the scripted model reads the timed-out result: \(reply)")
    }

    /// A 20 ms grace is shorter than the invite's 1.5 s send, so the stop gives up waiting: the outcome is
    /// unknown, and the ledger later shows the invite really went out.
    func testShortGraceReportsOutcomeUnknownAndTheLedgerCatchesTheLateEffect() async {
        let model = await run(ConsoleOptions(autoStop: .afterCommit), grace: .milliseconds(20), until: finished(1))
        XCTAssertEqual(tool(DemoScenario.inviteTool, in: model.turns.first)?.outcome,
                       .outcomeUnknown(idempotencyKey: "demo/1/toolu_3"))
        let start = ContinuousClock.now
        while model.invitesSent == 0, ContinuousClock.now - start < .seconds(5) {
            try? await Task.sleep(for: .milliseconds(10))
            model.refreshLedger()
        }
        XCTAssertEqual(model.invitesSent, 1)
    }
}
