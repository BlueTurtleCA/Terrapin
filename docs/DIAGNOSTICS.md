# Diagnostics

## Where logs go

Terrapin logs through Swift's `os.Logger` (subsystem `ca.blueturtle.terrapin`,
category `ACP`). On Apple platforms that means the unified log — visible in
Xcode's console, Console.app, and the IDE's agent log output. On platforms
without `os.log` (Windows, Linux) logging falls back to stderr.

Every request to the AI server is logged as one line per phase:

- `LLM request -> POST ...` — the request: URL, model, slot id, reasoning
  effort, body size, and message/tool counts.
- `LLM request failed before response (...)` — the request never produced a
  response head, with the elapsed time and error.
- `LLM response head: HTTP <status> (…s)` — the response head arrived, with
  elapsed time.
- `LLM error response: HTTP <status> …` + `LLM error response body: …` —
  non-2xx responses, with the body (capped at 2,000 characters).
- `LLM error chunk: …` — a server-reported error inside the SSE stream (e.g.
  an `{"error":{"code":"request_timeout"}}` chunk), surfaced verbatim as
  `⚠️ AI server error: …` in the conversation.
- `LLM stream interrupted: …` — the body dropped mid-stream, with the exact
  `URLError` code.
- `LLM idle watchdog fired: …` — no bytes for 300 seconds.
- `LLM response was empty …` — the stream ended with no content, tool calls,
  or reasoning.
- `LLM turn complete: …` / `LLM turn failed: …` — per-turn timing and
  outcome.

## Debug logging (`--debug-log`)

With `--debug-log` (or `AI_DEBUG_LOG`), Terrapin writes:

- **Every LLM request body** to `~/.terrapin/logs/NNNN.json`, numbered per
  process, pretty-printed with sorted keys so consecutive files can be diffed
  to find where the prompt prefix diverges (useful for KV-cache prefix-stability
  debugging).
- **Every MCP tool call** (name, arguments, and result) from the declared MCP
  servers, appended to `~/.terrapin/logs/mcp_stdio.log` (stdio servers) and
  `~/.terrapin/logs/mcp_http.log` (HTTP/SSE servers).

## Other on-disk state

- `~/.terrapin/sessions/` — persisted session state (working directory, chat
  history, plan, selections). Sessions not updated for 30 days are removed on
  startup.
- `./.terrapin/web/` (in the session's working directory) — cache for large
  `web_fetch` results.