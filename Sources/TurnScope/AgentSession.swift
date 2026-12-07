import Synchronization

/// Persists transcript checkpoints. Implementations handle their own errors.
public protocol TranscriptStore: Sendable {
    func save(_ transcript: Transcript) async
}

/// Keeps the latest checkpoint in memory. Useful for tests and previews.
public actor InMemoryTranscriptStore: TranscriptStore {
    public private(set) var latest: Transcript?
    public private(set) var saveCount = 0
    public init() {}
    public func save(_ transcript: Transcript) {
        latest = transcript
        saveCount = saveCount.addingSaturating(1)
    }
}

/// Writes checkpoints one at a time, newest wins. `submit` never blocks, so a slow store delays only
/// persistence, never a turn. Every checkpoint carries a sequence number reserved when its snapshot was
/// built; one older than a checkpoint already accepted is dropped. While a save is in flight, newer
/// checkpoints replace each other and the newest is written next, so the store never moves backwards.
final class CheckpointWriter: Sendable {
    private struct State {
        var nextSequence: UInt64 = 1
        var newestAccepted: UInt64 = 0
        var pending: Transcript?
        var isWriting = false
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }
    private let store: (any TranscriptStore)?
    private let state = Mutex(State())

    init(store: (any TranscriptStore)?) {
        self.store = store
    }

    /// Reserves the sequence number for a snapshot about to be built.
    func reserve() -> UInt64 {
        state.withLock { s in
            let sequence = s.nextSequence
            s.nextSequence = s.nextSequence.incrementedSaturating
            return sequence
        }
    }

    func submit(_ transcript: Transcript, sequence: UInt64) {
        guard let store else { return }
        let startWriter = state.withLock { s -> Bool in
            guard sequence > s.newestAccepted else { return false }  // built before one already accepted
            s.newestAccepted = sequence
            s.pending = transcript
            guard !s.isWriting else { return false }
            s.isWriting = true
            return true
        }
        guard startWriter else { return }
        Task { [self] in
            while let next = takePending() {
                await store.save(next)
            }
        }
    }

    /// Returns the next checkpoint, or `nil` (and wakes `waitUntilIdle` callers) when there is none.
    private func takePending() -> Transcript? {
        let (next, waiters) = state.withLock { s -> (Transcript?, [CheckedContinuation<Void, Never>]) in
            if let next = s.pending {
                s.pending = nil
                return (next, [])
            }
            s.isWriting = false
            let waiters = s.idleWaiters
            s.idleWaiters = []
            return (nil, waiters)
        }
        waiters.forEach { $0.resume() }
        return next
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let idle = state.withLock { s -> Bool in
                guard s.isWriting else { return true }
                s.idleWaiters.append(continuation)
                return false
            }
            if idle { continuation.resume() }
        }
    }
}

/// A running turn, as returned by `AgentSession.send(_:policy:)`.
public struct TurnHandle: Sendable {
    public let id: TurnID
    /// Ends with `.ended(outcome)`.
    public let events: AsyncStream<TurnEvent>
    let task: Task<TurnOutcome, Never>

    /// Waits for the turn to finish, however it ends.
    public var outcome: TurnOutcome {
        get async { await task.value }
    }
}

/// A long-lived conversation in which every user turn is its own cancellation domain.
///
/// The session never runs turns in its own task. Each turn gets a fresh unstructured `Task`, so
/// cancelling it (Stop, a superseding prompt, the turn deadline) ends that turn only: the session,
/// whatever task called `stop`, and the next turn are untouched. That is the problem SE-0568
/// (task cancellation scopes) addresses for code that runs inside one task, where today cancellation is
/// sticky: once a task is cancelled, `Task.isCancelled` stays `true` for the rest of its life, so a
/// session loop that implements Stop by cancelling itself can never run another turn.
///
/// Turns run strictly one after another: a new turn first waits for the previous one to finish
/// draining (bounded by `postCommitGrace` once it is stopped), so it always sees the previous turn's
/// final record, including any `tool_result` that a stop synthesized.
public actor AgentSession {
    public struct Configuration: Sendable {
        /// Model responses per turn before the turn fails. Clamped to 1 ... 100.
        public var maxIterationsPerTurn: Int = 8
        /// Tool calls per model response before the turn fails. Clamped to 1 ... 128.
        public var maxToolCallsPerIteration: Int = 16
        /// Characters per model response (assistant text plus each tool call's id, name and input) before the turn fails.
        /// Clamped to 1 ... 1,000,000.
        public var maxCharactersPerIteration: Int = 100_000
        /// Characters kept from each tool's output or error text; the rest is cut. Clamped to 1 ... 1,000,000.
        public var maxToolResultCharacters: Int = 20_000
        /// Turns kept in the transcript; older turns are dropped whole. Clamped to 1 ... 10,000.
        public var maxRetainedTurns: Int = 50
        /// A turn still running after this long is stopped with `.turnDeadline`. Clamped to 1 ms ... 1 h.
        public var turnDeadline: Duration = .seconds(120)
        /// How long a stop waits for a tool that already committed. Clamped to 1 ms ... 1 h.
        public var postCommitGrace: Duration = .seconds(2)

        public init() {}
    }

    /// What `send` does when a turn is already running.
    public enum SendPolicy: Sendable {
        /// Stop the running turn with `.superseded`, then start the new one once it has drained.
        case supersedeRunningTurn
        /// Throw `SessionError.turnInProgress`.
        case rejectIfRunning
    }

    public enum SessionError: Error, Equatable {
        case turnInProgress(TurnID)
        case sessionClosed
        case emptyPrompt
    }

    private struct LiveTurn {
        let task: Task<TurnOutcome, Never>
        let stopFlag: StopFlag
        let events: AsyncStream<TurnEvent>.Continuation
    }

    public nonisolated let id: String
    public private(set) var transcript: Transcript
    /// The most recently started turn, until it finishes.
    public private(set) var currentTurn: TurnID?
    /// How many times a turn deadline fired (whether or not it was the reason that stopped the turn).
    private(set) var deadlineFirings = 0

    private let runner: TurnRunner
    private let clock: any TurnClock
    private let turnDeadline: Duration
    private let maxRetainedTurns: Int
    private let writer: CheckpointWriter
    /// Turns that have started and not yet finished: the current one plus any still draining after a stop.
    private var live: [TurnID: LiveTurn] = [:]
    /// The last turn started; the next turn waits for it so turns never interleave.
    private var tail: Task<TurnOutcome, Never>?
    private var nextTurnNumber: UInt64
    private var isClosed = false

    /// - Parameter restoring: a transcript to resume, typically decoded from the store's last checkpoint.
    ///   Turns that were still running when it was written are recovered first
    ///   (`Transcript.recoveringUnfinishedTurns()`), and turn numbers continue after the last one.
    public init(
        id: String,
        model: any ModelClient,
        tools: [any AgentTool],
        clock: any TurnClock = SystemTurnClock(),
        configuration: Configuration = Configuration(),
        store: (any TranscriptStore)? = nil,
        restoring: Transcript? = nil
    ) {
        self.id = id
        self.clock = clock
        self.turnDeadline = Limits.clamp(configuration.turnDeadline)
        self.maxRetainedTurns = Limits.count(configuration.maxRetainedTurns, ceiling: 10_000)
        self.writer = CheckpointWriter(store: store)
        let restored = restoring?.recoveringUnfinishedTurns() ?? Transcript()
        self.transcript = restored
        self.nextTurnNumber = (restored.turns.map(\.id.rawValue).max() ?? 0).incrementedSaturating
        // Later tools win on duplicate names, so the registry is well-defined for any input.
        let registry = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { _, later in later })
        self.runner = TurnRunner(
            sessionID: id,
            model: model,
            tools: registry,
            executor: ToolExecutor(clock: clock, postCommitGrace: configuration.postCommitGrace),
            maxIterations: Limits.count(configuration.maxIterationsPerTurn, ceiling: 100),
            maxToolCallsPerIteration: Limits.count(configuration.maxToolCallsPerIteration, ceiling: 128),
            maxCharactersPerIteration: Limits.count(configuration.maxCharactersPerIteration, ceiling: 1_000_000),
            maxToolResultCharacters: Limits.count(configuration.maxToolResultCharacters, ceiling: 1_000_000)
        )
    }

    /// Starts a turn. Synchronous on purpose: all bookkeeping happens before any suspension point,
    /// so two concurrent `send` calls can never both see "no turn running".
    @discardableResult
    public func send(_ prompt: String, policy: SendPolicy = .supersedeRunningTurn) throws(SessionError) -> TurnHandle {
        guard !isClosed else { throw .sessionClosed }
        guard !prompt.allSatisfy(\.isWhitespace) else { throw .emptyPrompt }
        if let running = currentTurn {
            switch policy {
            case .rejectIfRunning: throw .turnInProgress(running)
            case .supersedeRunningTurn: requestStop(running, reason: .superseded)
            }
        }

        let turnID = TurnID(nextTurnNumber)
        nextTurnNumber = nextTurnNumber.incrementedSaturating  // 2^64 turns: unreachable in practice
        let (events, continuation) = AsyncStream.makeStream(of: TurnEvent.self)
        let stopFlag = StopFlag()
        let previous = tail
        let runner = self.runner
        let clock = self.clock
        let deadline = turnDeadline
        let retained = maxRetainedTurns
        let writer = self.writer

        let task = Task<TurnOutcome, Never> { [weak self] in
            // Waiting is not cancellable, which is intended: a turn stopped while queued still records
            // itself (as stopped, with no output) after the previous turn, keeping the history in order.
            _ = await previous?.value
            guard let session = self else {
                continuation.yield(.ended(.stopped(.sessionClosed)))
                continuation.finish()
                return .stopped(.sessionClosed)
            }
            let deadlineTimer = Task { [weak session] in
                try? await clock.sleep(for: deadline)
                guard !Task.isCancelled else { return }
                await session?.expire(turnID)
            }
            // Turns are serialized, so nothing else changes the transcript while this turn runs.
            let history = await session.transcript
            let record = await runner.run(
                id: turnID, prompt: prompt, history: history, events: continuation, stopFlag: stopFlag,
                checkpoint: CheckpointSink(
                    reserve: { writer.reserve() },
                    submit: { inProgress, sequence in
                        var snapshot = history
                        snapshot.append(inProgress, retainingAtMost: retained)
                        writer.submit(snapshot, sequence: sequence)
                    }
                )
            )
            deadlineTimer.cancel()
            await session.finish(record)
            let outcome = record.outcome ?? .failed("turn ended without an outcome")
            continuation.yield(.ended(outcome))
            continuation.finish()
            return outcome
        }

        live[turnID] = LiveTurn(task: task, stopFlag: stopFlag, events: continuation)
        tail = task
        currentTurn = turnID
        return TurnHandle(id: turnID, events: events, task: task)
    }

    /// Stops one turn. Returns `false` if that turn already finished or was already stopped, so a late
    /// tap on Stop for turn 3 can never stop turn 4.
    @discardableResult
    public func stop(_ turn: TurnID) -> Bool {
        requestStop(turn, reason: .userStopped)
    }

    /// Stops every live turn and refuses new ones. The transcript stays readable.
    public func close() {
        isClosed = true
        for turnID in live.keys.sorted() { requestStop(turnID, reason: .sessionClosed) }
    }

    /// Waits until every started turn has finished and been recorded, and every checkpoint has been saved.
    public func drain() async {
        _ = await tail?.value
        await writer.waitUntilIdle()
    }

    @discardableResult
    private func requestStop(_ turnID: TurnID, reason: StopReason) -> Bool {
        guard let turn = live[turnID], turn.stopFlag.request(reason) else { return false }
        turn.events.yield(.stopRequested(reason))
        turn.task.cancel()
        return true
    }

    private func expire(_ turnID: TurnID) {
        deadlineFirings = deadlineFirings.addingSaturating(1)
        requestStop(turnID, reason: .turnDeadline)
    }

    /// Not async: the checkpoint is handed to the writer without waiting, so a slow store cannot delay
    /// `.ended` or the next turn.
    private func finish(_ record: TurnRecord) {
        transcript.append(record, retainingAtMost: maxRetainedTurns)
        live[record.id] = nil
        if currentTurn == record.id { currentTurn = nil }
        writer.submit(transcript, sequence: writer.reserve())
    }
}
