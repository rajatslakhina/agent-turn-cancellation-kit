import Foundation
import Synchronization

/// How a tool may be cancelled. The class decides what a stop means and what the model is told afterwards.
public enum ToolEffect: String, Sendable, Codable, Equatable, CaseIterable {
    /// Reads only. Stopping discards the call; there is nothing to clean up.
    case pure
    /// Writes, but replaying with the same idempotency key is safe. Stopping cancels the call and the
    /// model is told how to retry it with the same key.
    case idempotent
    /// Irreversible: send, pay, post. The tool must call `ToolContext.commit()` immediately before
    /// the irreversible step. Before that call a stop cancels it; after it, the call is allowed to finish.
    case sideEffecting
}

/// One `tool_use` block from the model.
public struct ToolCall: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let name: String
    /// The tool's input, as the JSON text the model produced.
    public let input: String

    public init(id: String, name: String, input: String = "{}") {
        self.id = id
        self.name = name
        self.input = input
    }
}

/// A tool the agent can call.
public protocol AgentTool: Sendable {
    var name: String { get }
    var effect: ToolEffect { get }
    /// How long the call may run before its point of no return. A tool that has not committed by
    /// then is cancelled and reported as `.timedOut`. A tool that has committed gets
    /// `AgentSession.Configuration.postCommitGrace` more to finish; if it hasn't by then, it is reported as
    /// `.outcomeUnknown`.
    var deadline: Duration { get }
    func run(_ call: ToolCall, context: ToolContext) async throws -> String
    /// The text the model (and the persisted transcript) sees when `run` throws. The default reveals only
    /// the error's type, because error descriptions often carry URLs, tokens or personal data.
    func describe(_ error: any Error) -> String
}

extension AgentTool {
    public func describe(_ error: any Error) -> String {
        "the tool failed (\(type(of: error)))"
    }
}

/// What a running tool can see and do.
public struct ToolContext: Sendable {
    /// Send this with any write so the backend can deduplicate retries.
    ///
    /// By default it is `<session id>/<turn number>/<tool_use id>`. When the model retries a call, it
    /// passes the original key back as `"idempotency_key"` in the tool input (every "may have reached the
    /// server" `tool_result` tells it to), and the retry gets the *same* key. An echoed key is accepted only
    /// if this session issued it to an earlier call of the same tool whose outcome was uncertain, and no call
    /// using it is yet known to have taken effect; otherwise the call gets a fresh key. Tools that want
    /// deduplicated retries should declare an optional `idempotency_key` string in their input schema.
    public let idempotencyKey: String
    let gate: CommitGate

    /// Marks the point of no return. Call it immediately before the irreversible step.
    ///
    /// - Throws: `CancellationError` if the turn was stopped, or the tool's deadline passed, first.
    ///   In that case the tool must not perform its effect, and the executor has already reported the call
    ///   as stopped or timed out: a side-effecting call as having no effect, an idempotent one with its retry key.
    /// - After it returns, the executor no longer cancels this call: a stop or deadline waits for it to finish,
    ///   up to the post-commit grace period. The call is then reported as `.completedAfterStop` after a stop
    ///   (`.succeeded` if only the deadline passed), or as `.failed` with its retry key if the tool throws, or as
    ///   `.outcomeUnknown` if it has not finished in time.
    ///
    /// Calling it more than once is harmless. Every tool class may call it; `.sideEffecting` tools must.
    public func commit() throws { try gate.commit() }
}

/// Chooses the idempotency key for one call.
///
/// A retry may reuse a key only if this session issued that key to an earlier call **of the same tool**
/// whose outcome left its effect uncertain, and no call using it is yet known to have taken effect. The
/// results that hand the model a key are: `.interrupted`, `.timedOut` with a key, `.outcomeUnknown`, every
/// `.failed` whose text ends with the retry instruction (an error after commit, an idempotent tool's error,
/// a side-effecting contract violation), and writes recovered after the app was terminated mid-call. Any other echoed value is
/// ignored and the call gets a fresh `<session>/<turn>/<tool_use id>` key, so a confused or prompt-injected
/// model cannot make a new write look like a duplicate of an unrelated one.
enum IdempotencyKey {
    static let inputField = "idempotency_key"

    /// - Parameter retryable: keys this session issued to calls with an uncertain outcome, mapped to the tool name.
    static func resolve(sessionID: String, turn: TurnID, call: ToolCall, retryable: [String: String]) -> String {
        let generated = "\(sessionID)/\(turn.rawValue)/\(call.id)"
        guard let object = try? JSONSerialization.jsonObject(with: Data(call.input.utf8)) as? [String: Any],
              let echoed = object[inputField] as? String,
              retryable[echoed] == call.name
        else { return generated }
        return echoed
    }

    /// The sentence that tells the model how to retry without duplicating the write.
    static func retryInstruction(_ key: String) -> String {
        retryInstructionPrefix + #""\#(inputField)": "\#(key)" in its input."#
    }

    static let retryInstructionPrefix = "To retry safely, call the tool again with "

}

/// The linearization point between "the tool is about to do something irreversible" and
/// "the turn was stopped". Both transitions happen under one lock, so exactly one of them wins:
/// either the tool committed first (and will be allowed to finish) or the stop closed the gate
/// first (and `commit()` throws, so the effect never starts).
final class CommitGate: Sendable {
    enum State: Equatable, Sendable { case open, committed, closed }

    private let state = Mutex(State.open)
    private let onCommit: @Sendable () -> Void

    init(onCommit: @escaping @Sendable () -> Void) {
        self.onCommit = onCommit
    }

    var current: State { state.withLock { $0 } }

    func commit() throws {
        let didCommit: Bool = try state.withLock { current in
            switch current {
            case .open:
                current = .committed
                return true
            case .committed:
                return false
            case .closed:
                throw CancellationError()
            }
        }
        if didCommit { onCommit() }
    }

    /// Closes an open gate. Returns `true` if it was open, meaning the tool has provably not
    /// started its irreversible step and never will. Returns `false` if it had already committed.
    func close() -> Bool {
        state.withLock { current in
            guard current == .open else { return false }
            current = .closed
            return true
        }
    }
}

/// What happened to one tool call. Every case maps to the exact `tool_result` text the model sees next.
public enum ToolOutcome: Sendable, Codable, Equatable {
    case succeeded(String)
    case failed(String)
    /// The deadline passed before the point of no return and the call was cancelled. `nil` key: the call
    /// had no effect (`.pure`, or `.sideEffecting` before commit). With a key: an `.idempotent` call that
    /// may have reached the server; a retry with the key is safe.
    case timedOut(idempotencyKey: String?)
    /// A `.pure` call was stopped. Nothing happened.
    case discarded
    /// An `.idempotent` call was stopped. It may have reached the server; a retry with this key is safe.
    case interrupted(idempotencyKey: String)
    /// A `.sideEffecting` call was stopped before it committed. Its effect provably did not happen.
    case abandonedBeforeCommit
    /// The call had committed when the stop arrived, so it was allowed to finish. Its effect happened.
    case completedAfterStop(String)
    /// The call committed but did not finish within the grace period (or the app was terminated first).
    /// Its effect may or may not have happened.
    case outcomeUnknown(idempotencyKey: String)
    /// The turn was stopped before this call was dispatched.
    case notStarted
    /// The call was not run, or its result was lost, for the stated reason (a failed turn, or recovery
    /// after the app was terminated mid-turn).
    case skipped(reason: String)

    /// The `tool_result` content sent to the model on the next request, for a turn stopped for an unstated
    /// reason. `WireFormat` uses `toolResultContent(stoppedBy:)` with the turn's actual reason.
    public var toolResultContent: String { toolResultContent(stoppedBy: nil) }

    /// The `tool_result` content, worded for why the turn stopped (a user tap, a new message, the time limit,
    /// or the session closing), so the model is never told "the user stopped" when nobody did.
    public func toolResultContent(stoppedBy reason: StopReason?) -> String {
        let why = StopReason.phrase(reason)
        switch self {
        case .succeeded(let output):
            return output
        case .failed(let message):
            return "Error: \(message)"
        case .timedOut(nil):
            return "Cancelled: the tool exceeded its deadline before its point of no return. It had no effect."
        case .timedOut(let key?):
            return "Cancelled: the tool exceeded its deadline. The request may have reached the server. "
                + IdempotencyKey.retryInstruction(key)
        case .discarded:
            return "Cancelled: \(why). This read-only tool had no effect."
        case .interrupted(let key):
            return "Interrupted: \(why). The request may have reached the server. "
                + IdempotencyKey.retryInstruction(key)
        case .abandonedBeforeCommit:
            return "Not performed: \(why) before this action's point of no return. It had no effect."
        case .completedAfterStop(let output):
            return "Completed before the stop took effect (it had already passed its point of no return): \(output)"
        case .outcomeUnknown(let key):
            return "Unknown: the action passed its point of no return and did not report back. Check whether it "
                + "happened before retrying; a retry must include \"\(IdempotencyKey.inputField)\": \"\(key)\" in its input."
        case .notStarted:
            return "Not run: \(why) before this tool was called."
        case .skipped(let reason):
            return "Not run: \(reason)"
        }
    }

    /// Whether this call's effect is known to have happened. Only that closes a retry key: a retry that
    /// provably did nothing (stopped before commit, say) says nothing about the original uncertain write.
    var effectHappened: Bool {
        switch self {
        case .succeeded, .completedAfterStop: return true
        default: return false
        }
    }

    /// The idempotency key this outcome hands to the model for a retry, if any.
    var retryKey: String? {
        switch self {
        case .interrupted(let key), .outcomeUnknown(let key): return key
        case .timedOut(let key): return key
        default: return nil
        }
    }

    /// Whether the `tool_result` is sent with `is_error: true`.
    public var isError: Bool {
        switch self {
        case .succeeded, .completedAfterStop: return false
        default: return true
        }
    }

    /// The same outcome with any tool-produced text cut to `limit` characters, so a tool cannot grow the
    /// transcript (and every later request) without bound. A failure text that ends with the library's retry
    /// instruction *for this call's key* keeps that instruction whole after the cut, so the model always
    /// receives the key it is told about. Any other text, including tool text that merely imitates the
    /// instruction, is cut like the rest.
    func truncated(to limit: Int, retryKey: String?) -> ToolOutcome {
        func cut(_ text: String) -> String {
            guard text.count > limit else { return text }
            return String(text.prefix(limit)) + " … [truncated \(text.count - limit) characters]"
        }
        switch self {
        case .succeeded(let output): return .succeeded(cut(output))
        case .completedAfterStop(let output): return .completedAfterStop(cut(output))
        case .failed(let message):
            guard let retryKey, message.hasSuffix(IdempotencyKey.retryInstruction(retryKey)) else {
                return .failed(cut(message))
            }
            let instruction = IdempotencyKey.retryInstruction(retryKey)
            return .failed(cut(String(message.dropLast(instruction.count))) + instruction)
        default: return self
        }
    }
}
