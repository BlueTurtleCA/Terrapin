# ACP Protocol Reference

Terrapin speaks the Agent Client Protocol over `stdin`/`stdout`: it reads one
JSON-RPC 2.0 message per line and writes JSON-RPC responses and notifications
to `stdout`. It advertises protocol version 1.

## Requested methods

| Method | Behavior |
| --- | --- |
| `initialize` | Returns the protocol version, agent capabilities, and agent info. Reads the client's identity and capabilities (see below). |
| `session/new` | Creates a session (returns a `sessionId`), records the working directory, starts any MCP servers the request declares, and advertises the session's config options. |
| `session/load` | Restores a persisted session and replays its conversation as `session/update` notifications — including tool calls and their results (best-effort: inferred kind/title, settled statuses, no terminals or diffs) — then the session's current plan, then returns. |
| `session/set_config_option` | Changes a session config option (model or reasoning level) and responds with the complete config-options state. |
| `session/delete` | Stops the session's MCP servers, releases any terminals it holds, and removes its persisted state. Deleting an unknown session succeeds silently. |
| `session/prompt` | Runs an agent turn, streaming `session/update` notifications, then returns `stopReason: end_turn` (or `cancelled` if the turn was cancelled). A new prompt supersedes any in-flight turn for the session. |
| `session/cancel` | A notification (no response): stops the in-flight turn for the session; the pending `session/prompt` is answered with `stopReason: cancelled`. |
| `_session/steering` | Injects a message into the session's running turn. Responds `outcome: "injected"`, or `outcome: "promptRequired"` (reason `noRunningTurn`) when no turn is running, leaving delivery to the client. |

Any other method with an `id` receives an empty result; notifications for
unknown methods are ignored.

### `initialize` details

- **Client detection.** Terrapin reads the client's `clientInfo` (name and
  title) to identify the connecting client: Xcode, Android Studio, Snail, or
  generic. On Apple platforms it also detects Xcode from the `XCODE_*`
  environment variables Xcode injects into the agent process; on Windows the
  Xcode checks are skipped and an unidentified client falls back to the
  generic prompt. When the client does not identify itself, `--default-client`
  decides.
- **Client capabilities.** `clientCapabilities.terminal` gates the terminal
  tools (`run_command`, `terminal_create`, ...); omitted capabilities are
  unsupported. `clientCapabilities.session.compaction` gates
  `compaction_update` notifications — without it, compaction is reported as a
  one-line agent message instead.
- **Response.** `protocolVersion: 1`, `_meta.steering.supported: true`,
  `agentCapabilities` (`loadSession`, `sessionCapabilities.delete`, and
  `mcpCapabilities` for `http` and `sse`), `agentInfo` (name `Terrapin`,
  version `1.0.0`), and an empty `authMethods` list.

### `session/new` and `session/load`: declared MCP servers

Both requests may carry an `mcpServers` list (Xcode declares its own MCP
server; Android Studio sends an `nc` pipe into the IDE's "ide-tools" server).
For each declared server Terrapin spawns or connects to it (stdio, streamable
HTTP, or legacy SSE), runs the MCP handshake, and registers the tools it
advertises, filtered by the connected client's tool policy. The servers are
torn down when the session is deleted.

## Session updates sent by the agent

During a turn (and during `session/load` replay), Terrapin emits
`session/update` notifications with these update kinds:

- `user_message_chunk` — replayed user messages on `session/load`.
- `agent_message_chunk` / `agent_thought_chunk` — streamed answer and
  thinking text.
- `tool_call` / `tool_call_update` — tool call lifecycle (title, status, raw
  input, embedded terminals, content).
- `plan` — the session's working plan (see below).
- `usage_update` — context-window occupancy (`used` / `size`), so clients can
  keep a context meter current.
- `compaction_update` — structured compaction report, only when the client
  advertised the `session.compaction` capability.

## Session config options

The `session/new` and `session/load` responses advertise a `configOptions`
list: a `model` selector, built from the server's `/v1/models` catalog with
the configured `--model` always offered, and a `thought_level` selector, built
from the levels the model itself reports (the `efforts` in its `reasoning`
object at `/v1/models`), prefixed with `none`; `--reasoning-levels` overrides
them, and an empty list advertises no reasoning selector.
Clients change a value with `session/set_config_option`; Terrapin validates it
against the advertised options, persists the session's selection, and responds
with the complete config state. The selection is applied to every model call
of the turn: the model overrides the `model` field of the chat-completions
request, and the reasoning level is sent as `reasoning_effort` (no selection
sends nothing; a session that stored the pre-rename `off` level sends
`none`). Selections persist with the session, so a reloaded session restores
its selectors.

## Working plans (`update_plan`)

Terrapin exposes an `update_plan` tool through which the model reports its
current working plan — entries with a content and a `pending`, `in_progress`,
or `completed` status. Each update is sent to the client as a `plan` session
update and persisted with the session (replayed after the history on
`session/load`, and re-injected into the model's context after compaction).
Xcode is the exception: it never renders plans, so it does not get the tool —
instead Terrapin sends fixed placeholder plan updates around tool batches
because Xcode needs a plan notification to show artifacts.

## Slash commands

Three pseudo-commands are recognized as prompts, bypassing the model entirely.

### `/compact`

Compacts the session's history on demand. Automatic compaction only fires when
the estimated token count exceeds 90% of the context window; `/compact`
bypasses that threshold. The outcome is reported through the usual compaction
notifications, and the compacted history is saved to the session.

### `/debug <file>`

Replays raw JSON to the ACP client without involving the model. The file holds
one JSON object per `---`-delimited block, and each object is passed straight
through to the client (the session history is left untouched). Relative paths
resolve against the session's working directory. The placeholders
`[SessionId]` and `[UUID]` are replaced (case-insensitively) with the session
id and a fresh UUID before sending.

```
{
  "jsonrpc": "2.0",
  "method": "session/update",
  "params": { "sessionId": "[SessionId]", "update": { "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": "hello" } } }
}
---
{
  "jsonrpc": "2.0",
  "method": "session/update",
  "params": { "sessionId": "[SessionId]", "update": { "sessionUpdate": "agent_thought_chunk", "content": { "type": "text", "text": "thinking..." } } }
}
```

### `/prompt [name|list|off]`

Manages the session's custom system prompt. Custom prompts are plain `.md`
files discovered from `<project>/.terrapin/prompts` and `~/.terrapin/prompts`
(project wins on name conflicts); each file's contents replace the bundled
client-specific template for the session, with the same `{{CWD}}`,
`{{PLATFORM_INSTRUCTIONS}}`, `{{TERMINAL_TOOLS}}`, `{{NATIVE_TOOLS}}`,
`{{NETWORK_STATUS}}`, `{{VISION_STATUS}}`, `{{SKILLS}}`, and
`{{CUSTOM_INSTRUCTIONS}}` placeholders. Prompt names follow the skill-name
rules (lowercase letters, numbers, and hyphens).

- `/prompt` or `/prompt list` — lists the discovered prompts and their paths.
- `/prompt <name>` — selects the prompt for the session; the stored system
  message is swapped in place so it takes effect from the next turn, and the
  file is re-read on every turn so edits apply without a restart.
- `/prompt off` — clears the selection and restores the client default.

The selection is persisted with the session and restored on `session/load`.

## Agent-requested client methods

When the client advertises the matching capabilities, Terrapin sends requests
back over the same channel: `fs/read_text_file`, `fs/write_text_file` (native
file tools), and `terminal/create`, `terminal/output`,
`terminal/wait_for_exit`, `terminal/kill`, `terminal/release` (terminal tools).
Client responses are correlated by request id and routed back to the awaiting
tool call.

## Manual smoke test

To test that Terrapin can successfully connect with the AI server, enter the
following via stdin:

```
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"debug1","cwd":"/tmp","prompt":"Reply with exactly: one"}}
{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"debug1","prompt":"Reply with exactly: two"}}
```