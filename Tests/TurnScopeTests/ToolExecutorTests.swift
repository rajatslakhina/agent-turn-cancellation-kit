import XCTest
@testable import TurnScope

final class ToolExecutorTests: XCTestCase {
    private let call = ToolCall(id: "toolu_1", name: "t")
    private let key = "s/1/toolu_1"

    private func start(
        _ tool: any AgentTool, clock: any TurnClock = ManualClock(), grace: Duration = .seconds(2),
        onCommit: @escaping @Sendable () -> Void = {}
    ) -> Task<ToolOutcome, Never> {
        let executor = ToolExecutor(clock: clock, postCommitGrace: grace)
        let call = self.call
        let key = self.key
        return Task { await executor.execute(call, tool: tool, idempotencyKey: key, onCommit: onCommit) }
    }

    func testFinishedPureToolSucceeds() async {
        let tool = ClosureTool(name: "t", effect: .pure) { _, _ in "ok" }
        let outcome = await start(tool).value
        XCTAssertEqual(outcome, .succeeded("ok"))
    }

    /// The tool ignores cancellation and never returns. The stop must still produce an outcome at once,
    /// because the gate guarantees a pure tool that has not committed can have no effect worth waiting for.
    func testStoppedPureToolIsDiscardedWithoutWaitingForAToolThatIgnoresCancellation() async {
        let started = TestSignal()
        let never = TestSignal()
        let tool = ClosureTool(name: "t", effect: .pure) { _, _ in
            started.fire()
            await never.waitIgnoringCancellation()
            return "late"
        }
        let task = start(tool)
        await eventually { started.isFired }
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .discarded)
        never.fire()  // release the stubborn tool so it doesn't outlive the test
    }

    func testStoppedIdempotentToolIsInterruptedWithItsIdempotencyKey() async {
        let started = TestSignal()
        let tool = ClosureTool(name: "t", effect: .idempotent) { _, context in
            started.fire()
            try await TestSignal().wait()
            return context.idempotencyKey
        }
        let task = start(tool)
        await eventually { started.isFired }
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .interrupted(idempotencyKey: key))
    }

    func testSideEffectingToolStoppedBeforeCommitIsAbandonedAndItsEffectNeverRuns() async {
        let started = TestSignal()
        let proceed = TestSignal()
        let effects = Counter()
        let commitFailed = TestSignal()
        let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, context in
            started.fire()
            await proceed.waitIgnoringCancellation()  // still "preparing" when the stop arrives
            do { try context.commit() } catch { commitFailed.fire(); throw error }
            effects.increment()
            return "sent"
        }
        let task = start(tool)
        await eventually { started.isFired }
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .abandonedBeforeCommit)

        proceed.fire()  // let the tool reach its commit point after the stop
        await eventually { commitFailed.isFired }
        XCTAssertEqual(effects.count, 0, "commit() must throw after a stop, so the effect never happens")
    }

    func testSideEffectingToolStoppedAfterCommitRunsToCompletionExactlyOnce() async {
        let committed = TestSignal()
        let finish = TestSignal()
        let effects = Counter()
        let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, context in
            try context.commit()
            effects.increment()
            try await finish.wait()  // cancellation-aware: proves the executor does not cancel a committed tool
            return "sent"
        }
        let task = start(tool, onCommit: { committed.fire() })
        await eventually { committed.isFired }
        task.cancel()
        try? await Task.sleep(for: .milliseconds(20))
        finish.fire()
        let outcome = await task.value
        XCTAssertEqual(outcome, .completedAfterStop("sent"))
        XCTAssertEqual(effects.count, 1)
    }

    func testCommittedToolThatNeverReportsBackBecomesOutcomeUnknownAfterTheGracePeriod() async {
        let clock = ManualClock()
        let committed = TestSignal()
        let never = TestSignal()
        let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, context in
            try context.commit()
            await never.waitIgnoringCancellation()
            return "sent"
        }
        let task = start(tool, clock: clock, grace: .seconds(2), onCommit: { committed.fire() })
        await eventually { committed.isFired }
        await eventually { clock.sleeperCount == 1 }  // only the deadline timer
        task.cancel()
        await eventually { clock.sleeperCount == 2 }  // deadline timer + grace timer
        clock.advance(by: .milliseconds(1_999))
        try? await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .milliseconds(1))
        let outcome = await task.value
        XCTAssertEqual(outcome, .outcomeUnknown(idempotencyKey: key))
        never.fire()
    }

    func testDeadlineBeforeCommitTimesOutAndTheEffectNeverRuns() async {
        let clock = ManualClock()
        let started = TestSignal()
        let proceed = TestSignal()
        let effects = Counter()
        let tool = ClosureTool(name: "t", effect: .sideEffecting, deadline: .seconds(3)) { _, context in
            started.fire()
            await proceed.waitIgnoringCancellation()
            try context.commit()
            effects.increment()
            return "sent"
        }
        let task = start(tool, clock: clock)
        await eventually { started.isFired }
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(3))
        let outcome = await task.value
        XCTAssertEqual(outcome, .timedOut)
        proceed.fire()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(effects.count, 0)
    }

    func testCommittedToolFinishingAfterItsDeadlineButWithinGraceSucceeds() async {
        let clock = ManualClock()
        let committed = TestSignal()
        let finish = TestSignal()
        let tool = ClosureTool(name: "t", effect: .sideEffecting, deadline: .seconds(1)) { _, context in
            try context.commit()
            await finish.waitIgnoringCancellation()
            return "sent"
        }
        let task = start(tool, clock: clock, grace: .seconds(5), onCommit: { committed.fire() })
        await eventually { committed.isFired }
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(1))           // deadline passes after commit: grace timer starts
        await eventually { clock.sleeperCount == 1 }
        finish.fire()
        let outcome = await task.value
        XCTAssertEqual(outcome, .succeeded("sent"))
    }

    func testSideEffectingToolThatReturnsWithoutCommittingIsReportedAsAContractViolation() async {
        let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, _ in "sent without commit" }
        let outcome = await start(tool).value
        guard case .failed(let message) = outcome else { return XCTFail("expected .failed, got \(outcome)") }
        XCTAssertTrue(message.contains("contract violation"), message)
    }

    func testToolErrorAfterCommitSaysTheEffectMayBePartial() async {
        struct Boom: Error {}
        let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, context in
            try context.commit()
            throw Boom()
        }
        let outcome = await start(tool).value
        guard case .failed(let message) = outcome else { return XCTFail("expected .failed, got \(outcome)") }
        XCTAssertTrue(message.contains("point of no return"), message)
    }

    func testToolErrorBeforeCommitIsAPlainFailure() async {
        struct Boom: Error {}
        let tool = ClosureTool(name: "t", effect: .idempotent) { _, _ in throw Boom() }
        let outcome = await start(tool).value
        XCTAssertEqual(outcome, .failed("Boom()"))
    }

    /// Stop and commit race on real threads. Whatever the interleaving, the reported outcome must match
    /// reality: "no effect" outcomes with zero effects, "it happened" outcomes with exactly one.
    func testRacingStopAgainstCommitAlwaysReportsWhatReallyHappened() async {
        for _ in 0..<200 {
            let effects = Counter()
            let ready = TestSignal()
            let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, context in
                ready.fire()
                try context.commit()
                effects.increment()
                return "sent"
            }
            let task = start(tool, clock: SystemTurnClock())
            await eventually { ready.isFired }
            task.cancel()
            let outcome = await task.value
            try? await Task.sleep(for: .milliseconds(1))
            switch outcome {
            case .abandonedBeforeCommit:
                XCTAssertEqual(effects.count, 0)
            case .succeeded, .completedAfterStop:
                XCTAssertEqual(effects.count, 1)
            default:
                XCTFail("unexpected outcome \(outcome)")
            }
        }
    }
}
