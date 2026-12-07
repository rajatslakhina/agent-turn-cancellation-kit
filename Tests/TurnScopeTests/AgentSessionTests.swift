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
        XCTAssertTrue(request.messages.contains { $0.content.contains(.text("Partial\n\n" + WireFormat.interruptionMarker)) })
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

    func testTurnDeadlineStopsTheTurnWithTurnDeadline() async throws {
        let clock = ManualClock()
        let session = session(chattyModel(hold: TestSignal()), clock: clock) { $0.turnDeadline = .seconds(5) }
        let handle = try await session.send("hi")
        await eventually { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(5))
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.turnDeadline))
    }

    func testFirstStopReasonWinsOverALaterDeadline() async throws {
        let clock = ManualClock()
        let proceed = TestSignal()
        let model = ClosureModel { _, continuation in
            continuation.yield(.textDelta("x"))
            await proceed.waitIgnoringCancellation()  // keeps the turn alive after the stop
        }
        let session = session(model, clock: clock) { $0.turnDeadline = .seconds(5) }
        let handle = try await session.send("hi")
        await eventually { clock.sleeperCount == 1 }
        await session.stop(handle.id)
        clock.advance(by: .seconds(5))
        proceed.fire()
        let outcome = await handle.outcome
        XCTAssertEqual(outcome, .stopped(.userStopped))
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
        let outcome = await (try await session.send("big")).outcome
        XCTAssertEqual(outcome, .failed("model response exceeded 7 characters"))
    }

    func testTooManyToolCallsInOneResponseFailsTheTurn() async throws {
        let model = ClosureModel { _, continuation in
            for index in 0..<3 { continuation.yield(.toolUse(ToolCall(id: "t\(index)", name: "search"))) }
        }
        let session = session(model) { $0.maxToolCallsPerIteration = 2 }
        let outcome = await (try await session.send("many")).outcome
        XCTAssertEqual(outcome, .failed("model requested more than 2 tools in one response"))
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
        XCTAssertEqual(iteration?.interrupted, false)
    }

    func testStoreReceivesACheckpointThatIncludesTheStoppedTurn() async throws {
        let store = InMemoryTranscriptStore()
        let session = session(chattyModel(hold: TestSignal()), store: store)
        let handle = try await session.send("hi")
        let log = EventLog(handle.events)
        await eventually { log.contains(\.isTextDelta) }
        await session.stop(handle.id)
        _ = await handle.outcome
        let saved = await store.latest
        XCTAssertEqual(saved?.turns.first?.outcome, .stopped(.userStopped))
        XCTAssertEqual(saved?.turns.first?.iterations.first?.text, "Hello")
        let saves = await store.saveCount
        XCTAssertEqual(saves, 1)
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

    // MARK: - The "stop, then send again" check, shared by the real session and the broken one

    private func stopFirstThenSendSecond(using driver: some StopThenSendDriver) async -> TurnOutcome? {
        guard await driver.startAndWaitForOutput("first") else { return nil }
        await driver.stopCurrent()
        return await driver.runToEnd("second")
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
