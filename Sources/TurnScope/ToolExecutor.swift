/// Runs one tool call with a commit-aware deadline and class-specific stop semantics.
///
/// Why not just `withDeadline` or child-task cancellation: both cancel the operation whether or not
/// it has passed its point of no return. Cancelling an email send *after* the SMTP handshake does not
/// un-send it; it only means the app no longer knows whether it went out. So the tool runs in its own
/// unstructured task that does **not** inherit the turn's cancellation, and a supervisor decides what a
/// stop or a deadline means by asking the tool's `CommitGate`:
///
/// - gate still open → close it, cancel the tool, return immediately. `commit()` will now throw, so the
///   effect provably never starts, and the turn does not wait for a slow tool to notice cancellation.
/// - gate committed → let the tool finish, waiting at most `postCommitGrace` from the stop or deadline;
///   after that report `.outcomeUnknown` with the idempotency key so the app can reconcile later.
struct ToolExecutor: Sendable {
    let clock: any TurnClock
    let postCommitGrace: Duration

    init(clock: any TurnClock, postCommitGrace: Duration) {
        self.clock = clock
        self.postCommitGrace = Limits.clamp(postCommitGrace)
    }

    /// Never throws and never returns before the outcome is decided. If the calling task is cancelled
    /// (the turn was stopped), the cancellation is translated into a stop request for this call.
    func execute(
        _ call: ToolCall,
        tool: any AgentTool,
        idempotencyKey: String,
        onCommit: @escaping @Sendable () -> Void
    ) async -> ToolOutcome {
        let (events, continuation) = AsyncStream.makeStream(of: SupervisorEvent.self)
        let gate = CommitGate(onCommit: onCommit)
        let context = ToolContext(idempotencyKey: idempotencyKey, gate: gate)
        let clock = self.clock
        let grace = self.postCommitGrace

        // Unstructured on purpose: the supervisor must keep running after the turn is cancelled,
        // because a committed tool still has to be waited for and classified.
        let supervisor = Task<ToolOutcome, Never> {
            await Self.supervise(
                call: call, tool: tool, context: context, gate: gate,
                events: events, continuation: continuation, clock: clock, grace: grace
            )
        }
        return await withTaskCancellationHandler {
            // `Task.value` does not throw or return early when the awaiting task is cancelled;
            // the stop reaches the supervisor through `onCancel` below instead.
            await supervisor.value
        } onCancel: {
            continuation.yield(.stopRequested)
        }
    }

    private enum SupervisorEvent: Sendable {
        case workFinished(Result<String, any Error>)
        case stopRequested
        case deadlinePassed
        case graceElapsed
    }

    private static func supervise(
        call: ToolCall,
        tool: any AgentTool,
        context: ToolContext,
        gate: CommitGate,
        events: AsyncStream<SupervisorEvent>,
        continuation: AsyncStream<SupervisorEvent>.Continuation,
        clock: any TurnClock,
        grace: Duration
    ) async -> ToolOutcome {
        let work = Task<String, any Error> { try await tool.run(call, context: context) }
        let forwarder = Task {
            continuation.yield(.workFinished(await work.result))
        }
        let deadlineTimer = Task {
            try? await clock.sleep(for: Limits.clamp(tool.deadline))
            guard !Task.isCancelled else { return }
            continuation.yield(.deadlinePassed)
        }
        var graceTimer: Task<Void, Never>?
        var stopRequested = false
        defer {
            deadlineTimer.cancel()
            graceTimer?.cancel()
            continuation.finish()
            _ = forwarder  // keeps running only until `work` finishes; its late yield is dropped.
        }

        func startGraceTimerIfNeeded() {
            guard graceTimer == nil else { return }
            graceTimer = Task {
                try? await clock.sleep(for: grace)
                guard !Task.isCancelled else { return }
                continuation.yield(.graceElapsed)
            }
        }

        for await event in events {
            switch event {
            case .workFinished(let result):
                return classify(result, gate: gate.current, stopRequested: stopRequested, tool: tool,
                                idempotencyKey: context.idempotencyKey)

            case .stopRequested:
                stopRequested = true
                if gate.close() {
                    work.cancel()
                    return stoppedBeforeCommit(effect: tool.effect, idempotencyKey: context.idempotencyKey)
                }
                startGraceTimerIfNeeded()

            case .deadlinePassed:
                if gate.close() {
                    work.cancel()
                    // An idempotent tool never needs to commit, so it may have written before the deadline.
                    return .timedOut(idempotencyKey: tool.effect == .idempotent ? context.idempotencyKey : nil)
                }
                startGraceTimerIfNeeded()

            case .graceElapsed:
                // Only reachable after the gate committed: both callers start the timer only when `close()` failed.
                return .outcomeUnknown(idempotencyKey: context.idempotencyKey)
            }
        }
        // The stream is finished only by the `defer` above, after this loop has returned.
        return .failed("tool supervisor ended without an outcome")
    }

    private static func stoppedBeforeCommit(effect: ToolEffect, idempotencyKey: String) -> ToolOutcome {
        switch effect {
        case .pure: return .discarded
        case .idempotent: return .interrupted(idempotencyKey: idempotencyKey)
        case .sideEffecting: return .abandonedBeforeCommit
        }
    }

    private static func classify(
        _ result: Result<String, any Error>,
        gate: CommitGate.State,
        stopRequested: Bool,
        tool: any AgentTool,
        idempotencyKey: String
    ) -> ToolOutcome {
        switch result {
        case .success(let output):
            if gate == .committed {
                return stopRequested ? .completedAfterStop(output) : .succeeded(output)
            }
            if tool.effect == .sideEffecting {
                // A side-effecting tool that never committed may have performed its effect unguarded.
                return .failed("contract violation: side-effecting tool returned without calling commit(), "
                    + "so its effect is uncertain. " + IdempotencyKey.retryInstruction(idempotencyKey))
            }
            return .succeeded(output)
        case .failure(let error):
            // Capped so the retry instruction appended below survives the transcript's output truncation.
            let description = String(tool.describe(error).prefix(2_000))
            if gate == .committed {
                return .failed("failed after its point of no return; the effect may be partial: \(description). "
                    + IdempotencyKey.retryInstruction(idempotencyKey))
            }
            if tool.effect == .idempotent {
                return .failed("\(description). It may have written before failing. "
                    + IdempotencyKey.retryInstruction(idempotencyKey))
            }
            return .failed(description)
        }
    }
}
