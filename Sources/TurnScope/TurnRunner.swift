import Synchronization

/// Where a turn sends in-progress records. `reserve` hands out increasing sequence numbers; the writer
/// drops a record whose number is lower than one it already accepted, so a snapshot built early but
/// submitted late (a commit callback on a stalled thread) can never overwrite a newer one.
struct CheckpointSink: Sendable {
    let reserve: @Sendable () -> UInt64
    let submit: @Sendable (TurnRecord, UInt64) -> Void
}

/// Set once from the commit callback (on the tool's thread), read after the tool finishes.
final class CommitFlag: Sendable {
    private let value = Mutex(false)
    func set() { value.withLock { $0 = true } }
    var isSet: Bool { value.withLock { $0 } }
}

/// Runs one turn: stream → tools → stream … until the model stops asking for tools.
///
/// It runs inside the turn's own task, so `Task.isCancelled` here means "this turn was stopped" and
/// nothing else. It never throws: every exit path returns a `TurnRecord` with an outcome, so a stopped
/// turn's partial text and tool results always reach the transcript.
struct TurnRunner: Sendable {
    let sessionID: String
    let model: any ModelClient
    let tools: [String: any AgentTool]
    let executor: ToolExecutor
    let maxIterations: Int
    let maxToolCallsPerIteration: Int
    let maxCharactersPerIteration: Int
    let maxToolResultCharacters: Int

    /// - Parameter checkpoint: receives the in-progress record (without blocking) at each moment worth
    ///   persisting: when a tool is dispatched, when it commits and when it finishes.
    func run(
        id: TurnID,
        prompt: String,
        history: Transcript,
        events: AsyncStream<TurnEvent>.Continuation,
        stopFlag: StopFlag,
        checkpoint: CheckpointSink
    ) async -> TurnRecord {
        var record = TurnRecord(id: id, prompt: prompt)
        events.yield(.started)

        func ended(_ outcome: TurnOutcome) -> TurnRecord {
            record.outcome = outcome
            return record
        }
        /// Fails the turn, answering every call of `iteration` that has no result yet, so the next request
        /// says the turn failed rather than (wrongly) that the user stopped it.
        func failed(_ reason: String, _ iteration: IterationRecord, toolReason: String? = nil) -> TurnRecord {
            var iteration = iteration
            for call in iteration.toolCalls where iteration.results[call.id] == nil {
                iteration.results[call.id] = .skipped(reason: "the turn failed before this tool ran (\(toolReason ?? reason)).")
            }
            iteration.failed = true
            record.iterations.append(iteration)
            return ended(.failed(reason))
        }
        // Cancellation of this task is only ever requested by `AgentSession`, which records the reason first.
        var stopped: TurnOutcome { .stopped(stopFlag.reason ?? .userStopped) }

        var usedToolUseIDs = Set(history.turns.flatMap { $0.iterations.flatMap { $0.toolCalls.map(\.id) } })

        for _ in 0..<maxIterations {
            if Task.isCancelled { return ended(stopped) }

            var iteration = IterationRecord()
            var characters = 0  // assistant text plus each tool call's id, name and input, so none can grow without bound
            var sawEnd = false
            let request = ModelRequest(messages: WireFormat.messages(for: history.turns + [record]))

            do {
                for try await event in model.stream(request) {
                    if Task.isCancelled { break }
                    switch event {
                    case .textDelta(let delta):
                        characters = characters.addingSaturating(delta.count)
                        guard characters <= maxCharactersPerIteration else {
                            return failed("model response exceeded \(maxCharactersPerIteration) characters", iteration)
                        }
                        iteration.text += delta
                        events.yield(.textDelta(delta))
                    case .toolUse(let call):
                        guard iteration.toolCalls.count < maxToolCallsPerIteration else {
                            return failed("model requested more than \(maxToolCallsPerIteration) tools in one response", iteration)
                        }
                        guard usedToolUseIDs.insert(call.id).inserted else {
                            return failed("model reused tool_use id \(call.id.prefix(64))", iteration)
                        }
                        characters = characters.addingSaturating(call.input.count)
                            .addingSaturating(call.name.count).addingSaturating(call.id.count)
                        guard characters <= maxCharactersPerIteration else {
                            return failed("model response exceeded \(maxCharactersPerIteration) characters", iteration)
                        }
                        iteration.toolCalls.append(call)
                    case .end:
                        sawEnd = true
                    }
                    if sawEnd { break }
                }
            } catch {
                // A stop can surface as a transport error rather than as a quiet end of stream.
                if Task.isCancelled {
                    iteration.interrupted = true
                    record.iterations.append(iteration)
                    return ended(stopped)
                }
                // The error's description stays in the turn outcome only; tool results get a fixed reason,
                // because transport errors can carry URLs or tokens.
                return failed("model stream failed: \(error)", iteration, toolReason: "the model response failed")
            }

            if !sawEnd {
                // `for try await` over an AsyncThrowingStream ends *quietly* (no error) when the task is
                // cancelled, so only the missing `.end` tells a cut-off response from a complete one.
                if Task.isCancelled {
                    iteration.interrupted = true
                    record.iterations.append(iteration)
                    return ended(stopped)
                }
                return failed("model stream ended without an end event", iteration)
            }

            for call in iteration.toolCalls {
                // Calls not reached are recorded as `.notStarted` by `IterationRecord.outcome(for:)`.
                if Task.isCancelled { break }
                guard let tool = tools[call.name] else {
                    let outcome = ToolOutcome.failed("unknown tool \(call.name)").truncated(to: maxToolResultCharacters, retryKey: nil)
                    iteration.results[call.id] = outcome
                    events.yield(.toolFinished(call, outcome))
                    continue
                }
                var turnSoFar = record
                turnSoFar.iterations.append(iteration)
                let retryable = Transcript.retryableKeys(in: history.turns + [turnSoFar])
                let key = IdempotencyKey.resolve(sessionID: sessionID, turn: id, call: call, retryable: retryable)
                iteration.dispatched[call.id] = key
                iteration.dispatchedEffects[call.id] = tool.effect
                events.yield(.toolStarted(call, tool.effect))

                // Checkpoint at dispatch, so if the app dies while the tool runs, recovery knows it was running.
                var dispatchedSnapshot = record
                dispatchedSnapshot.iterations.append(iteration)
                checkpoint.submit(dispatchedSnapshot, checkpoint.reserve())

                // The checkpoint for the commit moment is built (and numbered) now, before the tool runs: the
                // call marked committed, no result. Recovery turns that into `.outcomeUnknown(key)`.
                var committedSnapshot = record
                var committedIteration = iteration
                committedIteration.committed.insert(call.id)
                committedSnapshot.iterations.append(committedIteration)
                let snapshot = committedSnapshot
                let commitSequence = checkpoint.reserve()
                let didCommit = CommitFlag()
                let outcome = await executor.execute(call, tool: tool, idempotencyKey: key) {
                    didCommit.set()
                    events.yield(.toolCommitted(call))
                    checkpoint.submit(snapshot, commitSequence)
                }
                if didCommit.isSet { iteration.committed.insert(call.id) }
                let recorded = outcome.truncated(to: maxToolResultCharacters, retryKey: key)
                iteration.results[call.id] = recorded
                events.yield(.toolFinished(call, recorded))

                var progress = record
                progress.iterations.append(iteration)
                checkpoint.submit(progress, checkpoint.reserve())
            }

            record.iterations.append(iteration)
            if Task.isCancelled { return ended(stopped) }
            if iteration.toolCalls.isEmpty { return ended(.completed) }
        }
        return ended(.failed("reached the limit of \(maxIterations) model responses in one turn"))
    }
}
