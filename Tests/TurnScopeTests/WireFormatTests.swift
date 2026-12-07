import Foundation
import XCTest
@testable import TurnScope

final class WireFormatTests: XCTestCase {
    private let search = ToolCall(id: "a", name: "search")
    private let send = ToolCall(id: "b", name: "send")

    /// A turn stopped while the first of two requested tools was running.
    private var stoppedTurn: TurnRecord {
        TurnRecord(
            id: TurnID(1), prompt: "plan dinner",
            iterations: [IterationRecord(text: "Looking", toolCalls: [search, send], results: ["a": .discarded])],
            outcome: .stopped(.userStopped)
        )
    }

    func testStoppedTurnGetsAToolResultForEveryCallIncludingCallsThatNeverRan() {
        let messages = WireFormat.messages(for: [stoppedTurn])
        XCTAssertEqual(messages.count, 3)
        guard messages.count == 3 else { return }
        XCTAssertEqual(messages[2].content, [
            .toolResult(toolUseID: "a", content: "Cancelled: the user stopped the turn. This read-only tool had no effect.", isError: true),
            .toolResult(toolUseID: "b", content: "Not run: the user stopped the turn before this tool was called.", isError: true),
        ])
        XCTAssertEqual(WireFormat.violations(in: messages), [])
    }

    /// The broken implementation this library exists to prevent: on Stop, keep only the calls that have a
    /// result. The validator must catch it; if it didn't, the "every tool_use is answered" claim would be untested.
    func testValidatorCatchesTheNaiveStopThatDropsUnfinishedToolCalls() {
        var messages = WireFormat.messages(for: [stoppedTurn])
        guard messages.count == 3 else { return XCTFail("expected 3 messages") }
        messages[2].content.removeAll { if case .toolResult("b", _, _) = $0 { true } else { false } }
        XCTAssertEqual(WireFormat.violations(in: messages), [.missingToolResult(toolUseID: "b")])
    }

    func testStoppedTurnWithNoOutputMergesWithTheNextPromptIntoOneUserMessage() {
        let silent = TurnRecord(id: TurnID(1), prompt: "first", outcome: .stopped(.userStopped))
        let next = TurnRecord(id: TurnID(2), prompt: "second")
        let messages = WireFormat.messages(for: [silent, next])
        XCTAssertEqual(messages, [WireMessage(role: .user, content: [.text("first"), .text("second")])])
        XCTAssertEqual(WireFormat.violations(in: messages), [])
    }

    func testToolResultsStayAheadOfTheNextPromptWhenMerged() {
        let next = TurnRecord(id: TurnID(2), prompt: "did it send?")
        let messages = WireFormat.messages(for: [stoppedTurn, next])
        guard let last = messages.last, last.content.count == 3 else { return XCTFail("expected a merged last message") }
        XCTAssertEqual(last.content[2], .text("did it send?"))
        XCTAssertEqual(WireFormat.violations(in: messages), [])
    }

    func testInterruptedTextCarriesAMarkerWordedForTheStopReason() {
        for (reason, phrase) in [(StopReason.userStopped, "the user stopped the turn"),
                                 (.superseded, "the user sent a new message, which replaced this turn"),
                                 (.turnDeadline, "the turn reached its time limit"),
                                 (.sessionClosed, "the conversation was closed")] {
            let turn = TurnRecord(id: TurnID(1), prompt: "p",
                                  iterations: [IterationRecord(text: "Half an ans", interrupted: true)],
                                  outcome: .stopped(reason))
            XCTAssertEqual(WireFormat.messages(for: [turn]).last?.content,
                           [.text("Half an ans\n\n[Response interrupted: \(phrase).]")])
        }
        XCTAssertEqual(WireFormat.interruptionMarker, "[Response interrupted: the user stopped the turn.]")
    }

    func testCompleteTextHasNoInterruptionMarker() {
        let turn = TurnRecord(id: TurnID(1), prompt: "p", iterations: [IterationRecord(text: "Done.")])
        XCTAssertEqual(WireFormat.messages(for: [turn]).last?.content, [.text("Done.")])
    }

    func testValidatorFlagsAnOrphanToolResult() {
        let messages = [
            WireMessage(role: .user, content: [.text("hi")]),
            WireMessage(role: .assistant, content: [.text("hello")]),
            WireMessage(role: .user, content: [.toolResult(toolUseID: "x", content: "", isError: false)]),
        ]
        XCTAssertEqual(WireFormat.violations(in: messages), [.orphanToolResult(toolUseID: "x")])
    }

    func testValidatorFlagsAToolResultAfterText() {
        let messages = [
            WireMessage(role: .user, content: [.text("hi")]),
            WireMessage(role: .assistant, content: [.toolUse(id: "x", name: "t", input: "{}")]),
            WireMessage(role: .user, content: [.text("by the way"), .toolResult(toolUseID: "x", content: "", isError: false)]),
        ]
        XCTAssertEqual(WireFormat.violations(in: messages), [.toolResultAfterText(index: 2)])
    }

    func testValidatorFlagsADuplicateToolResult() {
        let result = WireBlock.toolResult(toolUseID: "x", content: "", isError: false)
        let messages = [
            WireMessage(role: .user, content: [.text("hi")]),
            WireMessage(role: .assistant, content: [.toolUse(id: "x", name: "t", input: "{}")]),
            WireMessage(role: .user, content: [result, result]),
        ]
        XCTAssertEqual(WireFormat.violations(in: messages), [.duplicateToolResult(toolUseID: "x")])
    }

    func testValidatorFlagsADuplicateToolUseIDAcrossMessages() {
        let use = WireBlock.toolUse(id: "x", name: "t", input: "{}")
        let result = WireBlock.toolResult(toolUseID: "x", content: "", isError: false)
        let messages = [
            WireMessage(role: .user, content: [.text("hi")]),
            WireMessage(role: .assistant, content: [use]),
            WireMessage(role: .user, content: [result]),
            WireMessage(role: .assistant, content: [use]),
            WireMessage(role: .user, content: [result]),
        ]
        XCTAssertEqual(WireFormat.violations(in: messages), [.duplicateToolUseID("x")])
    }

    func testValidatorFlagsATrailingUnansweredToolUse() {
        let messages = [
            WireMessage(role: .user, content: [.text("hi")]),
            WireMessage(role: .assistant, content: [.toolUse(id: "x", name: "t", input: "{}")]),
        ]
        XCTAssertEqual(WireFormat.violations(in: messages), [.missingToolResult(toolUseID: "x")])
    }

    func testValidatorFlagsRoleOrderAndEmptyMessages() {
        let messages = [
            WireMessage(role: .assistant, content: []),
            WireMessage(role: .assistant, content: [.text("again")]),
        ]
        XCTAssertEqual(
            WireFormat.violations(in: messages),
            [.firstMessageNotUser, .emptyMessage(index: 0), .rolesDoNotAlternate(index: 1)]
        )
    }

    func testValidatorAcceptsAnEmptyHistory() {
        XCTAssertEqual(WireFormat.violations(in: []), [])
    }

    func testRetentionDropsWholeTurnsFromTheFrontAndKeepsTheHistoryValid() {
        var transcript = Transcript()
        for number in 1...5 {
            let call = ToolCall(id: "t\(number)", name: "search")
            transcript.append(
                TurnRecord(id: TurnID(UInt64(number)), prompt: "p\(number)",
                           iterations: [IterationRecord(toolCalls: [call], results: [call.id: .succeeded("ok")]),
                                        IterationRecord(text: "done")],
                           outcome: .completed),
                retainingAtMost: 2
            )
        }
        XCTAssertEqual(transcript.turns.map(\.id.rawValue), [4, 5])
        XCTAssertEqual(WireFormat.violations(in: transcript.wireMessages), [])
    }

    func testRetentionLimitBelowOneStillKeepsTheLatestTurn() {
        var transcript = Transcript()
        transcript.append(TurnRecord(id: TurnID(1), prompt: "a"), retainingAtMost: 0)
        transcript.append(TurnRecord(id: TurnID(2), prompt: "b"), retainingAtMost: -3)
        XCTAssertEqual(transcript.turns.map(\.id.rawValue), [2])
    }

    func testTranscriptRoundTripsThroughJSON() throws {
        var transcript = Transcript()
        transcript.append(stoppedTurn, retainingAtMost: 10)
        let decoded = try JSONDecoder().decode(Transcript.self, from: JSONEncoder().encode(transcript))
        XCTAssertEqual(decoded, transcript)
    }

    func testEveryOutcomeMapsToNonEmptyToolResultTextAndOnlyEffectsThatHappenedAreNotErrors() {
        let all: [ToolOutcome] = [
            .succeeded("x"), .failed("x"), .timedOut(idempotencyKey: nil), .timedOut(idempotencyKey: "k"), .discarded,
            .interrupted(idempotencyKey: "k"), .abandonedBeforeCommit, .completedAfterStop("x"),
            .outcomeUnknown(idempotencyKey: "k"), .notStarted, .skipped(reason: "x"),
        ]
        for outcome in all { XCTAssertFalse(outcome.toolResultContent.isEmpty, "\(outcome)") }
        XCTAssertEqual(all.filter { !$0.isError }, [.succeeded("x"), .completedAfterStop("x")])
        XCTAssertTrue(ToolOutcome.interrupted(idempotencyKey: "k-1").toolResultContent.contains("k-1"))
        XCTAssertTrue(ToolOutcome.outcomeUnknown(idempotencyKey: "k-2").toolResultContent.contains("k-2"))
        XCTAssertTrue(ToolOutcome.timedOut(idempotencyKey: nil).toolResultContent.contains("It had no effect"))
        XCTAssertFalse(ToolOutcome.timedOut(idempotencyKey: "k-3").toolResultContent.contains("no effect"))
    }

    func testRequestReportsLatestPromptAndIterationIndex() {
        let call = ToolCall(id: "a", name: "search")
        let turn = TurnRecord(id: TurnID(1), prompt: "find food",
                              iterations: [IterationRecord(toolCalls: [call], results: ["a": .succeeded("3 places")])])
        let request = ModelRequest(messages: WireFormat.messages(for: [turn]))
        XCTAssertEqual(request.latestPrompt, "find food")
        XCTAssertEqual(request.iterationIndex, 1)
        XCTAssertEqual(request.latestToolResult(named: "search"), "3 places")
        XCTAssertNil(request.latestToolResult(named: "send"))
        XCTAssertEqual(ModelRequest(messages: []).iterationIndex, 0)
        XCTAssertEqual(ModelRequest(messages: []).latestPrompt, "")
    }
}
