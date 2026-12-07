# Terrapin plan: mid-turn steering — `_meta.steering` capability + `_session/steering` request

*(Handoff plan for the Terrapin repo — intended location
`Terrapin/Plans/07-steering.md`, matching the numbered-plan convention there.
Written from snail's side; see
`docs/proposals/steering-and-queue.md` for the client design this serves.)*

**Status:** proposed
**Depends on:** Terrapin steps 1–6 (all done)
**Files touched:** `Sources/Agent/SteerBox.swift` (new);
`Sources/Agent/Agent.swift` (one parameter + drain in the turn loop);
`Sources/CLI/ACPServer.swift` (initialize `_meta`, dispatch case, prompt-task
wiring); `Tests/AgentTests/SteerBoxTests.swift` (new);
`Tests/AgentTests/AgentRunTests.swift` + `Fixtures.swift` (steering tests)

## Why

Clients (starting with snail) want to deliver a follow-up message **while a
turn is still running**, so the agent can change course between tool rounds
instead of waiting for `end_turn`. ACP v1 has one `session/prompt` per session
at a time and no core mid-turn channel; mid-turn delivery is an emerging
extension (used by `claude-agent-acp`) that Terrapin does not yet advertise or
implement. This step adds exactly that extension, server-side.

## The wire protocol (client contract)

Three moving parts, matching the `claude-agent-acp` steering extension:

1. **Advertisement** — the `initialize` result carries a **top-level
   `_meta.steering`** object (a sibling of `agentCapabilities`):

   ```json
   { "_meta": { "steering": { "supported": true } } }
   ```

2. **Request** — the client calls **`_session/steering`** while a turn is
   running: `{ "sessionId": "...", "prompt": "..." }`. `prompt` is accepted
   both as a plain string and as `ContentBlock[]` — the existing
   `ACPServer.extractParam` already handles both shapes, so no new parsing
   (and snail's plain-string prompts work as-is). This also settles snail's
   open question about prompt payload format: either works.

3. **Response** — `{ "outcome": ... }`:
   - `"injected"` — the message joined the running turn;
   - `"promptRequired"` + `"reason": "noRunningTurn"` — the turn had already
     settled; the message was **not** consumed and the client must re-send it
     as an ordinary `session/prompt`.

**Terrapin decision: never report `startedNewTurn`.** The extension lets an
idle steering request either spawn a detached new turn (`startedNewTurn`) or
hand the message back to the client (`promptRequired`, opt-in via
`_meta.steering.idleBehavior` on the request). Terrapin always answers
`promptRequired` when no turn is running — a turn spawned without a request
would have no id to answer and no client-side stream owner, and the client
(snail) re-sends via `session/prompt` anyway, which it already tracks, can
cancel, and records in its session log. The per-request `idleBehavior` field
can therefore be ignored (accepted and ignored; it never changes the answer).

## Scope

- **In scope:** the capability advertisement, the `_session/steering` method,
  message injection at safe points in `Agent.run`, and unit tests.
- **Out of scope:** echoing steered messages back as `user_message_chunk`
  (the client already echoed the message locally, and the message lives in
  history, so `session/load` replay shows it — see Notes); queueing/editing
  on the client side; ACP v2.

## New file: `Sources/Agent/SteerBox.swift`

The mailbox between the server's dispatch loop and the running turn. Swift 6
strict concurrency: `final class ... @unchecked Sendable` with an `NSLock`
(the codebase's established pattern — `ACPServer.taskLock`, the test fixtures):

```swift
/// Mailbox for mid-turn steering (`_session/steering`): messages the client
/// injects while a turn is running, drained by `Agent.run` at safe points.
public final class SteerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String] = []
    private var closed = false

    /// Queues a message for the running turn. Returns `false` once the box is
    /// closed (the turn ended): the message was NOT consumed and the caller
    /// must answer `promptRequired`.
    public func steer(_ message: String) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            pending.append(message)
            return true
        }
    }

    /// Closes the box: no further messages are accepted.
    public func close() {
        lock.withLock { closed = true }
    }

    /// Takes every queued message (joined with blank lines) in arrival order,
    /// or `nil` when none are queued. Works after `close()` — that is how a
    /// message that raced with turn end is still recovered.
    public func drain() -> String? {
        lock.withLock {
            guard !pending.isEmpty else { return nil }
            let joined = pending.joined(separator: "\n\n")
            pending.removeAll()
            return joined
        }
    }
}
```

## `Sources/Agent/Agent.swift` — drain at round boundaries

1. `run(...)` gains one parameter (defaulted, so every existing call site and
   test compiles unchanged):

   ```swift
   /// Mailbox for `_session/steering` messages; `nil` when the client did
   /// not (or cannot) steer. Drained at each round boundary.
   steerInbox: SteerBox? = nil,
   ```

2. Inside the `while currentTurn < maxTurns` loop, right after the
   `Task.isCancelled` check and **before** the compaction/`llmClient.complete`
   call:

   ```swift
   // Deliver messages that arrived via _session/steering since the last
   // model call. Round boundary only: a user message must never split a
   // tool_call from its tool result (the OpenAI-compatible history format
   // requires every tool_call to be answered before new content).
   if let steered = steerInbox?.drain() {
       history.append(ChatMessage(role: "user", content: steered))
       logger.debug("Injected steered message into session \(sessionId)")
   }
   ```

   Multiple steers arriving between rounds join into **one** user message
   (blank-line separated). Do **not** drain between individual tool calls
   inside a batch — see the Scope note above about history validity.

   The drain happens before `ContextManager.compactHistory`, so a steered
   message is subject to normal compaction accounting, and the append is
   tail-only, so the llama.cpp slot/KV-cache prefix stays stable.

## `Sources/CLI/ACPServer.swift`

### 1. Advertise the capability

In `handleInitialize`'s result dictionary, add a **top-level** `_meta` (a
sibling of `agentCapabilities`, per the extension):

```swift
"result": [
    "protocolVersion": 1,
    // Top-level _meta is where the steering extension advertises support.
    // Idle steering is always host-owned here: an idle _session/steering
    // answers promptRequired, never startedNewTurn.
    "_meta": ["steering": ["supported": true]],
    "agentCapabilities": [ ... unchanged ... ],
    ...
],
```

### 2. Carry the mailbox on the prompt task

`PromptTaskBox` gains the box (created per turn, alongside the task):

```swift
private final class PromptTaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
    let steer = SteerBox()
}
```

### 3. Wire it in `handlePrompt`

Pass `steerInbox: box.steer` to `agent.run`. After `agent.run` returns, and
**before** the `stopReason` response is sent:

```swift
// Close the steer box under the task lock so a racing _session/steering
// either landed before the close (injected; drained in the loop or below)
// or sees it closed (promptRequired). Nothing is lost either way.
self.taskLock.withLock { box.steer.close() }

// A steer that raced with turn end: queued before the close but after the
// loop's last drain. Append it to the saved history so the next turn sees
// it (the client was told "injected").
if let late = box.steer.drain(),
   var history = await self.sessionStore.history(for: sessionId) {
    history.append(ChatMessage(role: "user", content: late))
    await self.sessionStore.saveHistory(history, for: sessionId)
}
```

(`ChatMessage` comes from `Stores`, already imported. This also covers the
cancel path: a steer queued moments before `session/cancel` lands in history
for the next turn instead of vanishing.)

### 4. New dispatch case

In `handle(_:)`'s switch, before `default` (which currently answers unknown
methods with an empty result — steering needs a real `outcome` field):

```swift
case "_session/steering":
    await handleSteering(json: json, hasId: hasId, reqId: reqId)
```

```swift
/// Handles the _session/steering request: injects the message into the
/// session's running turn, or reports that no turn is running so the client
/// can re-send it as an ordinary session/prompt.
private func handleSteering(json: [String: Any], hasId: Bool, reqId: RPCID?) async {
    guard hasId, let reqId else { return }
    let params = json["params"] as? [String: Any]
    let sessionId = params?["sessionId"] as? String ?? ""
    // Same shapes as session/prompt: plain string or ContentBlock[].
    let text = Self.sanitizeXcodePrompt(Self.extractParam(params, key: "prompt"))

    guard !sessionId.isEmpty else {
        sendError(reqId: reqId, code: -32602, message: "Missing sessionId")
        return
    }
    guard !text.isEmpty else {
        sendError(reqId: reqId, code: -32602, message: "Missing prompt")
        return
    }

    let box = taskLock.withLock { promptTasks[sessionId]?.steer }
    if let box, box.steer(text) {
        sendJSON([
            "jsonrpc": "2.0",
            "id": reqId.value,
            "result": ["outcome": "injected"],
        ])
    } else {
        // No running turn (or it ended microseconds ago): the message was
        // NOT consumed; the client owns delivery.
        sendJSON([
            "jsonrpc": "2.0",
            "id": reqId.value,
            "result": ["outcome": "promptRequired", "reason": "noRunningTurn"],
        ])
    }
}
```

## Tests (swift-testing; follow `AgentRunTests.swift` conventions)

### New: `Tests/AgentTests/SteerBoxTests.swift`

- `steer` returns true and `drain` takes everything once (joined with `\n\n`),
  then returns nil.
- After `close`, `steer` returns false.
- `drain` after `close` still returns messages queued before the close (the
  race-recovery contract).
- Concurrent `steer`/`drain` from several tasks does not crash or lose
  messages (the Swift 6 Sendable check is the main guard; a smoke loop is
  enough).

### `Fixtures.swift`

- `AgentHarness.run(...)` gains `steerInbox: SteerBox? = nil`, passed through
  to `agent.run`.

### `Tests/AgentTests/AgentRunTests.swift` — new "Steering" section

- **A steered message joins the running turn at the next round boundary:**
  script `[toolCall response, final response]` on `FakeLLMClient`; steer from
  `FakeToolProvider.onExecute` (deterministic: fires between the two LLM
  calls). Assert the **second** LLM call's messages contain the user message
  positioned after the tool result, and that the saved history ends with
  `[assistant, tool, user(steered), assistant]`.
- **No user message between tool calls of one batch:** same setup with a
  two-call tool batch; assert the second call's messages keep every
  `tool_call` immediately answered by its `tool` message with no `user` role
  interleaved.
- **Multiple steers join into one user message:** steer twice mid-turn; the
  next call's history carries a single user message containing both, separated
  by a blank line.
- **A closed box injects nothing:** `close()` before `run`; a steered message
  stays queued (`drain` still returns it — the ACPServer race path) and the
  history is untouched.

### End-to-end (manual, verification-log style per step 3)

Drive a real `terrapin` subprocess over stdin/stdout: `initialize` (assert
`_meta.steering.supported`), `session/new`, a long `session/prompt` (e.g. a
tool-using task), then `_session/steering` mid-turn → `injected`, and again
after the turn settled → `promptRequired`. The snail side (step 2 of
`steering-and-queue.md`) is the intended real client; `SNAIL_SMOKE=1` against
a patched Terrapin exercises it.

## Acceptance

- `swift build` green on Windows and macOS, no warnings, Swift 6 strict
  concurrency.
- `swift test` green: all existing tests unchanged, plus the new SteerBox and
  Agent steering tests.
- `initialize` result carries `_meta.steering.supported == true`; clients that
  ignore `_meta` (Xcode, Android Studio) are unaffected — the new dispatch
  case is only reached if they send `_session/steering`.
- A steered message never splits a `tool_call` from its `tool` result in
  history, and is always either injected into the running turn or recoverable
  for the next one (no silent loss).

## Notes / deliberate choices

- **No `user_message_chunk` echo for steered messages.** The client echoed the
  text when it sent the steer; the message is in history, so replay shows it.
  Emitting a chunk would double-display in snail. (If another client ever
  needs it, the drain site in `Agent.run` is the place.)
- **`startedNewTurn` is never returned** — see the protocol decision above.
- **Injection is append-only** (tail of history), so llama.cpp slot KV-cache
  prefix reuse across the turn is preserved.
- **Cancel interaction:** a steer queued before a cancel that the loop never
  drains is appended to history by the ACPServer race path; the next turn sees
  it. The client was told `injected`, which is accurate enough (the message
  is durably delivered to the session).
- **Racing-turn-end window:** `steer()` answering `injected` while the loop
  has already passed its last drain is closed by the post-`run` close +
  drain-and-append sequence above; the only remaining inaccuracy is that such
  a message is answered in the *next* turn rather than the current one, which
  is unavoidable at a turn boundary.