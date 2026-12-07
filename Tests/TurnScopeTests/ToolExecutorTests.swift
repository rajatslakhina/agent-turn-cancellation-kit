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
        let completion = Completion(of: task)
        await eventually { committed.isFired }
        await eventually { clock.sleeperCount == 1 }  // only the deadline timer
        task.cancel()
        await eventually { clock.sleeperCount == 2 }  // deadline timer + grace timer
        clock.advance(by: .milliseconds(1_999))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(completion.isDone, "must keep waiting until the full grace period has elapsed")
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
        let completion = Completion(of: task)
        await eventually { started.isFired }
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .milliseconds(2_999))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(completion.isDone, "must not time out before the deadline")
        clock.advance(by: .milliseconds(1))
        let outcome = await task.value
        XCTAssertEqual(outcome, .timedOut(idempotencyKey: nil))
        proceed.fire()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(effects.count, 0)
    }

    /// The deadline passes after commit: the executor must keep waiting for the full grace period (and no
    /// longer), then report `.outcomeUnknown`, even though nobody tapped Stop.
    func testDeadlineAfterCommitWaitsExactlyTheGraceThenReportsOutcomeUnknown() async {
        let clock = ManualClock()
        let committed = TestSignal()
        let never = TestSignal()
        let tool = ClosureTool(name: "t", effect: .sideEffecting, deadline: .seconds(1)) { _, context in
            try context.commit()
            await never.waitIgnoringCancellation()
            return "sent"
        }
        let task = start(tool, clock: clock, grace: .seconds(5), onCommit: { committed.fire() })
        let completion = Completion(of: task)
        await eventually { committed.isFired }
        await eventually { clock.sleeperCount == 1 }   // the tool deadline
        clock.advance(by: .seconds(1))                 // deadline passes after commit
        await eventually { clock.sleeperCount == 1 }   // ... and the grace timer has replaced it
        clock.advance(by: .milliseconds(4_999))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(completion.isDone, "must wait the whole grace period after the deadline")
        clock.advance(by: .milliseconds(1))
        let outcome = await task.value
        XCTAssertEqual(outcome, .outcomeUnknown(idempotencyKey: key))
        never.fire()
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
        let completion = Completion(of: task)
        await eventually { committed.isFired }
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(1))
        clock.advance(by: .milliseconds(4_000))        // well inside the grace period
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(completion.isDone, "a committed tool is not abandoned at its deadline")
        finish.fire()
        let outcome = await task.value
        XCTAssertEqual(outcome, .succeeded("sent"))
    }

    func testSideEffectingToolThatReturnsWithoutCommittingIsReportedAsAContractViolation() async {
        let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, _ in "sent without commit" }
        let outcome = await start(tool).value
        guard case .failed(let message) = outcome else { return XCTFail("expected .failed, got \(outcome)") }
        XCTAssertTrue(message.contains("contract violation"), message)
        XCTAssertTrue(message.hasSuffix(#""idempotency_key": "s/1/toolu_1" in its input."#),
                      "an unguarded effect is uncertain, so the model gets the key: \(message)")
    }

    func testToolErrorAfterCommitSaysTheEffectMayBePartial() async {
        struct Boom: Error {}
        let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, context in
            try context.commit()
            throw Boom()
        }
        let outcome = await start(tool).value
        XCTAssertEqual(outcome, .failed("failed after its point of no return; the effect may be partial: the tool failed (Boom). "
            + #"To retry safely, call the tool again with "idempotency_key": "s/1/toolu_1" in its input."#))
    }

    func testToolErrorBeforeCommitIsAPlainFailure() async {
        struct Boom: Error {}
        let tool = ClosureTool(name: "t", effect: .pure) { _, _ in throw Boom() }
        let outcome = await start(tool).value
        XCTAssertEqual(outcome, .failed("the tool failed (Boom)"))
    }

    func testIdempotentToolErrorCarriesItsRetryKey() async {
        struct Boom: Error {}
        let tool = ClosureTool(name: "t", effect: .idempotent) { _, _ in throw Boom() }
        let outcome = await start(tool).value
        XCTAssertEqual(outcome, .failed("the tool failed (Boom). It may have written before failing. "
            + #"To retry safely, call the tool again with "idempotency_key": "s/1/toolu_1" in its input."#))
    }

    func testToolCanChooseWhatTheModelSeesForItsErrors() async {
        struct Detailed: AgentTool {
            let name = "t"
            let effect = ToolEffect.pure
            let deadline = Duration.seconds(5)
            struct Missing: Error {}
            func run(_ call: ToolCall, context: ToolContext) async throws -> String { throw Missing() }
            func describe(_ error: any Error) -> String { "no restaurant matched" }
        }
        let outcome = await start(Detailed()).value
        XCTAssertEqual(outcome, .failed("no restaurant matched"))
    }

    func testIdempotentToolThatTimesOutIsReportedAsPossiblyApplied() async {
        let clock = ManualClock()
        let started = TestSignal()
        let tool = ClosureTool(name: "t", effect: .idempotent, deadline: .seconds(2)) { _, _ in
            started.fire()
            try await TestSignal().wait()
            return "held"
        }
        let task = start(tool, clock: clock)
        await eventually { started.isFired }
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(2))
        let outcome = await task.value
        XCTAssertEqual(outcome, .timedOut(idempotencyKey: key))
        XCTAssertTrue(outcome.toolResultContent.contains(#""idempotency_key": "\#(key)""#), outcome.toolResultContent)
        XCTAssertFalse(outcome.toolResultContent.contains("no effect"))
    }

    /// Stop and commit race on real threads. The tool is held just before `commit()`; each round releases
    /// it and cancels the turn back to back (alternating which goes first), so both orders really happen.
    /// Whatever the interleaving, the reported outcome must match reality, and across the rounds both a
    /// "no effect" and an "it happened" outcome must occur, or the test isn't exercising the race.
    func testRacingStopAgainstCommitAlwaysReportsWhatReallyHappened() async {
        var sawAbandoned = 0
        var sawCommitted = 0
        for round in 0..<200 {
            let effects = Counter()
            let atCommitPoint = TestSignal()
            let release = TestSignal()
            let finished = TestSignal()
            let tool = ClosureTool(name: "t", effect: .sideEffecting) { _, context in
                defer { finished.fire() }
                atCommitPoint.fire()
                await release.waitIgnoringCancellation()
                try context.commit()
                effects.increment()
                return "sent"
            }
            let task = start(tool, clock: SystemTurnClock())
            await eventually { atCommitPoint.isFired }
            if round.isMultiple(of: 2) {
                release.fire()
                task.cancel()
            } else {
                task.cancel()
                release.fire()
            }
            let outcome = await task.value
            await eventually { finished.isFired }  // the tool has either committed and counted, or thrown
            switch outcome {
            case .abandonedBeforeCommit:
                sawAbandoned += 1
                XCTAssertEqual(effects.count, 0)
            case .succeeded, .completedAfterStop:
                sawCommitted += 1
                XCTAssertEqual(effects.count, 1)
            default:
                XCTFail("unexpected outcome \(outcome)")
            }
        }
        XCTAssertGreaterThan(sawAbandoned, 0, "the stop never won; the race was not exercised")
        XCTAssertGreaterThan(sawCommitted, 0, "the commit never won; the race was not exercised")
    }
}
