import Synchronization
import TurnScope

/// Counts the side effects the demo tools *actually* performed, independent of what the transcript says.
/// The demo shows both, so you can check that the `tool_result` the model receives matches reality.
/// A demo tool records its effect here. It has no backend, so it does not deduplicate by idempotency key.
public final class EffectLedger: Sendable {
    private let counts = Mutex<[String: Int]>([:])
    public init() {}

    public func record(_ toolName: String) {
        counts.withLock { $0[toolName, default: 0] = $0[toolName, default: 0].addingSaturatingOne }
    }

    public func count(for toolName: String) -> Int { counts.withLock { $0[toolName, default: 0] } }
}

extension Int {
    fileprivate var addingSaturatingOne: Int { self == .max ? .max : self + 1 }
}

/// A demo tool that waits `beforeCommit`, commits if it is side-effecting, waits `afterCommit`, then
/// records its effect in the ledger. Pure tools record nothing.
public struct DemoTool: AgentTool {
    public let name: String
    public let effect: ToolEffect
    public let deadline: Duration
    let beforeCommit: Duration
    let afterCommit: Duration
    let output: String
    let ledger: EffectLedger
    let clock: any TurnClock

    public func run(_ call: ToolCall, context: ToolContext) async throws -> String {
        try await clock.sleep(for: beforeCommit)
        if effect == .sideEffecting {
            // A stop during preparation usually cancels the sleep above, so this line is never reached. If the
            // stop lands between the sleep and here, commit() throws instead. Either way the invite isn't sent.
            try context.commit()
        }
        // After commit the executor no longer cancels this task, so this sleep runs to completion.
        if afterCommit > .zero { try await clock.sleep(for: afterCommit) }
        if effect != .pure { ledger.record(name) }
        return output
    }
}

/// When the demo taps Stop by itself, so each screenshot shows one stop semantics.
public enum AutoStop: String, CaseIterable, Sendable {
    /// Nobody taps Stop.
    case off
    /// Stop while the first response is still streaming.
    case duringStream
    /// Stop while the pure `search_restaurants` is running.
    case duringSearch
    /// Stop while the idempotent `hold_table` is running.
    case duringHold
    /// Stop while `send_invites` is preparing, before its point of no return.
    case beforeCommit
    /// Stop the instant `send_invites` passes its point of no return.
    case afterCommit
}

/// The scripted "dinner planner" agent the demo runs.
public enum DemoScenario {
    public static let firstPrompt = "Book dinner for 4 on Friday and invite the team."
    public static let followUpPrompt = "Did the invite go out?"

    public static let searchTool = "search_restaurants"
    public static let holdTool = "hold_table"
    public static let inviteTool = "send_invites"

    /// The class of each demo tool, for showing calls that were never dispatched.
    public static func effect(of toolName: String) -> ToolEffect? {
        switch toolName {
        case searchTool: return .pure
        case holdTool: return .idempotent
        case inviteTool: return .sideEffecting
        default: return nil
        }
    }

    /// - Parameter slowSearch: makes `search_restaurants` take 6 s against its 4 s deadline, so it times out.
    public static func tools(
        ledger: EffectLedger, clock: any TurnClock = SystemTurnClock(), slowSearch: Bool = false
    ) -> [any AgentTool] {
        [
            DemoTool(name: searchTool, effect: .pure, deadline: .seconds(4),
                     beforeCommit: slowSearch ? .seconds(6) : .milliseconds(900), afterCommit: .zero,
                     output: "3 matches; best: Sora Kitchen, 7:30 pm, 0.4 km away", ledger: ledger, clock: clock),
            DemoTool(name: holdTool, effect: .idempotent, deadline: .seconds(4),
                     beforeCommit: .milliseconds(700), afterCommit: .zero,
                     output: "Held a table for 4 at Sora Kitchen, Friday 7:30 pm", ledger: ledger, clock: clock),
            DemoTool(name: inviteTool, effect: .sideEffecting, deadline: .seconds(4),
                     beforeCommit: .milliseconds(1_200), afterCommit: .milliseconds(1_500),
                     output: "Calendar invite sent to 4 people", ledger: ledger, clock: clock),
        ]
    }

    /// Replies like a model would: from the prompt, the iteration, and the `tool_result` text in the history.
    public static func model(clock: any TurnClock = SystemTurnClock()) -> ScriptedModel {
        let ids = ToolUseIDs()
        return ScriptedModel(clock: clock) { request in
            let beat = ScriptedModel.Step.pause(.milliseconds(350))
            if request.latestPrompt == followUpPrompt {
                guard let result = request.latestToolResult(named: inviteTool) else {
                    return [.text("I haven't tried to send an invite in this conversation yet.")]
                }
                return [.text("Here is what my tool log says about \(inviteTool): "), beat, .text("“\(result)”")]
            }
            switch request.iterationIndex {
            case 0:
                return [.text("Sure. "), beat, .text("I'll look for "), beat, .text("a table for four "), beat,
                        .text("near the office first."), beat,
                        .toolUse(ToolCall(id: ids.next(), name: searchTool, input: #"{"party":4,"day":"Friday"}"#))]
            case 1:
                // Read the search result the way a model would: a timed-out search found nothing.
                let searchFailed = request.latestToolResult(named: searchTool)?.hasPrefix("Cancelled") == true
                let opener = searchFailed
                    ? "The search timed out, so I'll try the team's usual spot, Sora Kitchen, at 7:30 pm. "
                    : "Sora Kitchen has 7:30 pm. "
                return [.text(opener), beat, .text("Holding it and inviting the team."), beat,
                        .toolUse(ToolCall(id: ids.next(), name: holdTool, input: #"{"venue":"Sora Kitchen"}"#)),
                        .toolUse(ToolCall(id: ids.next(), name: inviteTool, input: #"{"attendees":4}"#))]
            default:
                return [.text("Done: table held at Sora Kitchen for Friday 7:30 pm, and the invite went to all 4.")]
            }
        }
    }
}

/// Fresh `tool_use` ids for every response, as a real model produces, so repeated prompts never collide.
final class ToolUseIDs: Sendable {
    private let counter = Mutex<UInt64>(0)
    func next() -> String {
        let value = counter.withLock { count -> UInt64 in
            count = count == .max ? .max : count + 1
            return count
        }
        return "toolu_\(value)"
    }
}
