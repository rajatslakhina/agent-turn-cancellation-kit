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

    func run(
        id: TurnID,
        prompt: String,
        history: Transcript,
        events: AsyncStream<TurnEvent>.Continuation,
        stopFlag: StopFlag
    ) async -> TurnRecord {
        var record = TurnRecord(id: id, prompt: prompt)
        events.yield(.started)

        func ended(_ outcome: TurnOutcome) -> TurnRecord {
            record.outcome = outcome
            return record
        }
        // Cancellation of this task is only ever requested by `AgentSession`, which records the reason first.
        var stopped: TurnOutcome { .stopped(stopFlag.reason ?? .userStopped) }

        var usedToolUseIDs = Set(history.turns.flatMap { $0.iterations.flatMap { $0.toolCalls.map(\.id) } })

        for _ in 0..<Limits.atLeastOne(maxIterations) {
            if Task.isCancelled { return ended(stopped) }

            var iteration = IterationRecord()
            var characters = 0
            let request = ModelRequest(messages: WireFormat.messages(for: history.turns + [record]))

            do {
                for try await event in model.stream(request) {
                    if Task.isCancelled { break }
                    switch event {
                    case .textDelta(let delta):
                        characters = characters.addingSaturating(delta.count)
                        guard characters <= maxCharactersPerIteration else {
                            record.iterations.append(iteration)
                            return ended(.failed("model response exceeded \(maxCharactersPerIteration) characters"))
                        }
                        iteration.text += delta
                        events.yield(.textDelta(delta))
                    case .toolUse(let call):
                        guard iteration.toolCalls.count < maxToolCallsPerIteration else {
                            record.iterations.append(iteration)
                            return ended(.failed("model requested more than \(maxToolCallsPerIteration) tools in one response"))
                        }
                        guard usedToolUseIDs.insert(call.id).inserted else {
                            record.iterations.append(iteration)
                            return ended(.failed("model reused tool_use id \(call.id)"))
                        }
                        iteration.toolCalls.append(call)
                    }
                }
            } catch {
                // A stop can surface as an error from the transport rather than as a quiet end of stream.
                iteration.interrupted = Task.isCancelled
                record.iterations.append(iteration)
                return Task.isCancelled ? ended(stopped) : ended(.failed("model stream failed: \(error)"))
            }

            // `for try await` over an AsyncThrowingStream ends *quietly* (no error) when the task is
            // cancelled, so a cancelled stream looks complete unless it is checked for explicitly here.
            if Task.isCancelled {
                iteration.interrupted = true
                record.iterations.append(iteration)
                return ended(stopped)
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
                events.yield(.toolStarted(call, tool.effect))
                let outcome = await executor.execute(
                    call, tool: tool,
                    idempotencyKey: "\(sessionID)/\(id.rawValue)/\(call.id)",
                    onCommit: { events.yield(.toolCommitted(call)) }
                )
                iteration.results[call.id] = outcome
                events.yield(.toolFinished(call, outcome))
            }

            record.iterations.append(iteration)
            if Task.isCancelled { return ended(stopped) }
            if iteration.toolCalls.isEmpty { return ended(.completed) }
        }
        return ended(.failed("reached the limit of \(Limits.atLeastOne(maxIterations)) model responses in one turn"))
    }
}
