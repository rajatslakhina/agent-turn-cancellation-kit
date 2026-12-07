import Synchronization
import XCTest
@testable import TurnScope

/// Polls `condition` until it holds, failing the test after `timeout`. Used only to wait for
/// background work to *reach* a state; every assertion is made on the state itself afterwards.
func eventually(
    timeout: Duration = .seconds(5),
    file: StaticString = #filePath, line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < timeout {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("condition not reached within \(timeout)", file: file, line: line)
}

/// A one-shot latch. `wait()` honours cancellation; `waitIgnoringCancellation()` deliberately does not,
/// to model a tool that never checks for cancellation.
final class TestSignal: Sendable {
    private struct State {
        var fired = false
        var nextID: UInt64 = 0
        var waiters: [UInt64: CheckedContinuation<Void, any Error>] = [:]
        var stubborn: [CheckedContinuation<Void, Never>] = []
        var cancelledEarly: Set<UInt64> = []
    }
    private let state = Mutex(State())

    var isFired: Bool { state.withLock { $0.fired } }

    func fire() {
        let (waiters, stubborn) = state.withLock { s -> ([CheckedContinuation<Void, any Error>], [CheckedContinuation<Void, Never>]) in
            s.fired = true
            let taken = (Array(s.waiters.values), s.stubborn)
            s.waiters = [:]
            s.stubborn = []
            return taken
        }
        waiters.forEach { $0.resume() }
        stubborn.forEach { $0.resume() }
    }

    func wait() async throws {
        let id = state.withLock { s -> UInt64 in
            s.nextID += 1
            return s.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resume, cancel, park }
                let action = state.withLock { s -> Action in
                    if s.fired { return .resume }
                    if s.cancelledEarly.remove(id) != nil { return .cancel }
                    s.waiters[id] = continuation
                    return .park
                }
                switch action {
                case .resume: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .park: break
                }
            }
        } onCancel: {
            let parked = state.withLock { s -> CheckedContinuation<Void, any Error>? in
                if let parked = s.waiters.removeValue(forKey: id) { return parked }
                if !s.fired { s.cancelledEarly.insert(id) }
                return nil
            }
            parked?.resume(throwing: CancellationError())
        }
    }

    func waitIgnoringCancellation() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let fired = state.withLock { s -> Bool in
                if s.fired { return true }
                s.stubborn.append(continuation)
                return false
            }
            if fired { continuation.resume() }
        }
    }
}

/// A clock that only moves when the test calls `advance(by:)`.
final class ManualClock: TurnClock {
    private struct Sleeper {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var now: Duration = .zero
        var nextID: UInt64 = 0
        var sleepers: [UInt64: Sleeper] = [:]
        var cancelledEarly: Set<UInt64> = []
    }
    private let state = Mutex(State())

    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(for duration: Duration) async throws {
        let id = state.withLock { s -> UInt64 in
            s.nextID += 1
            return s.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resume, cancel, park }
                let action = state.withLock { s -> Action in
                    if s.cancelledEarly.remove(id) != nil { return .cancel }
                    if duration <= .zero { return .resume }
                    s.sleepers[id] = Sleeper(deadline: s.now + duration, continuation: continuation)
                    return .park
                }
                switch action {
                case .resume: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .park: break
                }
            }
        } onCancel: {
            let parked = state.withLock { s -> CheckedContinuation<Void, any Error>? in
                if let parked = s.sleepers.removeValue(forKey: id) { return parked.continuation }
                s.cancelledEarly.insert(id)
                return nil
            }
            parked?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { s -> [CheckedContinuation<Void, any Error>] in
            s.now += duration
            let ready = s.sleepers.filter { $0.value.deadline <= s.now }
            ready.keys.forEach { s.sleepers[$0] = nil }
            return ready.values.sorted { $0.deadline < $1.deadline }.map(\.continuation)
        }
        due.forEach { $0.resume() }
    }
}

/// A clock whose sleeps return at once (still honouring cancellation).
struct InstantClock: TurnClock {
    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        await Task.yield()
    }
}

/// A model driven by a closure, recording every request it receives. After the closure returns it yields
/// `.end` (unless `endsResponses` is false, to model a transport that drops the stream silently).
final class ClosureModel: ModelClient {
    typealias Body = @Sendable (ModelRequest, AsyncThrowingStream<ModelEvent, any Error>.Continuation) async throws -> Void
    private let body: Body
    private let log = Mutex<[ModelRequest]>([])

    private let endsResponses: Bool

    init(endsResponses: Bool = true, _ body: @escaping Body) {
        self.endsResponses = endsResponses
        self.body = body
    }

    var requests: [ModelRequest] { log.withLock { $0 } }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        log.withLock { $0.append(request) }
        let body = self.body
        let endsResponses = self.endsResponses
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    try await body(request, continuation)
                    if endsResponses { continuation.yield(.end) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }
}

/// A tool driven by a closure.
struct ClosureTool: AgentTool {
    let name: String
    let effect: ToolEffect
    var deadline: Duration = .seconds(60)
    let body: @Sendable (ToolCall, ToolContext) async throws -> String

    func run(_ call: ToolCall, context: ToolContext) async throws -> String {
        try await body(call, context)
    }
}

/// Records when a task finishes, so a test can assert that it has *not* finished yet.
final class Completion: Sendable {
    private let signal = TestSignal()
    init<T: Sendable>(of task: Task<T, Never>) {
        let signal = self.signal
        Task {
            _ = await task.value
            signal.fire()
        }
    }
    var isDone: Bool { signal.isFired }
}

/// Counts effects that really happened.
final class Counter: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

/// Collects a turn's events in the background so a test can wait for one and then assert on all of them.
final class EventLog: Sendable {
    private final class Storage: Sendable {
        let events = Mutex<[TurnEvent]>([])
    }
    private let storage = Storage()

    init(_ stream: AsyncStream<TurnEvent>) {
        let storage = self.storage
        Task {
            for await event in stream { storage.events.withLock { $0.append(event) } }
        }
    }

    var all: [TurnEvent] { storage.events.withLock { $0 } }

    func contains(_ predicate: @Sendable (TurnEvent) -> Bool) -> Bool { all.contains(where: predicate) }
}

extension TurnEvent {
    var isTextDelta: Bool { if case .textDelta = self { true } else { false } }
    var isToolStarted: Bool { if case .toolStarted = self { true } else { false } }
    var isToolCommitted: Bool { if case .toolCommitted = self { true } else { false } }
    var isEnded: Bool { if case .ended = self { true } else { false } }
}
