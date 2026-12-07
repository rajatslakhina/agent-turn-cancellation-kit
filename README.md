# TurnScope

**"Stop" should stop this turn, not the session.** A Swift package for the hardest button in an in-app AI agent: the one that interrupts it mid-answer while it is calling tools that send email, take payments or hold reservations.

[![CI](https://github.com/rajatslakhina/agent-turn-cancellation-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/agent-turn-cancellation-kit/actions/workflows/ci.yml)
![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![iOS 18+ · macOS 15+](https://img.shields.io/badge/iOS%2018%2B%20%C2%B7%20macOS%2015%2B-blue) ![License: MIT](https://img.shields.io/badge/License-MIT-green)

**Demo app:** [agent-turn-cancellation-demo-app](https://github.com/rajatslakhina/agent-turn-cancellation-demo-app), an iPhone app that runs every Stop scenario below, with screenshots from a Simulator run.

## The problem

A user taps Stop while the agent is halfway through "book a table and invite the team". Three things can go wrong, and the obvious implementation gets all three wrong:

1. **The session dies with the turn.** If Stop cancels the task the agent loop runs in, that task stays cancelled forever: in Swift today, `Task.isCancelled` never goes back to `false`, so the next prompt starts already cancelled. [SE-0568 (task cancellation scopes)](https://forums.swift.org/t/se-0568-task-cancellation-scopes/90920), reviewed November–December 2026, exists because of exactly this.
2. **An irreversible tool is cancelled at the wrong moment.** Cancelling an email send *after* it reached the mail server does not un-send it. It only means the app and the model no longer know whether it went out. Child-task cancellation and a plain `withDeadline` both cancel regardless of that moment.
3. **The next request is rejected.** The Claude Messages API requires every assistant `tool_use` block to be answered by a `tool_result` block at the start of the next user message. A Stop that drops the unfinished tool calls makes the *next* turn's request invalid, so the bug surfaces one turn after the tap that caused it.

## The design

```mermaid
sequenceDiagram
    participant UI
    participant S as AgentSession (actor)
    participant T as Turn task
    participant X as ToolExecutor
    participant G as CommitGate
    participant B as Tool backend
    participant St as TranscriptStore
    UI->>S: send(prompt)
    S->>T: new Task per turn (own cancellation domain)
    T->>T: stream model response until .end
    T->>X: execute(tool_use)
    X->>B: tool runs in its own task (not cancelled with the turn)
    X-->>St: checkpoint at dispatch: call running
    B->>G: commit() just before the irreversible step
    G-->>St: checkpoint: call committed, no result yet
    UI->>S: stop(turn)
    S->>T: record reason, cancel turn task
    T->>X: stop request
    X->>G: close()
    alt gate still open
        G-->>X: closed: commit() will throw, effect never starts
        X-->>T: .abandonedBeforeCommit (returns at once)
    else already committed
        G-->>X: refused: let it finish
        B-->>X: result (or grace period elapses)
        X-->>T: .completedAfterStop / .failed (after commit, with key) / .outcomeUnknown
    end
    T->>S: finish(record): a tool_result for every tool_use
    S-->>St: checkpoint (never blocks the next turn)
```

| Layer | Type | What it guarantees |
|---|---|---|
| Session | `AgentSession` (actor) | Each user turn runs in its own unstructured `Task`: a separate cancellation domain. Stop, a superseding prompt or the turn deadline cancels that task only. A stop for a finished turn is ignored. Turns are serialized, so the next turn always sees the previous turn's final record. |
| Turn | `TurnRunner` | Stream → tools → stream until the model stops asking for tools. Every exit path (completed, stopped, failed) returns a record with an outcome, and every tool call it received is answered: with its result, or as not run (`.notStarted` after a stop, `.skipped` after a failure). |
| Tool | `ToolExecutor` + `CommitGate` | Tools run outside the turn's cancellation domain. A one-lock gate decides, race-free, whether a stop arrived before or after the tool's point of no return. |
| History | `WireFormat` | Builds the next request from recorded turns, synthesizing a `tool_result` for every call, including calls that never ran, and validates it against the rules a stop most often breaks. |
| Persistence | `TranscriptStore`, `AgentSession(…, restoring:)` | A checkpoint when each tool is dispatched, when it commits, when it finishes and when the turn ends. A non-blocking writer saves them; sequence numbers make sure an older snapshot never overwrites a newer one. Restoring after the app was killed words each unfinished call by what is known: committed → `.outcomeUnknown`; running idempotent → "The request may have reached the server", with its key; running side-effecting → "Check for a write with idempotency key … before retrying", because the commit may postdate the last saved checkpoint; running pure → "no effect". |

### Three tool classes, three meanings of "Stop"

Every tool declares a `ToolEffect`. Side-effecting tools must call `context.commit()` immediately before the irreversible step.

| Class | Stop before commit | Stop after commit | What the model is told |
|---|---|---|---|
| `.pure` | Cancelled, result discarded | (pure tools don't commit) | "This read-only tool had no effect." |
| `.idempotent` | Cancelled | (idempotent tools needn't commit) | "The request may have reached the server. To retry safely, call the tool again with `"idempotency_key": "…"` in its input." |
| `.sideEffecting` | Gate closed and the tool cancelled; `commit()` would throw, so the effect provably never starts | Allowed to finish (up to `postCommitGrace`) | "Completed before the stop took effect"; if it throws, "Error: failed after its point of no return…" with the key; if it never reports back, "Unknown: … Check whether it happened before retrying…" |

`commit()` and the stop's `close()` run under the same `Mutex`, so exactly one wins. When the stop wins, the executor returns **immediately** rather than waiting for a slow tool to notice cancellation, because the gate guarantees the tool can no longer start its effect. When the commit wins, the turn waits for the tool, at most `postCommitGrace`. The transcript then records `.completedAfterStop`, or `.failed` with the retry key if the tool throws after committing, or `.outcomeUnknown` if it hasn't reported back by then.

**Retries can be deduplicated.** Every result that leaves an effect uncertain gives the model the call's idempotency key: interrupted or timed-out idempotent calls, `.outcomeUnknown`, a tool error after commit, an idempotent tool's error, a side-effecting tool that returned without committing (its effect was unguarded), and writes that were running when the app was terminated. The instruction is library text, so it survives tool-output truncation. Each one tells the model to pass the key back as `"idempotency_key"` in the retry's input. `ToolContext.idempotencyKey` then returns the *original* key, so a backend that deduplicates by key applies the write once. An echoed key is accepted only if this session issued it to an earlier call **of the same tool** whose outcome was uncertain; anything else gets a fresh key, so a confused or prompt-injected model can't make a new write look like a duplicate of an unrelated one. For this to work, a tool must declare an optional `idempotency_key` string in the input schema it gives the model, and its backend must deduplicate on it.

**Failures are described truthfully, too.** Only an error's type reaches the model unless a tool overrides `describe(_:)`. If the turn fails mid-response, the partial text is sent with "[Response failed before it finished.]".

**Stops are described truthfully.** The model is told *why* a turn stopped: "the user stopped the turn", "the user sent a new message, which replaced this turn", "the turn reached its time limit" or "the conversation was closed". The same applies to the marker appended to cut-off text.

### What a stop records

The last iteration of a turn stopped right after `send_invites` committed (most of the full history is in the demo's *Next request* screenshot):

```text
assistant  Sora Kitchen has 7:30 pm. Holding it and inviting the team.
           tool_use toolu_2 hold_table {"venue":"Sora Kitchen"}
           tool_use toolu_3 send_invites {"attendees":4}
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

let session = AgentSession(id: conversationID, model: myClaudeClient, tools: [SendInvites()],
                           store: myStore, restoring: savedTranscript)   // your store's last checkpoint, if any

// Send: render events as they arrive.
let turn = try await session.send("Invite the team to Friday dinner")
Task { for await event in turn.events { render(event) } }   // .textDelta, .toolCommitted, .ended(…)

// The Stop button, from anywhere: ends this turn only. A late tap for an old turn is ignored.
func stopTapped() { Task { await session.stop(turn.id) } }

// After a stop: effects the app may need to surface or compensate.
let attention = await session.transcript.effectsNeedingAttention
// calls that completed after a stop, plus every call whose result handed the model a retry key
```

Your `ModelClient` wraps the real streaming request. It yields `.end` when the response is complete (`message_stop`), and ending iteration of its stream must abort the HTTP request. `ScriptedModel` is the deterministic implementation the tests and the demo use. A sketch of the two contract points against the Messages API's server-sent events. It is **not compiled or tested**, and it omits request building and tool-input JSON accumulation:

```swift
struct MessagesClient: ModelClient {
    let session: URLSession
    let makeRequest: @Sendable (ModelRequest) -> URLRequest   // POST /v1/messages with "stream": true

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, _) = try await session.bytes(for: makeRequest(request))
                    for try await line in bytes.lines {
                        switch SSE.parse(line) {                     // your SSE/JSON decoding
                        case .textDelta(let text)?: continuation.yield(.textDelta(text))
                        case .toolUse(let call)?:   continuation.yield(.toolUse(call))   // after input_json is complete
                        case .messageStop?:         continuation.yield(.end)             // contract point 1
                        case nil:                   continue
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }   // contract point 2: a Stop aborts the HTTP request
        }
    }
}
```

## What ships

- **`TurnScope`**: the production core. Depend on this.
- **`TurnScopeUI`**: a reference console (`AgentConsoleView`) and the scripted dinner-planner scenario the demo app runs. Production apps shouldn't depend on it. It lives in this package for convenience: one `swift test` run in this repo's CI covers every demo scenario. The rejected alternative is a cleaner boundary: a local Swift package inside the demo repo, tested there. The costs of this choice have already shown up. v2.0.1 was a release made only to change demo behaviour, and `DemoScenario`, `EffectLedger` and `AutoStop` are public API of a library that doesn't need them.

## Trade-offs and rejected alternatives

- **One `Task` per turn instead of one long-lived loop task.** The loop is simpler and is what most first implementations do; it is also the design that cannot recover from Stop (see the tests below). The cost of per-turn tasks is that ordering must be enforced explicitly: each turn awaits the previous turn's task before it reads the transcript.
- **A commit gate instead of `withDeadline` around each tool.** A deadline that cancels unconditionally is right for pure tools and wrong for side-effecting ones. The gate makes the deadline commit-aware with one extra call in the tool.
- **No automatic compensation.** Undoing a committed effect (a refund, an "unsend") is a product decision, and often impossible. The library records `completedAfterStop`, tells the model, and lists such calls in `effectsNeedingAttention` so the app can offer an undo. Auto-compensation was rejected because it would hide a real effect behind a second, possibly failing one.
- **Return immediately on a pre-commit stop.** Stop latency is bounded by the gate, not by the slowest tool's cancellation handling. The price is that the cancelled tool task keeps running until it observes cancellation (see the limits below).
- **Serialized turns.** A superseding prompt waits for the stopped turn to drain (at most `postCommitGrace` once a committed tool is involved). Running them concurrently would let the new turn read a transcript missing the old turn's tool results.
- **Checkpoints are fire-and-forget, newest wins.** Awaiting the store in the turn would let a slow disk delay Stop. The writer saves one checkpoint at a time and always writes the newest pending one next, so the store never moves backwards.

## Honest limits

- **SE-0568 and SE-0526's `withDeadline` are not used.** Neither is available in the toolchains this was built with. Per-turn cancellation domains come from unstructured tasks; commit-aware deadlines come from the executor's supervisor.
- **The gate is a contract, not enforcement.** A side-effecting tool that performs its effect *before* calling `commit()` defeats it. The executor does catch a side-effecting tool that returns success without ever committing, and reports it as a contract violation.
- **Abandoned tools are not bounded.** A tool cancelled before commit keeps running until it observes cancellation, which may be never. A tool reported `.outcomeUnknown` is never cancelled at all (it had committed), so it runs until it finishes on its own. These tasks are neither counted nor limited, and a late result is not delivered. Reconcile with the idempotency key.
- **Checkpoints are only as durable as your store.** Each checkpoint is submitted at its moment but saved asynchronously. If the process dies before the store writes the commit checkpoint, the last saved one shows the call as merely running, which is why recovery tells the model to check for a write with the call's key before retrying a running side-effecting call, and never says it had no effect. Only an in-memory store ships.
- **Tools in one response run sequentially**, in the order the model requested them.
- **No real network client ships here.** `ModelClient` is the seam; the package includes `ScriptedModel` only. `WireFormat` mirrors the Messages API's block shapes and its tool-result rules; it does not serialize JSON or check the rest of the API's schema.
- **Retry keys and attention cover retained turns only.** Open keys and `effectsNeedingAttention` are computed from the turns the transcript keeps (`maxRetainedTurns`, 50 by default). Once an uncertain write's turn is dropped, a retry gets a fresh key and the call leaves the attention list, so read the list before older turns age out.
- **Redaction is a default, not a guarantee.** A tool that overrides `describe(_:)` decides what the model sees of its errors. A model-stream error's full description is persisted in `TurnOutcome.failed` (it is never sent to the model), so treat the stored transcript as sensitive.
- **Idempotency is only as good as the backend.** The library hands the same key to a retry; deduplication happens only if the tool sends the key and its backend honours it. A model that echoes an eligible key for the same tool but a genuinely *different* request (another table, another recipient) would get that request deduplicated away. A key is accepted only while it is open: from the result that handed it out until a call that used it is known to have taken effect. A retry that provably did nothing leaves the key open. That makes such a mix-up unlikely, but keys are not bound to the request's content.
- **Bounded, with defaults:** per response at most 100,000 characters (text plus each tool call's id, name and input) and 16 tool calls; 8 responses per turn; tool output cut to 20,000 characters; 50 retained turns; a 120 s turn deadline; a 2 s post-commit grace. Every setting is clamped to a stated range (see `AgentSession.Configuration`).
- **Toolchains:** built and tested with Xcode 27.2 / Swift 6.4.2 locally, and with the default Xcode of GitHub's `macos-26` runner in CI. Older toolchains are untested.

## Tests that would fail against a broken implementation

`swift test` runs 101 XCTest tests: 88 in `TurnScopeTests` and 13 in `TurnScopeUITests`. The claims above rest on these:

- **Stop then send again.** `testStoppingATurnLeavesTheSessionAndTheCallerUsableForTheNextTurn` stops turn 1 and sends turn 2. `testTheSameCheckFailsForASessionThatStopsByCancellingItsOwnLoop` runs the same check against a deliberately broken session that cancels its own loop task, and asserts that it fails.
- **The validator catches the bug.** `testValidatorCatchesTheNaiveStopThatDropsUnfinishedToolCalls` removes one synthesized `tool_result` and asserts that the validator reports it.
- **Real effects, not reported outcomes.** The stop-before-commit and stop-after-commit executor tests count the effects that actually happened.
- **The stop-vs-commit race.** `testRacingStopAgainstCommitAlwaysReportsWhatReallyHappened` holds the tool at its commit point and releases it at the same moment as the stop, 200 times, alternating the order. It asserts that every reported outcome matches the effect count, and that both orders actually occurred.
- **First stop reason wins.** `testFirstStopReasonWinsOverADeadlineThatFiresLater` keeps the turn alive so the deadline really fires after Stop. A last-writer-wins flag would fail it.
- **Retries reuse the key, and only when they should.** `testRetryThatEchoesTheIdempotencyKeyReachesTheToolWithTheSameKey`, `testEchoedKeyIsIgnoredForADifferentToolOrAKeyNeverIssuedForRetry`, `testRetryKeyClosesOnceTheRetrySucceeds`, `testRetryThatProvablyDidNothingLeavesTheKeyOpen`, `testRetryInstructionSurvivesOutputTruncation`, and `testToolTextImitatingTheRetryInstructionIsStillTruncated`.
- **Crash recovery, through a real session.** `testCheckpointAtCommitRecoversAsOutcomeUnknownAfterTheAppIsTerminated` restores from the checkpoint taken at the commit moment. `testCheckpointAtDispatchRecoversAnInFlightIdempotentCallWithItsKey` restores while an idempotent call is still running, then retries it with the recovered key. `testRunningSideEffectAtTerminationIsRecoveredCautiouslyAndNeedsAttention` does the same for a side effect that was still preparing, restoring through `AgentSession(restoring:)` and retrying with the recovered key. `testWriteThatFailsAfterCommitHandsOutItsKeyAndNeedsAttention` covers a send that went out and then threw. `testCheckpointWrittenByV2_0_1StillRestores` decodes a checkpoint produced by v2.0.1's code.
- **No secrets in tool results, and truthful stop reasons.** `testModelStreamErrorTextNeverReachesTheModel` and `testDeadlineStopIsDescribedAsTheTimeLimitNotTheUser`.
- **Checkpoint ordering.** `testCheckpointWriterDropsASnapshotOlderThanOneAlreadyAccepted`.
- **No trap on huge durations.** `testSystemClockClampsDurationsThatWouldTrap` lets the sleep actually start before cancelling it. Removing the clamp makes it crash.
- **Deadlines and grace periods.** These run on a manual clock and assert that nothing fires one millisecond early. This includes a deadline that passes after commit with no stop, which then waits exactly the grace period before reporting `.outcomeUnknown`.
- **Demo scenarios.** `ConsoleScenarioTests` drives the demo's view model through every launch-argument scenario.

## Verification

What was verified for v2.1.7, and how:

- **Locally** (Xcode 27.2, Swift 6.4.2, macOS 27.2):
  - `rm -rf .build && swift build -Xswiftc -warnings-as-errors`: 0 warnings, 0 errors.
  - `swift test -Xswiftc -warnings-as-errors`: 101 tests, 0 failures, three consecutive runs.
  - `xcodebuild -scheme TurnScope-Package -destination 'generic/platform=iOS Simulator' build`: succeeded.
- **Mutation checks.** These were run on scratch copies and not shipped. Dropping the synthesized `tool_result`s, treating every stop as pre-commit, removing `SystemTurnClock`'s clamp, and letting a no-effect retry close a key each make tests fail or crash.
- **CI** (the badge above; history on the Actions tab). On every push to `main`, the `macos-26` runner runs `swift build` and `swift test` with warnings as errors, and builds the package for the generic iOS Simulator destination.
- **Simulator.** The [demo app](https://github.com/rajatslakhina/agent-turn-cancellation-demo-app), built against this release from GitHub, was launched on an iPhone 17 / iOS 27.2 Simulator once per scenario and screenshotted. The demo README lists exactly which scenarios ran.

## Requirements

Swift 6 language mode (`swift-tools-version: 6.0`), iOS 18+ / macOS 15+ (for `Synchronization.Mutex`).

```swift
.package(url: "https://github.com/rajatslakhina/agent-turn-cancellation-kit.git", from: "2.1.7")
```

## License

MIT. See [LICENSE](LICENSE).
