/// Persists the transcript after every turn, including stopped ones. Implementations handle their own errors.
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
/// (task cancellation scopes, in review) addresses for code that runs inside one task, where today
/// cancellation is sticky: once a task is cancelled, `Task.isCancelled` stays `true` for the rest of
/// its life, so a session loop that implements Stop by cancelling itself can never run another turn.
///
/// Turns run strictly one after another: a new turn first waits for the previous one to finish
/// draining (bounded by `postCommitGrace` once it is stopped), so it always sees the previous turn's
/// final record, including any `tool_result` that a stop synthesized.
public actor AgentSession {
    public struct Configuration: Sendable {
        /// Model responses per turn before the turn fails. Values below 1 are treated as 1.
        public var maxIterationsPerTurn: Int = 8
        /// Tool calls per model response before the turn fails. Values below 1 are treated as 1.
        public var maxToolCallsPerIteration: Int = 16
        /// Characters of assistant text per model response before the turn fails. Values below 1 are treated as 1.
        public var maxCharactersPerIteration: Int = 100_000
        /// Turns kept in the transcript; older turns are dropped whole. Values below 1 are treated as 1.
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
    public private(set) var transcript = Transcript()
    /// The most recently started turn, until it finishes.
    public private(set) var currentTurn: TurnID?

    private let runner: TurnRunner
    private let clock: any TurnClock
    private let configuration: Configuration
    private let store: (any TranscriptStore)?
    /// Turns that have started and not yet finished: the current one plus any still draining after a stop.
    private var live: [TurnID: LiveTurn] = [:]
    /// The last turn started; the next turn waits for it so turns never interleave.
    private var tail: Task<TurnOutcome, Never>?
    private var nextTurnNumber: UInt64 = 1
    private var isClosed = false

    public init(
        id: String,
        model: any ModelClient,
        tools: [any AgentTool],
        clock: any TurnClock = SystemTurnClock(),
        configuration: Configuration = Configuration(),
        store: (any TranscriptStore)? = nil
    ) {
        self.id = id
        self.clock = clock
        self.configuration = configuration
        self.store = store
        // Later tools win on duplicate names, so the registry is well-defined for any input.
        let registry = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { _, later in later })
        self.runner = TurnRunner(
            sessionID: id,
            model: model,
            tools: registry,
            executor: ToolExecutor(clock: clock, postCommitGrace: configuration.postCommitGrace),
            maxIterations: Limits.atLeastOne(configuration.maxIterationsPerTurn),
            maxToolCallsPerIteration: Limits.atLeastOne(configuration.maxToolCallsPerIteration),
            maxCharactersPerIteration: Limits.atLeastOne(configuration.maxCharactersPerIteration)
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
        let deadline = Limits.clamp(configuration.turnDeadline)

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
            let history = await session.transcript
            let record = await runner.run(
                id: turnID, prompt: prompt, history: history, events: continuation, stopFlag: stopFlag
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

    /// Waits until every started turn has finished and been recorded.
    public func drain() async {
        _ = await tail?.value
    }

    @discardableResult
    private func requestStop(_ turnID: TurnID, reason: StopReason) -> Bool {
        guard let turn = live[turnID], turn.stopFlag.request(reason) else { return false }
        turn.events.yield(.stopRequested(reason))
        turn.task.cancel()
        return true
    }

    private func expire(_ turnID: TurnID) {
        requestStop(turnID, reason: .turnDeadline)
    }

    private func finish(_ record: TurnRecord) async {
        transcript.append(record, retainingAtMost: configuration.maxRetainedTurns)
        live[record.id] = nil
        if currentTurn == record.id { currentTurn = nil }
        // Reentrancy: the snapshot is taken before the await, so a later turn's `finish` cannot change
        // what this save writes; saves can still complete out of order, which is why turns are serialized.
        let snapshot = transcript
        await store?.save(snapshot)
    }
}
