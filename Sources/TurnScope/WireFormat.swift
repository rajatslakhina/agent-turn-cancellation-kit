/// A content block, shaped like the Claude Messages API's `text`, `tool_use` and `tool_result` blocks.
public enum WireBlock: Sendable, Codable, Equatable {
    case text(String)
    case toolUse(id: String, name: String, input: String)
    case toolResult(toolUseID: String, content: String, isError: Bool)
}

/// One message, shaped like a Claude Messages API message.
public struct WireMessage: Sendable, Codable, Equatable {
    public enum Role: String, Sendable, Codable { case user, assistant }
    public let role: Role
    public internal(set) var content: [WireBlock]

    public init(role: Role, content: [WireBlock]) {
        self.role = role
        self.content = content
    }
}

/// A rule of the request shape that a history breaks. `WireFormat.violations(in:)` lists them.
public enum WireViolation: Sendable, Equatable {
    case firstMessageNotUser
    case emptyMessage(index: Int)
    case rolesDoNotAlternate(index: Int)
    case duplicateToolUseID(String)
    /// An assistant `tool_use` with no `tool_result` in the very next user message.
    case missingToolResult(toolUseID: String)
    /// A `tool_result` that does not answer a `tool_use` in the message right before it.
    case orphanToolResult(toolUseID: String)
    case duplicateToolResult(toolUseID: String)
    /// A `tool_result` placed after a `text` block in the same user message.
    case toolResultAfterText(index: Int)
}

/// Turns recorded turns into a request history, and checks a history against the rules a stop most often breaks.
///
/// The Messages API rejects a request in which an assistant `tool_use` block is not answered by a
/// `tool_result` block at the start of the next user message. A naive "Stop" that drops the
/// unfinished tool calls therefore breaks the *next* turn, not this one. `messages(for:)` synthesizes a
/// `tool_result` for every call, including calls that never ran, so stopping can never produce that request.
public enum WireFormat {
    /// Marker appended to assistant text that a user's Stop cut off, so the model knows the answer is partial.
    public static let interruptionMarker = interruptionMarker(for: .userStopped)

    /// Marker appended to text from a response during which the turn failed, so the model knows it may be partial.
    public static let failureMarker = "[Response failed before it finished.]"

    /// The marker for a response cut off for `reason` (a user tap, a new message, the time limit, a closed session).
    public static func interruptionMarker(for reason: StopReason?) -> String {
        "[Response interrupted: \(StopReason.phrase(reason)).]"
    }

    public static func messages(for turns: [TurnRecord]) -> [WireMessage] {
        var messages: [WireMessage] = []

        func append(_ role: WireMessage.Role, _ blocks: [WireBlock]) {
            guard !blocks.isEmpty else { return }
            // Merge into the previous message when the role repeats (e.g. a stopped turn that produced no
            // assistant output, followed by the next prompt). `tool_result` blocks are always appended to an
            // empty or result-only user message, so they stay ahead of any text, as the API requires.
            if let lastIndex = messages.indices.last, messages[lastIndex].role == role {
                messages[lastIndex].content.append(contentsOf: blocks)
            } else {
                messages.append(WireMessage(role: role, content: blocks))
            }
        }

        for turn in turns {
            var stopReason: StopReason?
            if case .stopped(let reason)? = turn.outcome { stopReason = reason }
            append(.user, [.text(turn.prompt)])
            for iteration in turn.iterations {
                var assistant: [WireBlock] = []
                if !iteration.text.isEmpty {
                    let text = iteration.interrupted
                        ? iteration.text + "\n\n" + interruptionMarker(for: stopReason)
                        : iteration.failed ? iteration.text + "\n\n" + failureMarker : iteration.text
                    assistant.append(.text(text))
                }
                for call in iteration.toolCalls {
                    assistant.append(.toolUse(id: call.id, name: call.name, input: call.input))
                }
                append(.assistant, assistant)

                let results: [WireBlock] = iteration.toolCalls.map { call in
                    let outcome = iteration.outcome(for: call)
                    return .toolResult(
                        toolUseID: call.id, content: outcome.toolResultContent(stoppedBy: stopReason), isError: outcome.isError
                    )
                }
                append(.user, results)
            }
        }
        return messages
    }

    /// Every rule `history` breaks; empty means the history is a valid prefix for the next request.
    public static func violations(in history: [WireMessage]) -> [WireViolation] {
        var found: [WireViolation] = []
        if let first = history.first, first.role != .user { found.append(.firstMessageNotUser) }

        var seenToolUseIDs: Set<String> = []
        var expectedResults: Set<String> = []  // tool_use ids from the previous assistant message

        for (index, message) in history.enumerated() {
            if message.content.isEmpty { found.append(.emptyMessage(index: index)) }
            if index > 0, history[index - 1].role == message.role { found.append(.rolesDoNotAlternate(index: index)) }

            switch message.role {
            case .assistant:
                for id in expectedResults.sorted() { found.append(.missingToolResult(toolUseID: id)) }
                expectedResults = []
                for case .toolUse(let id, _, _) in message.content {
                    if !seenToolUseIDs.insert(id).inserted { found.append(.duplicateToolUseID(id)) }
                    expectedResults.insert(id)
                }

            case .user:
                var answered: Set<String> = []
                var sawText = false
                for block in message.content {
                    switch block {
                    case .text:
                        sawText = true
                    case .toolResult(let id, _, _):
                        if sawText { found.append(.toolResultAfterText(index: index)) }
                        if !expectedResults.contains(id) {
                            found.append(.orphanToolResult(toolUseID: id))
                        } else if !answered.insert(id).inserted {
                            found.append(.duplicateToolResult(toolUseID: id))
                        }
                    case .toolUse:
                        break  // a user message never carries tool_use; the API would reject it, but it is not a stop bug
                    }
                }
                for id in expectedResults.subtracting(answered).sorted() {
                    found.append(.missingToolResult(toolUseID: id))
                }
                expectedResults = []
            }
        }
        // A history that ends on an assistant tool_use has nothing answering it.
        for id in expectedResults.sorted() { found.append(.missingToolResult(toolUseID: id)) }
        return found
    }
}
