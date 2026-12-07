/// One streamed event from the model.
public enum ModelEvent: Sendable, Equatable {
    case textDelta(String)
    case toolUse(ToolCall)
    /// The model finished this response (the Messages API's `message_stop`). A stream that ends without it
    /// was cut off: by a stop if the turn was cancelled, otherwise by a transport failure.
    case end
}

/// The history sent for one model iteration.
public struct ModelRequest: Sendable, Equatable {
    public let messages: [WireMessage]
    public init(messages: [WireMessage]) { self.messages = messages }

    /// The text of the most recent user prompt in the history (empty if there is none).
    public var latestPrompt: String {
        for message in messages.reversed() where message.role == .user {
            for case .text(let text) in message.content.reversed() { return text }
        }
        return ""
    }

    /// The `tool_result` text answering the most recent `tool_use` named `toolName`, if the history has one.
    public func latestToolResult(named toolName: String) -> String? {
        var idsForName: Set<String> = []
        for message in messages where message.role == .assistant {
            for case .toolUse(let id, let name, _) in message.content where name == toolName { idsForName.insert(id) }
        }
        for message in messages.reversed() where message.role == .user {
            for case .toolResult(let id, let content, _) in message.content.reversed() where idsForName.contains(id) {
                return content
            }
        }
        return nil
    }

    /// How many assistant responses follow the latest prompt: 0 for the first response of a turn,
    /// 1 after the first round of tool results, and so on.
    public var iterationIndex: Int {
        let promptIndex = messages.lastIndex { message in
            message.role == .user && message.content.contains { if case .text = $0 { true } else { false } }
        }
        guard let promptIndex else { return 0 }
        return messages[messages.index(after: promptIndex)...].filter { $0.role == .assistant }.count
    }
}

/// A streaming model. A production client wraps an HTTP streaming request. The contract:
/// - yield `.end` when the response is complete (`message_stop`), then finish the stream;
/// - ending iteration of the returned stream (which happens when the turn's task is cancelled) aborts the
///   request, typically by cancelling the `URLSession` task from the stream's `onTermination` handler.
public protocol ModelClient: Sendable {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error>
}

/// A deterministic model for tests and demos. It replies with scripted steps chosen from the request it
/// receives (usually `latestPrompt` and `iterationIndex`, or the `tool_result` text in the history, just as a
/// real model would read it), pausing on the injected clock between steps, and yields `.end` after the last step.
public struct ScriptedModel: ModelClient {
    public enum Step: Sendable, Equatable {
        case pause(Duration)
        case text(String)
        case toolUse(ToolCall)
        case fail(String)
    }

    public struct ScriptedFailure: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    private let clock: any TurnClock
    private let responder: @Sendable (ModelRequest) -> [Step]

    public init(
        clock: any TurnClock = SystemTurnClock(),
        responder: @escaping @Sendable (ModelRequest) -> [Step]
    ) {
        self.clock = clock
        self.responder = responder
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        let steps = responder(request)
        let clock = self.clock
        return AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    for step in steps {
                        try Task.checkCancellation()
                        switch step {
                        case .pause(let duration): try await clock.sleep(for: Limits.clamp(duration))
                        case .text(let text): continuation.yield(.textDelta(text))
                        case .toolUse(let call): continuation.yield(.toolUse(call))
                        case .fail(let message): throw ScriptedFailure(message: message)
                        }
                    }
                    continuation.yield(.end)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // The consumer stopped iterating (the turn was cancelled): abort the "request".
            continuation.onTermination = { _ in producer.cancel() }
        }
    }
}
