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

    /// - Parameter checkpoint: called (synchronously, without blocking) with the in-progress record at
    ///   each moment worth persisting: when a tool commits and when each tool finishes.
    func run(
        id: TurnID,
        prompt: String,
        history: Transcript,
        events: AsyncStream<TurnEvent>.Continuation,
        stopFlag: StopFlag,
        checkpoint: @escaping @Sendable (TurnRecord) -> Void
    ) async -> TurnRecord {
        var record = TurnRecord(id: id, prompt: prompt)
        events.yield(.started)

        func ended(_ outcome: TurnOutcome) -> TurnRecord {
            record.outcome = outcome
            return record
        }
        /// Fails the turn, answering every call of `iteration` that has no result yet, so the next request
        /// says the turn failed rather than (wrongly) that the user stopped it.
        func failed(_ reason: String, _ iteration: IterationRecord) -> TurnRecord {
            var iteration = iteration
            for call in iteration.toolCalls where iteration.results[call.id] == nil {
                iteration.results[call.id] = .skipped(reason: "the turn failed before this tool ran (\(reason)).")
            }
            record.iterations.append(iteration)
            return ended(.failed(reason))
        }
        // Cancellation of this task is only ever requested by `AgentSession`, which records the reason first.
        var stopped: TurnOutcome { .stopped(stopFlag.reason ?? .userStopped) }

        var usedToolUseIDs = Set(history.turns.flatMap { $0.iterations.flatMap { $0.toolCalls.map(\.id) } })

        for _ in 0..<maxIterations {
            if Task.isCancelled { return ended(stopped) }

            var iteration = IterationRecord()
            var characters = 0  // assistant text plus tool inputs, so neither can grow without bound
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
                            return failed("model reused tool_use id \(call.id)", iteration)
                        }
                        characters = characters.addingSaturating(call.input.count)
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
                return failed("model stream failed: \(error)", iteration)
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
                    let outcome = ToolOutcome.failed("unknown tool \(call.name)")
                    iteration.results[call.id] = outcome
                    events.yield(.toolFinished(call, outcome))
                    continue
                }
                let key = IdempotencyKey.resolve(sessionID: sessionID, turn: id, call: call)
                iteration.dispatched[call.id] = key
                events.yield(.toolStarted(call, tool.effect))

                // What a checkpoint taken at the commit moment looks like: this iteration so far, with the
                // call marked committed and no result. Recovery turns that into `.outcomeUnknown(key)`.
                var committedSnapshot = record
                var committedIteration = iteration
                committedIteration.committed.insert(call.id)
                committedSnapshot.iterations.append(committedIteration)
                let snapshot = committedSnapshot
                let outcome = await executor.execute(call, tool: tool, idempotencyKey: key) {
                    events.yield(.toolCommitted(call))
                    checkpoint(snapshot)
                }
                let recorded = outcome.truncated(to: maxToolResultCharacters)
                iteration.results[call.id] = recorded
                events.yield(.toolFinished(call, recorded))

                var progress = record
                progress.iterations.append(iteration)
                checkpoint(progress)
            }

            record.iterations.append(iteration)
            if Task.isCancelled { return ended(stopped) }
            if iteration.toolCalls.isEmpty { return ended(.completed) }
        }
        return ended(.failed("reached the limit of \(maxIterations) model responses in one turn"))
    }
}
