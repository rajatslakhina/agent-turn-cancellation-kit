# TurnScope

**"Stop" should stop this turn, not the session.** A Swift package for the hardest button in an in-app AI agent: the one that interrupts it mid-answer while it is calling tools that send email, take payments or hold reservations.

[![CI](https://github.com/rajatslakhina/agent-turn-cancellation-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/agent-turn-cancellation-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![iOS 18+ · macOS 15+](https://img.shields.io/badge/iOS%2018%2B%20%C2%B7%20macOS%2015%2B-blue) ![License: MIT](https://img.shields.io/badge/License-MIT-green)

Demo app: (added after the companion repo is pushed — see below)

## The problem

A user taps Stop while the agent is halfway through "book a table and invite the team". Three things can go wrong, and the obvious implementation gets all three wrong:

1. **The session dies with the turn.** If Stop cancels the task the agent loop runs in, that task stays cancelled forever: in Swift today, `Task.isCancelled` never goes back to `false`. The next prompt starts already cancelled. [SE-0568 (task cancellation scopes)](https://forums.swift.org/t/se-0568-task-cancellation-scopes/90920), in review this week, exists because of exactly this.
2. **An irreversible tool is cancelled at the wrong moment.** Cancelling an email send *after* it reached the mail server does not un-send it. It only means the app, and the model, no longer know whether it went out. Child-task cancellation and a plain `withDeadline` both cancel regardless of that moment.
3. **The next request is rejected.** The Claude Messages API requires every assistant `tool_use` block to be answered by a `tool_result` block at the start of the next user message. A Stop that drops the unfinished tool calls makes the *next* turn's request invalid, so the bug shows up one turn later than the tap that caused it.

## The design

| Layer | Type | What it guarantees |
|---|---|---|
| Session | `AgentSession` (actor) | Each user turn runs in its own unstructured `Task`: a separate cancellation domain. Stop, a superseding prompt or the turn deadline cancels that task only. Turns are serialized, so the next turn always sees the previous turn's final record. |
| Turn | `TurnRunner` | Stream → tools → stream until the model stops asking for tools. Every exit path returns a `TurnRecord` with an outcome, so a stopped turn's partial text and tool results always reach the transcript. |
| Tool | `ToolExecutor` + `CommitGate` | Tools run outside the turn's cancellation domain. A one-lock gate decides, race-free, whether a stop arrived before or after the tool's point of no return. |
| History | `WireFormat` | Builds the next request from recorded turns, synthesizing a `tool_result` for every call, including calls that never ran, and validates the result against the rules a stop most often breaks. |

### Three tool classes, three meanings of "Stop"

Every tool declares a `ToolEffect`. Side-effecting tools must call `context.commit()` immediately before the irreversible step.

| Class | Stop before commit | Stop after commit | What the model is told |
|---|---|---|---|
| `.pure` | Cancelled, result discarded | (pure tools don't need to commit) | "This read-only tool had no effect." |
| `.idempotent` | Cancelled | (same) | "May have reached the server; retrying with idempotency key … is safe." |
| `.sideEffecting` | Gate closed, `commit()` throws, effect provably never starts | Allowed to finish (up to `postCommitGrace`) | "Completed before the stop took effect" or, if it never reports back, "Unknown: check status with idempotency key …" |

`commit()` and the stop's `close()` run under the same `Mutex`, so exactly one wins. When the stop wins, the executor returns **immediately**, without waiting for a slow tool to notice cancellation, because the gate guarantees the tool can no longer start its effect. When the commit wins, the turn waits for the tool (bounded), and the transcript records that the effect happened.

### What a stop records

```text
user       Book dinner for 4 on Friday and invite the team.
assistant  Sora Kitchen has 7:30 pm. Holding it and inviting the team.
           tool_use toolu_2 hold_table · tool_use toolu_3 send_invites
user       tool_result toolu_2: Held a table for 4 at Sora Kitchen, Friday 7:30 pm
           tool_result toolu_3: Completed before the stop took effect (it had already passed
                                its point of no return): Calendar invite sent to 4 people
```

## Using it

```swift
import TurnScope

struct SendInvites: AgentTool {
    let name = "send_invites"
    let effect = ToolEffect.sideEffecting
    let deadline = Duration.seconds(10)

    func run(_ call: ToolCall, context: ToolContext) async throws -> String {
        let draft = try await prepareInvite(call.input)          // cancellable
        try context.commit()                                      // point of no return
        try await mailer.send(draft, idempotencyKey: context.idempotencyKey)
        return "Invite sent"
    }
}

let session = AgentSession(id: conversationID, model: myClaudeClient, tools: [SendInvites()])
let turn = try await session.send("Invite the team to Friday dinner")
for await event in turn.events { render(event) }       // .textDelta, .toolCommitted, .ended(…)

await session.stop(turn.id)    // stops this turn only; a late tap for an old turn is ignored
```

Your `ModelClient` wraps the real streaming request; ending iteration of its stream must abort the HTTP request (cancel the `URLSession` task in `onTermination`). `ScriptedModel` is the deterministic implementation the tests and the demo use.

## Trade-offs and rejected alternatives

- **One `Task` per turn instead of one long-lived loop task.** The loop is simpler and is what most first implementations do; it is also the design that cannot recover from Stop (see the test below). The cost of per-turn tasks is that ordering must be enforced explicitly: each turn awaits the previous turn's task before it reads the transcript.
- **A commit gate instead of `withDeadline` around each tool.** A deadline that cancels unconditionally is right for pure tools and wrong for side-effecting ones. The gate makes the deadline commit-aware with one extra call in the tool.
- **No automatic compensation.** Undoing a committed effect (refund, "unsend") is a product decision, and often impossible. The library records `completedAfterStop` and tells the model, which can then offer to undo it. Auto-compensation was rejected because it would hide a real effect behind a second, possibly failing, one.
- **Return immediately on a pre-commit stop, rather than waiting for the tool to exit.** Stop latency is bounded by the gate, not by the slowest tool's cancellation handling. The abandoned tool task may keep running briefly in the background until it observes cancellation; its result is discarded.
- **Serialized turns.** A superseding prompt waits for the stopped turn to drain (at most `postCommitGrace` once a committed tool is involved). Running them concurrently would let the new turn read a transcript that is missing the old turn's tool results.

## Honest limits

- **SE-0568 and SE-0526's `withDeadline` are not used.** Neither has shipped in a toolchain. The package gets per-turn cancellation domains from unstructured tasks and commit-aware deadlines from its own supervisor, using only APIs available in Swift 6.0.
- **The gate is a contract, not enforcement.** A side-effecting tool that performs its effect *before* calling `commit()` defeats it. The executor does catch a side-effecting tool that returns success without ever committing, and reports it as a contract violation.
- **`.outcomeUnknown` stops waiting; it does not stop the work.** A committed tool that overruns `postCommitGrace` keeps running detached and its eventual result is not delivered. Reconcile with the idempotency key.
- **Tools in one response run sequentially**, in the order the model requested them.
- **No real network client ships here.** `ModelClient` is the seam; the package includes `ScriptedModel` only. `WireFormat` mirrors the Messages API's block shapes and the tool-result rules above; it does not serialize JSON or check the rest of the API's schema.
- **Persistence is a protocol.** `TranscriptStore` receives a checkpoint after every turn, stopped ones included; only an in-memory store ships. `Transcript` is `Codable`.
- **Bounded, not unlimited:** per response at most 100,000 characters and 16 tool calls, at most 8 responses per turn, 50 retained turns, a 120 s turn deadline and a 2 s post-commit grace by default. All configurable; out-of-range values are clamped.

## Tests that would fail against a broken implementation

`swift test` runs 63 XCTest tests (58 in `TurnScopeTests`, 5 in `TurnScopeUITests`). The ones the claims above rest on:

- `testStoppingATurnLeavesTheSessionAndTheCallerUsableForTheNextTurn` runs "stop turn 1, then send turn 2", and `testTheSameCheckFailsForASessionThatStopsByCancellingItsOwnLoop` runs the *same* check against a deliberately broken session that cancels its own loop task, and asserts that it fails.
- `testValidatorCatchesTheNaiveStopThatDropsUnfinishedToolCalls` removes one synthesized `tool_result` and asserts the validator reports it.
- `testSideEffectingToolStoppedBeforeCommitIsAbandonedAndItsEffectNeverRuns` and `testSideEffectingToolStoppedAfterCommitRunsToCompletionExactlyOnce` count real effects, not reported outcomes.
- `testRacingStopAgainstCommitAlwaysReportsWhatReallyHappened` races stop against commit on real threads 200 times and checks that every reported outcome matches the effect count; `testConcurrentCommitAndCloseHaveExactlyOneWinner` races the gate itself 500 times.
- Deadline and grace-period tests run on a manual clock, so they are exact rather than timing-dependent.

## Verification

Verification statement: (written after CI reports — see below)

## Requirements

Swift 6.0+ (Swift 6 language mode), iOS 18+ / macOS 15+ (for `Synchronization.Mutex`).

```swift
.package(url: "https://github.com/rajatslakhina/agent-turn-cancellation-kit.git", from: "1.0.0")
```

Products: `TurnScope` (the core) and `TurnScopeUI` (the SwiftUI console the demo app shows).

## License

MIT. See [LICENSE](LICENSE).
