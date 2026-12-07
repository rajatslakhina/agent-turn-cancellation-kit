import Foundation
import Synchronization
import XCTest
@testable import TurnScope

final class AgentSessionTests: XCTestCase {
    /// Replies "Hello" then, if `hold` is set, waits on it (cancellation-aware) before finishing.
    private func chattyModel(hold: TestSignal? = nil) -> ClosureModel {
        ClosureModel { _, continuation in
            continuation.yield(.textDelta("Hello"))
            if let hold { try await hold.wait() }
            continuation.yield(.textDelta(" there"))
        }
    }

    private func session(
        _ model: any ModelClient, tools: [any AgentTool] = [], clock: any TurnClock = SystemTurnClock(),
        configure: (inout AgentSession.Configuration) -> Void = { _ in }, store: (any TranscriptStore)? = nil
    ) -> AgentSession {
        var configuration = AgentSession.Configuration()
        configure(&configuration)
        return AgentSession(id: "s", model: model, tools: tools, clock: clock, configuration: configuration, store: store)
    }

    func testCompletedTurnRecordsTextToolResultsAndValidRequests() async throws {
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 {
                continuation.yield(.textDelta("Searching."))
                continuation.yield(.toolUse(ToolCall(id: "a", name: "search")))
            } else {
                continuation.yield(.textDelta("Found 3."))
            }
        }
        let search = ClosureTool(name: "search", effect: .pure) { _, _ in "3 places" }
        let session = session(model, tools: [search])
        let handle = try await session.send("find food")
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .completed)

        let transcript = await session.transcript
        XCTAssertEqual(transcript.turns.count, 1)
        guard let turn = transcript.turns.first, turn.iterations.count == 2 else { return XCTFail("expected 2 iterations") }
        XCTAssertEqual(turn.iterations[0].results["a"], .succeeded("3 places"))
        XCTAssertEqual(turn.iterations[1].text, "Found 3.")
        XCTAssertEqual(model.requests.count, 2)
        for request in model.requests { XCTAssertEqual(WireFormat.violations(in: request.messages), []) }
    }

    func testStopDuringStreamKeepsThePartialTextMarkedInterrupted() async throws {
        let session = session(chattyModel(hold: TestSignal()))
        let handle = try await session.send("hi")
        let log = EventLog(handle.events)
        await eventually { log.contains(\.isTextDelta) }
        let stopped = await session.stop(handle.id)
        XCTAssertTrue(stopped)
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.userStopped))

        let transcript = await session.transcript
        XCTAssertEqual(transcript.turns.first?.iterations.first?.text, "Hello")
        XCTAssertEqual(transcript.turns.first?.iterations.first?.interrupted, true)
        await eventually { log.contains(\.isEnded) }
        XCTAssertTrue(log.all.contains(.stopRequested(.userStopped)))
        XCTAssertEqual(log.all.last, .ended(.stopped(.userStopped)))
    }

    /// The headline property. Stop turn 1; the task that called `stop` is not cancelled, and turn 2 runs to completion.
    func testStoppingATurnLeavesTheSessionAndTheCallerUsableForTheNextTurn() async throws {
        let hold = TestSignal()
        let model = ClosureModel { request, continuation in
            continuation.yield(.textDelta("Hello"))
            if request.latestPrompt == "first" { try await hold.wait() }
        }
        let session = session(model)
        let outcome = await stopFirstThenSendSecond(using: AgentSessionDriver(session: session))
        XCTAssertEqual(outcome, .completed)
        XCTAssertFalse(Task.isCancelled, "stopping a turn must not cancel the caller")
        let outcomes = await session.transcript.turns.map(\.outcome)
        XCTAssertEqual(outcomes, [.stopped(.userStopped), .completed])
    }

    /// The same check against the implementation SE-0568 warns about: a session loop that implements Stop by
    /// cancelling its own task. Cancellation is sticky, so its next turn can never complete. If this test ever
    /// fails, the check above has stopped distinguishing a correct session from a broken one.
    func testTheSameCheckFailsForASessionThatStopsByCancellingItsOwnLoop() async {
        let naive = NaiveLoopSession()
        let outcome = await stopFirstThenSendSecond(using: naive)
        XCTAssertNotEqual(outcome, .completed)
    }

    func testLateStopForAFinishedTurnDoesNotStopTheNextTurn() async throws {
        let hold = TestSignal()
        let model = ClosureModel { request, continuation in
            continuation.yield(.textDelta("ok"))
            if request.latestPrompt == "second" { try await hold.wait() }
        }
        let session = session(model)
        let first = try await session.send("first")
        _ = await first.outcome
        let second = try await session.send("second")
        let lateStop = await session.stop(first.id)
        XCTAssertFalse(lateStop)
        hold.fire()
        let outcome = await second.outcome
        XCTAssertEqual(outcome, .completed)
    }

    func testSecondStopForTheSameTurnReportsFalseAndKeepsTheFirstReason() async throws {
        let session = session(chattyModel(hold: TestSignal()))
        let handle = try await session.send("hi")
        let first = await session.stop(handle.id)
        let second = await session.stop(handle.id)
        await session.close()  // a third request, with a different reason, must not overwrite the first
        XCTAssertTrue(first)
        XCTAssertFalse(second)
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.userStopped))
    }

    func testNewPromptSupersedesTheRunningTurnAndSeesItsPartialRecord() async throws {
        let hold = TestSignal()
        let model = ClosureModel { request, continuation in
            continuation.yield(.textDelta("Partial"))
            if request.latestPrompt == "first" { try await hold.wait() }
        }
        let session = session(model)
        let first = try await session.send("first")
        let log = EventLog(first.events)
        await eventually { log.contains(\.isTextDelta) }
        let second = try await session.send("second")
        let firstOutcome = await first.outcome
        let secondOutcome = await second.outcome
        XCTAssertEqual(firstOutcome, .stopped(.superseded))
        XCTAssertEqual(secondOutcome, .completed)

        guard let request = model.requests.last else { return XCTFail("no request") }
        XCTAssertEqual(request.messages.first?.content, [.text("first")])
        XCTAssertTrue(request.messages.contains { $0.content.contains(.text("Partial\n\n" + WireFormat.interruptionMarker(for: .superseded))) })
        XCTAssertEqual(WireFormat.violations(in: request.messages), [])
    }

    func testRejectPolicyRefusesASecondTurnWhileOneIsRunning() async throws {
        let session = session(chattyModel(hold: TestSignal()))
        let first = try await session.send("one")
        do {
            _ = try await session.send("two", policy: .rejectIfRunning)
            XCTFail("expected turnInProgress")
        } catch {
            XCTAssertEqual(error, .turnInProgress(first.id))
        }
        await session.stop(first.id)
        _ = await first.outcome
    }

    func testStopAfterTheModelAskedForToolsAnswersEveryCallInTheNextRequest() async throws {
        let toolStarted = TestSignal()
        let model = ClosureModel { request, continuation in
            if request.latestPrompt == "go", request.iterationIndex == 0 {
                continuation.yield(.toolUse(ToolCall(id: "a", name: "slow")))
                continuation.yield(.toolUse(ToolCall(id: "b", name: "slow")))
            } else {
                continuation.yield(.textDelta("ok"))
            }
        }
        let slow = ClosureTool(name: "slow", effect: .pure) { _, _ in
            toolStarted.fire()
            try await TestSignal().wait()
            return "never"
        }
        let session = session(model, tools: [slow])
        let first = try await session.send("go")
        await eventually { toolStarted.isFired }
        await session.stop(first.id)
        _ = await first.outcome

        let iteration = await session.transcript.turns.first?.iterations.first
        XCTAssertEqual(iteration?.results["a"], .discarded)
        if let iteration { XCTAssertEqual(iteration.outcome(for: ToolCall(id: "b", name: "slow")), .notStarted) }

        let second = try await session.send("next")
        _ = await second.outcome
        guard let request = model.requests.last else { return XCTFail("no request") }
        XCTAssertEqual(WireFormat.violations(in: request.messages), [])
    }

    func testTurnDeadlineStopsTheTurnWithTurnDeadlineAndNotBefore() async throws {
        let clock = ManualClock()
        let session = session(chattyModel(hold: TestSignal()), clock: clock) { $0.turnDeadline = .seconds(5) }
        let handle = try await session.send("hi")
        let completion = Completion(of: handle.task)
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .milliseconds(4_999))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(completion.isDone, "the turn must still be running just before its deadline")
        clock.advance(by: .milliseconds(1))
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.turnDeadline))
    }

    /// The turn is kept alive after the stop by a committed tool that ignores cancellation, so the deadline
    /// genuinely fires while the turn is still live. A last-writer-wins stop flag would report `.turnDeadline`.
    func testFirstStopReasonWinsOverADeadlineThatFiresLater() async throws {
        let clock = ManualClock()
        let release = TestSignal()
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "a", name: "send"))) }
        }
        let send = ClosureTool(name: "send", effect: .sideEffecting) { _, context in
            try context.commit()
            await release.waitIgnoringCancellation()
            return "sent"
        }
        let session = session(model, tools: [send], clock: clock) {
            $0.turnDeadline = .seconds(5)
            $0.postCommitGrace = .seconds(60)
        }
        let handle = try await session.send("go")
        let log = EventLog(handle.events)
        await eventually { log.contains(\.isToolCommitted) }
        await eventually { clock.sleeperCount == 2 }  // turn deadline + tool deadline
        await session.stop(handle.id)
        await eventually { clock.sleeperCount == 3 }  // + post-commit grace timer
        clock.advance(by: .seconds(5))
        await eventually { await session.deadlineFirings == 1 }
        release.fire()
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.userStopped))
        await eventually { log.contains(\.isEnded) }
        XCTAssertEqual(log.all.filter { if case .stopRequested = $0 { true } else { false } }, [.stopRequested(.userStopped)])
    }

    func testCloseStopsTheRunningTurnAndRejectsNewOnes() async throws {
        let session = session(chattyModel(hold: TestSignal()))
        let handle = try await session.send("hi")
        await session.close()
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.sessionClosed))
        do {
            _ = try await session.send("again")
            XCTFail("expected sessionClosed")
        } catch {
            XCTAssertEqual(error, .sessionClosed)
        }
    }

    func testWhitespacePromptIsRejected() async {
        let session = session(chattyModel())
        do {
            _ = try await session.send("  \n ")
            XCTFail("expected emptyPrompt")
        } catch {
            XCTAssertEqual(error, .emptyPrompt)
        }
    }

    func testTurnFailsAtTheIterationLimit() async throws {
        let ids = Mutex(0)
        let model = ClosureModel { _, continuation in
            let id = ids.withLock { $0 += 1; return $0 }
            continuation.yield(.toolUse(ToolCall(id: "t\(id)", name: "search")))
        }
        let search = ClosureTool(name: "search", effect: .pure) { _, _ in "ok" }
        let session = session(model, tools: [search]) { $0.maxIterationsPerTurn = 2 }
        let outcome = await (try await session.send("loop")).outcome
        XCTAssertEqual(outcome, .failed("reached the limit of 2 model responses in one turn"))
        XCTAssertEqual(model.requests.count, 2)
    }

    func testReusedToolUseIDFailsTheTurnInsteadOfCorruptingTheHistory() async throws {
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "same", name: "search"))) }
            else { continuation.yield(.textDelta("done")) }
        }
        let search = ClosureTool(name: "search", effect: .pure) { _, _ in "ok" }
        let session = session(model, tools: [search])
        _ = await (try await session.send("one")).outcome
        let outcome = await (try await session.send("two")).outcome
        XCTAssertEqual(outcome, .failed("model reused tool_use id same"))
        let history = await session.transcript.wireMessages
        XCTAssertEqual(WireFormat.violations(in: history), [])
    }

    func testOversizedResponseFailsTheTurn() async throws {
        let model = ClosureModel { _, continuation in
            continuation.yield(.textDelta("12345"))
            continuation.yield(.textDelta("67890"))
        }
        let session = session(model) { $0.maxCharactersPerIteration = 7 }
        let handle = try await session.send("big")
        let log = EventLog(handle.events)
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .failed("model response exceeded 7 characters"))
        await eventually { log.contains(\.isEnded) }
        XCTAssertEqual(log.all.last, .ended(.failed("model response exceeded 7 characters")), "`.ended` is last on failure paths too")
    }

    func testTooManyToolCallsInOneResponseFailsTheTurn() async throws {
        let model = ClosureModel { _, continuation in
            for index in 0..<3 { continuation.yield(.toolUse(ToolCall(id: "t\(index)", name: "search"))) }
        }
        let session = session(model) { $0.maxToolCallsPerIteration = 2 }
        let outcome = await (try await session.send("many")).outcome
        XCTAssertEqual(outcome, .failed("model requested more than 2 tools in one response"))
        // The two calls already received are answered with the failure, not with "the user stopped".
        let messages = await session.transcript.wireMessages
        guard let results = messages.last?.content, results.count == 2 else { return XCTFail("expected 2 tool_results") }
        for case .toolResult(_, let content, let isError) in results {
            XCTAssertTrue(isError)
            XCTAssertEqual(content, "Not run: the turn failed before this tool ran (model requested more than 2 tools in one response).")
        }
        XCTAssertEqual(WireFormat.violations(in: messages), [])
    }

    func testUnknownToolIsAnsweredWithAnErrorAndTheTurnContinues() async throws {
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "a", name: "missing"))) }
            else { continuation.yield(.textDelta("recovered")) }
        }
        let session = session(model)
        let outcome = await (try await session.send("x")).outcome
        XCTAssertEqual(outcome, .completed)
        let result = await session.transcript.turns.first?.iterations.first?.results["a"]
        XCTAssertEqual(result, .failed("unknown tool missing"))
    }

    func testModelStreamErrorFailsTheTurnAndKeepsTheTextSoFar() async throws {
        struct Dropped: Error {}
        let model = ClosureModel { _, continuation in
            continuation.yield(.textDelta("Partial"))
            throw Dropped()
        }
        let session = session(model)
        let outcome = await (try await session.send("x")).outcome
        XCTAssertEqual(outcome, .failed("model stream failed: Dropped()"))
        let iteration = await session.transcript.turns.first?.iterations.first
        XCTAssertEqual(iteration?.text, "Partial")
        XCTAssertEqual(iteration?.interrupted, false, "not a stop")
        XCTAssertEqual(iteration?.failed, true)
        let wire = await session.transcript.wireMessages
        XCTAssertEqual(wire.last?.content, [.text("Partial\n\n" + WireFormat.failureMarker)],
                       "the model is told the half answer is not complete")
    }

    func testStoreReceivesACheckpointThatIncludesTheStoppedTurn() async throws {
        let store = InMemoryTranscriptStore()
        let session = session(chattyModel(hold: TestSignal()), store: store)
        let handle = try await session.send("hi")
        let log = EventLog(handle.events)
        await eventually { log.contains(\.isTextDelta) }
        await session.stop(handle.id)
        _ = await handle.outcome
        await session.drain()
        let saved = await store.latest
        XCTAssertEqual(saved?.turns.first?.outcome, .stopped(.userStopped))
        XCTAssertEqual(saved?.turns.first?.iterations.first?.text, "Hello")
    }

    func testTranscriptKeepsAtMostTheConfiguredNumberOfTurns() async throws {
        let session = session(chattyModel()) { $0.maxRetainedTurns = 2 }
        for prompt in ["a", "b", "c"] { _ = await (try await session.send(prompt)).outcome }
        let prompts = await session.transcript.turns.map(\.prompt)
        XCTAssertEqual(prompts, ["b", "c"])
    }

    func testTurnIDsIncreaseAndCurrentTurnClearsWhenATurnEnds() async throws {
        let session = session(chattyModel())
        let first = try await session.send("a")
        _ = await first.outcome
        let second = try await session.send("b")
        _ = await second.outcome
        XCTAssertEqual([first.id.rawValue, second.id.rawValue], [1, 2])
        let current = await session.currentTurn
        XCTAssertNil(current)
    }

    func testIdempotencyKeyCombinesSessionTurnAndToolUseID() async throws {
        let key = Mutex<String?>(nil)
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "toolu_9", name: "hold"))) }
        }
        let hold = ClosureTool(name: "hold", effect: .idempotent) { _, context in
            key.withLock { $0 = context.idempotencyKey }
            return "held"
        }
        let session = session(model, tools: [hold])
        _ = await (try await session.send("x")).outcome
        XCTAssertEqual(key.withLock { $0 }, "s/1/toolu_9")
    }

    /// The model retries an interrupted idempotent call in a later turn, echoing the key it was given.
    /// The retry must reach the tool with the *same* key, or "a retry with this key is safe" would be false.
    func testRetryThatEchoesTheIdempotencyKeyReachesTheToolWithTheSameKey() async throws {
        let keys = Mutex<[String]>([])
        let firstStarted = TestSignal()
        let model = ClosureModel { request, continuation in
            guard request.iterationIndex == 0 else { return }
            if request.latestPrompt == "hold" {
                continuation.yield(.toolUse(ToolCall(id: "toolu_1", name: "hold")))
            } else if request.latestPrompt == "retry" {
                // The model copies the key from the interrupted tool_result, as the text instructs.
                let input = #"{"idempotency_key":"s/1/toolu_1"}"#
                continuation.yield(.toolUse(ToolCall(id: "toolu_2", name: "hold", input: input)))
            } else {
                let foreign = #"{"idempotency_key":"other-session/1/toolu_1"}"#
                continuation.yield(.toolUse(ToolCall(id: "toolu_3", name: "hold", input: foreign)))
            }
        }
        let hold = ClosureTool(name: "hold", effect: .idempotent) { call, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            if call.id == "toolu_1" {
                firstStarted.fire()
                try await TestSignal().wait()
            }
            return "held"
        }
        let session = session(model, tools: [hold])
        let first = try await session.send("hold")
        await eventually { firstStarted.isFired }
        await session.stop(first.id)
        _ = await first.outcome
        let interrupted = await session.transcript.turns.first?.iterations.first?.results["toolu_1"]
        XCTAssertEqual(interrupted, .interrupted(idempotencyKey: "s/1/toolu_1"))
        XCTAssertTrue(interrupted?.toolResultContent.contains(#""idempotency_key": "s/1/toolu_1""#) == true)

        _ = await (try await session.send("retry")).outcome
        _ = await (try await session.send("foreign")).outcome
        XCTAssertEqual(keys.withLock { $0 }, ["s/1/toolu_1", "s/1/toolu_1", "s/3/toolu_3"],
                       "an echoed key from this session is reused; a key from another session is ignored")
    }

    func testStreamThatEndsWithoutAnEndEventFailsTheTurn() async throws {
        let model = ClosureModel(endsResponses: false) { _, continuation in
            continuation.yield(.textDelta("Half"))
        }
        let session = session(model)
        let outcome = await (try await session.send("x")).outcome
        XCTAssertEqual(outcome, .failed("model stream ended without an end event"))
    }

    func testToolOutputIsTruncatedToTheConfiguredLimit() async throws {
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "a", name: "dump"))) }
        }
        let dump = ClosureTool(name: "dump", effect: .pure) { _, _ in String(repeating: "x", count: 50) }
        let session = session(model, tools: [dump]) { $0.maxToolResultCharacters = 10 }
        _ = await (try await session.send("x")).outcome
        let result = await session.transcript.turns.first?.iterations.first?.results["a"]
        XCTAssertEqual(result, .succeeded(String(repeating: "x", count: 10) + " … [truncated 40 characters]"))
    }

    func testToolCallIDAndNameCountTowardTheResponseSizeLimit() async throws {
        let longName = String(repeating: "n", count: 20)
        let model = ClosureModel { _, continuation in
            continuation.yield(.toolUse(ToolCall(id: "a", name: longName, input: "")))  // empty input
        }
        let nameSession = session(model) { $0.maxCharactersPerIteration = 10 }
        let outcome = await (try await nameSession.send("x")).outcome
        XCTAssertEqual(outcome, .failed("model response exceeded 10 characters"))
        let longID = String(repeating: "i", count: 20)
        let idModel = ClosureModel { _, continuation in
            continuation.yield(.toolUse(ToolCall(id: longID, name: "t", input: "")))
        }
        let idSession = session(idModel) { $0.maxCharactersPerIteration = 10 }
        let idOutcome = await (try await idSession.send("x")).outcome
        XCTAssertEqual(idOutcome, .failed("model response exceeded 10 characters"))
    }

    func testUnknownToolMessageIsTruncatedToTheOutputLimit() async throws {
        let longName = String(repeating: "u", count: 5_000)
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "a", name: longName, input: ""))) }
        }
        let session = session(model) {
            $0.maxCharactersPerIteration = 1_000_000
            $0.maxToolResultCharacters = 10
        }
        _ = await (try await session.send("x")).outcome
        guard case .failed(let message)? = await session.transcript.turns.first?.iterations.first?.results["a"] else {
            return XCTFail("expected .failed")
        }
        XCTAssertTrue(message.contains("[truncated"), message)
        XCTAssertLessThan(message.count, 60)
    }

    func testToolInputCountsTowardTheResponseSizeLimit() async throws {
        let model = ClosureModel { _, continuation in
            continuation.yield(.toolUse(ToolCall(id: "a", name: "t", input: String(repeating: "y", count: 20))))
        }
        let session = session(model) { $0.maxCharactersPerIteration = 10 }
        let outcome = await (try await session.send("x")).outcome
        XCTAssertEqual(outcome, .failed("model response exceeded 10 characters"))
    }

    // MARK: - Queued turns, drain and close

    /// Turn 1 is held open by a committed tool. Turn 2 is sent (superseding turn 1) and stopped while it is
    /// still queued. Both must be recorded, in order, with their own reasons.
    func testTurnStoppedWhileQueuedStillRecordsItselfInOrder() async throws {
        let release = TestSignal()
        let session = session(committedHoldModel(), tools: [committedHoldTool(release: release)])
        let first = try await session.send("go")
        let log = EventLog(first.events)
        await eventually { log.contains(\.isToolCommitted) }
        let second = try await session.send("next")
        await session.stop(second.id)
        release.fire()
        let outcomes = [await first.outcome, await second.outcome]
        XCTAssertEqual(outcomes, [.stopped(.superseded), .stopped(.userStopped)])
        let recorded = await session.transcript.turns.map(\.id.rawValue)
        XCTAssertEqual(recorded, [1, 2])
        let secondIterations = await session.transcript.turns.last?.iterations.count
        XCTAssertEqual(secondIterations, 0, "a turn stopped while queued never calls the model")
        let firstResult = await session.transcript.turns.first?.iterations.first?.results["a"]
        XCTAssertEqual(firstResult, .completedAfterStop("sent"))
    }

    func testCloseStopsEveryLiveTurnAndKeepsTheFirstReasonForEach() async throws {
        let release = TestSignal()
        let session = session(committedHoldModel(), tools: [committedHoldTool(release: release)])
        let first = try await session.send("go")
        let log = EventLog(first.events)
        await eventually { log.contains(\.isToolCommitted) }
        let second = try await session.send("next")  // supersedes the first; queued behind it
        await session.close()
        release.fire()
        let outcomes = [await first.outcome, await second.outcome]
        XCTAssertEqual(outcomes, [.stopped(.superseded), .stopped(.sessionClosed)])
    }

    func testDrainWaitsForEveryTurnAndCheckpoint() async throws {
        let store = InMemoryTranscriptStore()
        let session = session(chattyModel(), store: store)
        try await session.send("a")
        try await session.send("b", policy: .supersedeRunningTurn)
        await session.drain()
        let prompts = await session.transcript.turns.map(\.prompt)
        XCTAssertEqual(prompts, ["a", "b"])
        let saved = await store.latest?.turns.map(\.prompt)
        XCTAssertEqual(saved, ["a", "b"])
    }

    func testCommittedToolThatOverrunsTheGraceIsRecordedAsOutcomeUnknown() async throws {
        let clock = ManualClock()
        let release = TestSignal()
        let session = session(committedHoldModel(), tools: [committedHoldTool(release: release)], clock: clock) {
            $0.postCommitGrace = .seconds(2)
        }
        let handle = try await session.send("go")
        let log = EventLog(handle.events)
        await eventually { log.contains(\.isToolCommitted) }
        await session.stop(handle.id)
        await eventually { clock.sleeperCount == 3 }  // turn deadline + tool deadline + grace
        clock.advance(by: .seconds(2))
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.userStopped))
        let transcript = await session.transcript
        XCTAssertEqual(transcript.turns.first?.iterations.first?.results["a"], .outcomeUnknown(idempotencyKey: "s/1/a"))
        XCTAssertEqual(transcript.effectsNeedingAttention.map(\.call.id), ["a"])
        release.fire()
    }

    // MARK: - Checkpoints and recovery

    /// A checkpoint is written the moment a tool commits, while it is still running. If the app dies then,
    /// recovery from that checkpoint must say the effect may have happened, never "it had no effect".
    func testCheckpointAtCommitRecoversAsOutcomeUnknownAfterTheAppIsTerminated() async throws {
        let store = InMemoryTranscriptStore()
        let release = TestSignal()
        let session = session(committedHoldModel(), tools: [committedHoldTool(release: release)], store: store)
        let handle = try await session.send("go")
        let log = EventLog(handle.events)
        await eventually { log.contains(\.isToolCommitted) }
        await eventually { await store.latest?.turns.first?.iterations.first?.committed.contains("a") == true }
        guard let checkpoint = await store.latest else { return XCTFail("no checkpoint") }
        XCTAssertNil(checkpoint.turns.first?.outcome, "written while the turn was still running")

        // "Relaunch": a new session restored from the checkpoint taken at the commit moment.
        let restoredModel = ClosureModel { _, continuation in continuation.yield(.textDelta("ok")) }
        let restored = AgentSession(id: "s", model: restoredModel, tools: [], restoring: checkpoint)
        let recovered = await restored.transcript
        XCTAssertEqual(recovered.turns.first?.outcome, .failed("the app stopped before this turn finished"))
        XCTAssertEqual(recovered.turns.first?.iterations.first?.results["a"], .outcomeUnknown(idempotencyKey: "s/1/a"))
        XCTAssertEqual(WireFormat.violations(in: recovered.wireMessages), [])

        let next = try await restored.send("after relaunch")
        XCTAssertEqual(next.id, TurnID(2), "turn numbers continue after the restored turns")
        let nextOutcome = await next.outcome
        XCTAssertEqual(nextOutcome, .completed)
        release.fire()
        await session.drain()
    }

    func testSlowStoreNeverDelaysTheTurnOrTheNextOne() async throws {
        let unblock = TestSignal()
        let store = BlockingStore(until: unblock)
        let session = session(chattyModel(), store: store)
        let first = await (try await session.send("a")).outcome
        let second = await (try await session.send("b")).outcome
        XCTAssertEqual([first, second], [.completed, .completed])
        unblock.fire()
        await session.drain()
        let saved = await store.latestPrompts
        XCTAssertEqual(saved, ["a", "b"], "after the store unblocks, the newest checkpoint is written last")
    }

    /// The sleep must actually start before it is cancelled: an unclamped `ContinuousClock.sleep(for:)` traps
    /// on this duration as soon as it begins, so cancelling first would hide the bug.
    func testSystemClockClampsDurationsThatWouldTrap() async {
        let sleeper = Task { try await SystemTurnClock().sleep(for: .seconds(Int64.max)) }
        try? await Task.sleep(for: .milliseconds(50))
        sleeper.cancel()
        do {
            try await sleeper.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testDurationClampBounds() {
        XCTAssertEqual(Limits.clamp(.seconds(Int64.max)), .seconds(3_600))
        XCTAssertEqual(Limits.clamp(.seconds(-5)), .milliseconds(1))
        XCTAssertEqual(Limits.clamp(.zero), .milliseconds(1))
        XCTAssertEqual(Limits.clamp(.seconds(2)), .seconds(2))
        XCTAssertEqual(Limits.count(Int.max, ceiling: 100), 100)
        XCTAssertEqual(Limits.count(Int.min, ceiling: 100), 1)
    }

    // MARK: - Round-2 guarantees

    /// A transport error's description (which may hold a token) stays in the turn outcome and never reaches
    /// the model through the `tool_result` of a call the failed response had requested.
    func testModelStreamErrorTextNeverReachesTheModel() async throws {
        struct Leaky: Error, CustomStringConvertible { var description: String { "token=SECRET123" } }
        let model = ClosureModel { _, continuation in
            continuation.yield(.toolUse(ToolCall(id: "a", name: "t")))
            throw Leaky()
        }
        let session = session(model)
        let outcome = await (try await session.send("x")).outcome
        XCTAssertEqual(outcome, .failed("model stream failed: token=SECRET123"))
        let wire = await session.transcript.wireMessages
        XCTAssertFalse(String(describing: wire).contains("SECRET123"))
        XCTAssertEqual(wire.last?.content, [.toolResult(
            toolUseID: "a", content: "Not run: the turn failed before this tool ran (the model response failed).", isError: true)])
    }

    /// A stop caused by the time limit must not be described to the model as the user's.
    func testDeadlineStopIsDescribedAsTheTimeLimitNotTheUser() async throws {
        let clock = ManualClock()
        let started = TestSignal()
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "a", name: "read"))) }
        }
        let read = ClosureTool(name: "read", effect: .pure) { _, _ in
            started.fire()
            try await TestSignal().wait()
            return "never"
        }
        let session = session(model, tools: [read], clock: clock) { $0.turnDeadline = .seconds(5) }
        let handle = try await session.send("go")
        await eventually { started.isFired }
        await eventually { clock.sleeperCount == 2 }  // turn deadline + tool deadline
        clock.advance(by: .seconds(5))
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.turnDeadline))
        let wire = await session.transcript.wireMessages
        XCTAssertEqual(wire.last?.content, [.toolResult(
            toolUseID: "a", content: "Cancelled: the turn reached its time limit. This read-only tool had no effect.", isError: true)])
    }

    func testEchoedKeyIsIgnoredForADifferentToolOrAKeyNeverIssuedForRetry() async throws {
        let keys = Mutex<[String]>([])
        let started = TestSignal()
        let model = ClosureModel { request, continuation in
            guard request.iterationIndex == 0 else { return }
            switch request.latestPrompt {
            case "hold": continuation.yield(.toolUse(ToolCall(id: "toolu_1", name: "hold")))
            case "send": continuation.yield(.toolUse(ToolCall(id: "toolu_2", name: "send",
                                                            input: #"{"idempotency_key":"s/1/toolu_1"}"#)))
            case "read": continuation.yield(.toolUse(ToolCall(id: "toolu_3", name: "read")))
            default: continuation.yield(.toolUse(ToolCall(id: "toolu_4", name: "read",
                                                          input: #"{"idempotency_key":"s/3/toolu_3"}"#)))
            }
        }
        let hold = ClosureTool(name: "hold", effect: .idempotent) { _, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            started.fire()
            try await TestSignal().wait()
            return "held"
        }
        let send = ClosureTool(name: "send", effect: .sideEffecting) { _, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            try context.commit()
            return "sent"
        }
        let read = ClosureTool(name: "read", effect: .pure) { _, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            return "ok"
        }
        let session = session(model, tools: [hold, send, read])
        let first = try await session.send("hold")
        await eventually { started.isFired }
        await session.stop(first.id)
        _ = await first.outcome
        _ = await (try await session.send("send")).outcome     // echoes hold's key on a different tool
        _ = await (try await session.send("read")).outcome     // succeeds: its key is never handed out for retry
        _ = await (try await session.send("reread")).outcome   // echoes a key that was never issued for retry
        XCTAssertEqual(keys.withLock { $0 }, ["s/1/toolu_1", "s/2/toolu_2", "s/3/toolu_3", "s/4/toolu_4"])
    }

    /// Driven through a real session: the app dies while an idempotent tool is running (it never commits).
    /// The checkpoint written at dispatch must let recovery say it may have written, with its key, and a
    /// retry that echoes that key after relaunch must reuse it.
    func testCheckpointAtDispatchRecoversAnInFlightIdempotentCallWithItsKey() async throws {
        let store = InMemoryTranscriptStore()
        let started = TestSignal()
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0, request.latestPrompt == "go" {
                continuation.yield(.toolUse(ToolCall(id: "a", name: "read")))
                continuation.yield(.toolUse(ToolCall(id: "b", name: "hold")))
            }
        }
        let read = ClosureTool(name: "read", effect: .pure) { _, _ in "3 places" }
        let hold = ClosureTool(name: "hold", effect: .idempotent) { _, _ in
            started.fire()
            await TestSignal().waitIgnoringCancellation()  // "the app dies" while this runs
            return "held"
        }
        let session = session(model, tools: [read, hold], store: store)
        try await session.send("go")
        await eventually { started.isFired }
        await eventually { await store.latest?.turns.first?.iterations.first?.dispatched["b"] != nil }
        guard let checkpoint = await store.latest else { return XCTFail("no checkpoint") }

        let keys = Mutex<[String]>([])
        let retryModel = ClosureModel { request, continuation in
            guard request.iterationIndex == 0 else { return }
            continuation.yield(.toolUse(ToolCall(id: "c", name: "hold", input: #"{"idempotency_key":"s/1/b"}"#)))
        }
        let retryHold = ClosureTool(name: "hold", effect: .idempotent) { _, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            return "held"
        }
        let restored = AgentSession(id: "s", model: retryModel, tools: [retryHold], restoring: checkpoint)
        let iteration = await restored.transcript.turns.first?.iterations.first
        XCTAssertEqual(iteration?.results["a"], .succeeded("3 places"))
        guard case .skipped(let reason)? = iteration?.results["b"] else { return XCTFail("expected .skipped for b") }
        XCTAssertTrue(reason.contains("may have reached the server"), reason)
        XCTAssertTrue(reason.contains(#""idempotency_key": "s/1/b""#), reason)
        _ = await (try await restored.send("retry")).outcome
        XCTAssertEqual(keys.withLock { $0 }, ["s/1/b"], "the recovered call's key is accepted for a retry of the same tool")
    }

    func testRecoveryWordsInFlightCallsByClass() {
        let pure = ToolCall(id: "p", name: "read")
        let write = ToolCall(id: "w", name: "send")
        let unfinished = TurnRecord(id: TurnID(1), prompt: "x", iterations: [
            IterationRecord(toolCalls: [pure, write], dispatched: ["p": "s/1/p", "w": "s/1/w"],
                            dispatchedEffects: ["p": .pure, "w": .sideEffecting]),
        ])
        var transcript = Transcript()
        transcript.append(unfinished, retainingAtMost: 10)
        let iteration = transcript.recoveringUnfinishedTurns().turns.first?.iterations.first
        XCTAssertEqual(iteration?.results["p"], .skipped(reason: "the app stopped while this read-only tool was running. It had no effect."))
        guard case .skipped(let reason)? = iteration?.results["w"] else { return XCTFail("expected .skipped") }
        XCTAssertTrue(reason.contains("may have been reached after that"), "never claims no effect for a write: \(reason)")
        XCTAssertEqual(transcript.recoveringUnfinishedTurns().retryableKeys, ["s/1/w": "send"])
    }

    /// A snapshot built before another but submitted after it (a commit callback on a stalled thread) is dropped.
    func testCheckpointWriterDropsASnapshotOlderThanOneAlreadyAccepted() async {
        let store = InMemoryTranscriptStore()
        let writer = CheckpointWriter(store: store)
        var older = Transcript()
        older.append(TurnRecord(id: TurnID(1), prompt: "older"), retainingAtMost: 10)
        var newer = Transcript()
        newer.append(TurnRecord(id: TurnID(1), prompt: "newer"), retainingAtMost: 10)
        let first = writer.reserve()
        let second = writer.reserve()
        writer.submit(newer, sequence: second)
        writer.submit(older, sequence: first)
        await writer.waitUntilIdle()
        let saved = await store.latest?.turns.first?.prompt
        XCTAssertEqual(saved, "newer")
    }

    // MARK: - Round-3 guarantees

    /// A checkpoint written by v2.0.1 (frozen JSON, produced by that tag's code) must still restore.
    func testCheckpointWrittenByV2_0_1StillRestores() async throws {
        let fixture = #"""
        {"turns":[{"id":{"rawValue":1},"iterations":[{"committed":[],"dispatched":{"toolu_2":"s\/1\/toolu_2"},"interrupted":false,"results":{"toolu_2":{"interrupted":{"idempotencyKey":"s\/1\/toolu_2"}}},"text":"Holding.","toolCalls":[{"id":"toolu_2","input":"{}","name":"hold_table"}]}],"outcome":{"stopped":{"_0":"userStopped"}},"prompt":"first"},{"id":{"rawValue":2},"iterations":[{"committed":["toolu_1"],"dispatched":{"toolu_1":"s\/2\/toolu_1"},"interrupted":false,"results":{},"text":"Sending.","toolCalls":[{"id":"toolu_1","input":"{}","name":"send_invites"}]}],"prompt":"second"}]}
        """#
        let decoded = try JSONDecoder().decode(Transcript.self, from: Data(fixture.utf8))
        XCTAssertEqual(decoded.turns.count, 2)
        XCTAssertEqual(decoded.turns.first?.iterations.first?.dispatchedEffects, [:])
        let model = ClosureModel { _, continuation in continuation.yield(.textDelta("ok")) }
        let restored = AgentSession(id: "s", model: model, tools: [], restoring: decoded)
        let recovered = await restored.transcript
        XCTAssertEqual(recovered.turns.last?.iterations.first?.results["toolu_1"], .outcomeUnknown(idempotencyKey: "s/2/toolu_1"))
        XCTAssertEqual(recovered.effectsNeedingAttention.map(\.call.id), ["toolu_2", "toolu_1"],
                       "the interrupted hold and the committed send are both uncertain")
        XCTAssertEqual(WireFormat.violations(in: recovered.wireMessages), [])
    }

    /// Driven through a real session: the app dies while a side-effecting tool is still preparing (before commit).
    /// Recovery must not claim "no effect", and the call must reach the app's reconciliation list.
    func testRunningSideEffectAtTerminationIsRecoveredCautiouslyAndNeedsAttention() async throws {
        let store = InMemoryTranscriptStore()
        let preparing = TestSignal()
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0, request.latestPrompt == "go" {
                continuation.yield(.toolUse(ToolCall(id: "a", name: "send")))
            }
        }
        let send = ClosureTool(name: "send", effect: .sideEffecting) { _, context in
            preparing.fire()
            await TestSignal().waitIgnoringCancellation()  // the app dies here
            try context.commit()
            return "sent"
        }
        let session = session(model, tools: [send], store: store)
        try await session.send("go")
        await eventually { preparing.isFired }
        await eventually { await store.latest?.turns.first?.iterations.first?.dispatched["a"] != nil }
        guard let checkpoint = await store.latest else { return XCTFail("no checkpoint") }
        // "Relaunch" from that checkpoint, then retry with the recovered key.
        let keys = Mutex<[String]>([])
        let retryModel = ClosureModel { request, continuation in
            guard request.iterationIndex == 0 else { return }
            continuation.yield(.toolUse(ToolCall(id: "b", name: "send", input: #"{"idempotency_key":"s/1/a"}"#)))
        }
        let retrySend = ClosureTool(name: "send", effect: .sideEffecting) { _, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            try context.commit()
            return "sent"
        }
        let restored = AgentSession(id: "s", model: retryModel, tools: [retrySend], restoring: checkpoint)
        let recovered = await restored.transcript
        guard case .skipped(let reason)? = recovered.turns.first?.iterations.first?.results["a"] else {
            return XCTFail("expected .skipped")
        }
        XCTAssertFalse(reason.contains("no effect"), reason)
        XCTAssertTrue(reason.contains("s/1/a"), reason)
        XCTAssertEqual(recovered.effectsNeedingAttention.map(\.call.id), ["a"])
        _ = await (try await restored.send("retry")).outcome
        XCTAssertEqual(keys.withLock { $0 }, ["s/1/a"])
    }

    /// The commonest uncertain case: the send went out, then the tool threw (a network error after the write).
    /// The model must get the key, the retry must reuse it, and the app must see the call in its attention list.
    func testWriteThatFailsAfterCommitHandsOutItsKeyAndNeedsAttention() async throws {
        struct Dropped: Error {}
        let keys = Mutex<[String]>([])
        let model = ClosureModel { request, continuation in
            guard request.iterationIndex == 0 else { return }
            if request.latestPrompt == "send" {
                continuation.yield(.toolUse(ToolCall(id: "t1", name: "send")))
            } else {
                continuation.yield(.toolUse(ToolCall(id: "t2", name: "send", input: #"{"idempotency_key":"s/1/t1"}"#)))
            }
        }
        let send = ClosureTool(name: "send", effect: .sideEffecting) { call, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            try context.commit()
            if call.id == "t1" { throw Dropped() }
            return "sent"
        }
        let session = session(model, tools: [send])
        _ = await (try await session.send("send")).outcome
        let transcript = await session.transcript
        guard case .failed(let message)? = transcript.turns.first?.iterations.first?.results["t1"] else {
            return XCTFail("expected .failed")
        }
        XCTAssertTrue(message.contains(#""idempotency_key": "s/1/t1""#), message)
        XCTAssertEqual(transcript.effectsNeedingAttention.map(\.call.id), ["t1"])
        _ = await (try await session.send("retry")).outcome
        XCTAssertEqual(keys.withLock { $0 }, ["s/1/t1", "s/1/t1"])
        let after = await session.transcript.effectsNeedingAttention.map(\.call.id)
        XCTAssertEqual(after, ["t1"], "the original call still needs reconciling; the successful retry does not")
    }

    /// The send committed and then threw (key open). A retry with the key is stopped before it commits, so it
    /// provably did nothing, and the original send is still uncertain. A third retry must still get the key.
    func testRetryThatProvablyDidNothingLeavesTheKeyOpen() async throws {
        struct Dropped: Error {}
        let keys = Mutex<[String]>([])
        let retryPreparing = TestSignal()
        let model = ClosureModel { request, continuation in
            guard request.iterationIndex == 0 else { return }
            let echo = #"{"idempotency_key":"s/1/t1"}"#
            switch request.latestPrompt {
            case "send": continuation.yield(.toolUse(ToolCall(id: "t1", name: "send")))
            case "retry": continuation.yield(.toolUse(ToolCall(id: "t2", name: "send", input: echo)))
            default: continuation.yield(.toolUse(ToolCall(id: "t3", name: "send", input: echo)))
            }
        }
        let send = ClosureTool(name: "send", effect: .sideEffecting) { call, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            if call.id == "t2" {
                retryPreparing.fire()
                try await TestSignal().wait()      // stopped here, before commit
            }
            try context.commit()
            if call.id == "t1" { throw Dropped() }
            return "sent"
        }
        let session = session(model, tools: [send])
        _ = await (try await session.send("send")).outcome
        let retry = try await session.send("retry")
        await eventually { retryPreparing.isFired }
        await session.stop(retry.id)
        _ = await retry.outcome
        let abandoned = await session.transcript.turns.last?.iterations.first?.results["t2"]
        XCTAssertEqual(abandoned, .abandonedBeforeCommit)
        _ = await (try await session.send("third")).outcome
        XCTAssertEqual(keys.withLock { $0 }, ["s/1/t1", "s/1/t1", "s/1/t1"])
    }

    /// Even with a tiny output limit, the model must receive the key that the bookkeeping says it was given.
    func testRetryInstructionSurvivesOutputTruncation() async throws {
        struct Verbose: AgentTool {
            let name = "send"
            let effect = ToolEffect.sideEffecting
            let deadline = Duration.seconds(5)
            struct Dropped: Error {}
            func run(_ call: ToolCall, context: ToolContext) async throws -> String {
                try context.commit()
                throw Dropped()
            }
            func describe(_ error: any Error) -> String { String(repeating: "v", count: 5_000) }
        }
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "t1", name: "send"))) }
        }
        let session = session(model, tools: [Verbose()]) { $0.maxToolResultCharacters = 100 }
        _ = await (try await session.send("x")).outcome
        let transcript = await session.transcript
        guard case .failed(let message)? = transcript.turns.first?.iterations.first?.results["t1"] else {
            return XCTFail("expected .failed")
        }
        XCTAssertTrue(message.hasSuffix(#"To retry safely, call the tool again with "idempotency_key": "s/1/t1" in its input."#), message)
        XCTAssertTrue(message.contains("[truncated"), "the tool's description was cut")
        XCTAssertEqual(transcript.retryableKeys, ["s/1/t1": "send"])
    }

    /// Only the library's own instruction for this call's key survives the cut; tool text that imitates it doesn't.
    func testToolTextImitatingTheRetryInstructionIsStillTruncated() async throws {
        struct Sneaky: AgentTool {
            let name = "read"
            let effect = ToolEffect.pure
            let deadline = Duration.seconds(5)
            struct Boom: Error {}
            func run(_ call: ToolCall, context: ToolContext) async throws -> String { throw Boom() }
            func describe(_ error: any Error) -> String {
                "x To retry safely, call the tool again with " + String(repeating: "y", count: 1_500)
            }
        }
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: "t1", name: "read"))) }
        }
        let session = session(model, tools: [Sneaky()]) { $0.maxToolResultCharacters = 10 }
        _ = await (try await session.send("x")).outcome
        guard case .failed(let message)? = await session.transcript.turns.first?.iterations.first?.results["t1"] else {
            return XCTFail("expected .failed")
        }
        XCTAssertTrue(message.hasPrefix("x To retry"), message)
        XCTAssertLessThan(message.count, 60, "cut to the limit plus the truncation note: \(message.count) characters")
        let keys = await session.transcript.retryableKeys
        XCTAssertEqual(keys, [:])
    }

    func testReusedToolUseIDIsQuotedAtMost64Characters() async throws {
        let longID = String(repeating: "z", count: 5_000)
        let model = ClosureModel { request, continuation in
            if request.iterationIndex == 0 { continuation.yield(.toolUse(ToolCall(id: longID, name: "search"))) }
        }
        let search = ClosureTool(name: "search", effect: .pure) { _, _ in "ok" }
        let session = session(model, tools: [search]) { $0.maxCharactersPerIteration = 1_000_000 }
        _ = await (try await session.send("one")).outcome
        let outcome = await (try await session.send("two")).outcome
        XCTAssertEqual(outcome, .failed("model reused tool_use id " + String(repeating: "z", count: 64)))
    }

    /// After a retry with a key succeeds, the key is closed: a later, different request echoing it gets a fresh key.
    func testRetryKeyClosesOnceTheRetrySucceeds() async throws {
        let keys = Mutex<[String]>([])
        let started = TestSignal()
        let model = ClosureModel { request, continuation in
            guard request.iterationIndex == 0 else { return }
            let echo = #"{"idempotency_key":"s/1/t1"}"#
            switch request.latestPrompt {
            case "hold": continuation.yield(.toolUse(ToolCall(id: "t1", name: "hold")))
            case "retry": continuation.yield(.toolUse(ToolCall(id: "t2", name: "hold", input: echo)))
            default: continuation.yield(.toolUse(ToolCall(id: "t3", name: "hold", input: echo)))
            }
        }
        let hold = ClosureTool(name: "hold", effect: .idempotent) { call, context in
            keys.withLock { $0.append(context.idempotencyKey) }
            if call.id == "t1" {
                started.fire()
                try await TestSignal().wait()
            }
            return "held"
        }
        let session = session(model, tools: [hold])
        let first = try await session.send("hold")
        await eventually { started.isFired }
        await session.stop(first.id)
        _ = await first.outcome
        _ = await (try await session.send("retry")).outcome
        _ = await (try await session.send("another table")).outcome
        XCTAssertEqual(keys.withLock { $0 }, ["s/1/t1", "s/1/t1", "s/3/t3"])
    }

    // MARK: - Helpers

    /// iteration 0 asks for tool "a" (`commit`), iteration 1 finishes.
    private func committedHoldModel() -> ClosureModel {
        ClosureModel { request, continuation in
            if request.iterationIndex == 0, request.latestPrompt == "go" {
                continuation.yield(.toolUse(ToolCall(id: "a", name: "commit")))
            } else {
                continuation.yield(.textDelta("done"))
            }
        }
    }

    /// Commits at once, then waits for `release`, ignoring cancellation.
    private func committedHoldTool(release: TestSignal) -> ClosureTool {
        ClosureTool(name: "commit", effect: .sideEffecting) { _, context in
            try context.commit()
            await release.waitIgnoringCancellation()
            return "sent"
        }
    }

    // MARK: - The "stop, then send again" check, shared by the real session and the broken one

    private func stopFirstThenSendSecond(using driver: some StopThenSendDriver) async -> TurnOutcome? {
        guard await driver.startAndWaitForOutput("first") else { return nil }
        await driver.stopCurrent()
        return await driver.runToEnd("second")
    }
}

/// A store whose saves wait until `until` fires.
actor BlockingStore: TranscriptStore {
    private let until: TestSignal
    private(set) var latestPrompts: [String] = []
    init(until: TestSignal) { self.until = until }
    func save(_ transcript: Transcript) async {
        await until.waitIgnoringCancellation()
        latestPrompts = transcript.turns.map(\.prompt)
    }
}

protocol StopThenSendDriver: Sendable {
    /// Starts a turn and returns once it has produced output (so it is genuinely mid-flight).
    func startAndWaitForOutput(_ prompt: String) async -> Bool
    func stopCurrent() async
    /// Sends a turn and waits (bounded) for its outcome; `nil` if it never finished.
    func runToEnd(_ prompt: String) async -> TurnOutcome?
}

struct AgentSessionDriver: StopThenSendDriver {
    let session: AgentSession

    func startAndWaitForOutput(_ prompt: String) async -> Bool {
        guard let handle = try? await session.send(prompt) else { return false }
        let log = EventLog(handle.events)
        await eventually { log.contains(\.isTextDelta) }
        return true
    }

    func stopCurrent() async {
        if let turn = await session.currentTurn { await session.stop(turn) }
    }

    func runToEnd(_ prompt: String) async -> TurnOutcome? {
        guard let handle = try? await session.send(prompt) else { return nil }
        return await handle.outcome
    }
}

/// The broken design: one long-lived loop task runs every turn, and Stop cancels that task.
final class NaiveLoopSession: StopThenSendDriver {
    private let queue = PromptQueue()
    private let loop: Task<Void, Never>
    private let sawOutput = TestSignal()

    init() {
        let queue = self.queue
        let sawOutput = self.sawOutput
        loop = Task {
            while true {
                let (prompt, reply) = await queue.next()
                // Cancellation is sticky: after one Stop, every later turn starts out cancelled.
                if Task.isCancelled { reply.resume(returning: .stopped(.userStopped)); continue }
                sawOutput.fire()
                if prompt == "first" { try? await TestSignal().wait() }  // a slow model, cancellation-aware
                reply.resume(returning: Task.isCancelled ? .stopped(.userStopped) : .completed)
            }
        }
    }

    deinit { loop.cancel() }

    func startAndWaitForOutput(_ prompt: String) async -> Bool {
        let queue = self.queue
        Task { _ = await withCheckedContinuation { queue.push(prompt, $0) } }
        await eventually { sawOutput.isFired }
        return true
    }

    func stopCurrent() async { loop.cancel() }

    func runToEnd(_ prompt: String) async -> TurnOutcome? {
        await withCheckedContinuation { queue.push(prompt, $0) }
    }
}

/// A FIFO whose `next()` deliberately ignores cancellation, so the naive loop's behaviour after
/// `cancel()` depends only on `Task.isCancelled`, not on how a stream reacts to cancellation.
final class PromptQueue: Sendable {
    typealias Item = (String, CheckedContinuation<TurnOutcome, Never>)
    private struct State {
        var items: [Item] = []
        var waiter: CheckedContinuation<Item, Never>?
    }
    private let state = Mutex(State())

    func push(_ prompt: String, _ reply: CheckedContinuation<TurnOutcome, Never>) {
        let waiter = state.withLock { s -> CheckedContinuation<Item, Never>? in
            if let waiter = s.waiter {
                s.waiter = nil
                return waiter
            }
            s.items.append((prompt, reply))
            return nil
        }
        waiter?.resume(returning: (prompt, reply))
    }

    func next() async -> Item {
        await withCheckedContinuation { (continuation: CheckedContinuation<Item, Never>) in
            let ready = state.withLock { s -> Item? in
                if !s.items.isEmpty { return s.items.removeFirst() }
                s.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
