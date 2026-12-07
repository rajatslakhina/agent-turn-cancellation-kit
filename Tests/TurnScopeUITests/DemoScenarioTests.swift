import XCTest
import TurnScope
@testable import TurnScopeUI

/// A clock whose sleeps return at once (still honouring cancellation), so the scripted demo runs instantly.
private struct InstantClock: TurnClock {
    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        await Task.yield()
    }
}

final class DemoScenarioTests: XCTestCase {
    private func makeSession(ledger: EffectLedger) -> AgentSession {
        AgentSession(
            id: "demo",
            model: DemoScenario.model(clock: InstantClock()),
            tools: DemoScenario.tools(ledger: ledger, clock: InstantClock())
        )
    }

    func testUninterruptedScenarioRunsThreeResponsesAndPerformsEachWriteOnce() async throws {
        let ledger = EffectLedger()
        let session = makeSession(ledger: ledger)
        let outcome = await (try await session.send(DemoScenario.firstPrompt)).outcome
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(ledger.count(for: DemoScenario.inviteTool), 1)
        XCTAssertEqual(ledger.count(for: DemoScenario.holdTool), 1)
        XCTAssertEqual(ledger.count(for: DemoScenario.searchTool), 0, "pure tools record no effect")
        let turn = await session.transcript.turns.first
        XCTAssertEqual(turn?.iterations.count, 3)
        let history = await session.transcript.wireMessages
        XCTAssertEqual(WireFormat.violations(in: history), [])
    }

    func testFollowUpQuotesTheInviteToolResultFromTheHistory() async throws {
        let ledger = EffectLedger()
        let session = makeSession(ledger: ledger)
        _ = await (try await session.send(DemoScenario.firstPrompt)).outcome
        _ = await (try await session.send(DemoScenario.followUpPrompt)).outcome
        let reply = await session.transcript.turns.last?.iterations.first?.text ?? ""
        XCTAssertTrue(reply.contains("Calendar invite sent to 4 people"), reply)
    }

    func testFollowUpWithoutAnyInviteAttemptSaysSo() async throws {
        let session = makeSession(ledger: EffectLedger())
        _ = await (try await session.send(DemoScenario.followUpPrompt)).outcome
        let reply = await session.transcript.turns.last?.iterations.first?.text ?? ""
        XCTAssertEqual(reply, "I haven't tried to send an invite in this conversation yet.")
    }

    func testRepeatingThePromptNeverReusesAToolUseID() async throws {
        let session = makeSession(ledger: EffectLedger())
        for _ in 0..<3 {
            let outcome = await (try await session.send(DemoScenario.firstPrompt)).outcome
            XCTAssertEqual(outcome, .completed)
        }
        let history = await session.transcript.wireMessages
        XCTAssertEqual(WireFormat.violations(in: history), [])
    }

    func testSideEffectingDemoToolDeclaresAPointOfNoReturnInsideItsDeadline() {
        let tools = DemoScenario.tools(ledger: EffectLedger())
        guard let invite = tools.first(where: { $0.name == DemoScenario.inviteTool }) as? DemoTool else {
            return XCTFail("send_invites missing")
        }
        XCTAssertEqual(invite.effect, .sideEffecting)
        XCTAssertLessThan(invite.beforeCommit + invite.afterCommit, invite.deadline)
    }
}
