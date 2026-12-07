<p align="center">
  <img src="assets/terrapin.jpg" width="256" alt="Terrapin">
</p>

# Terrapin

Terrapin is an agent-client protocol server for Xcode 27 that runs against any OpenAI-compatible endpoint, including local models. Build your own custom harness.

## What is Terrapin?

Terrapin is a self-hosted coding agent that plugs directly into Xcode. It speaks the **Agent Client Protocol (ACP)** over `stdin`/`stdout`, so Xcode can launch it as a custom agent and drive it with plain JSON-RPC. On the other side, it talks to **any OpenAI-compatible chat-completions server** — `llama.cpp`, LM Studio, an `mlx` server, or a remote endpoint — which means you can run the whole thing on your own hardware with a local model.

In short:

```
Xcode  ⇄  (ACP / JSON-RPC)  ⇄  Terrapin  ⇄  (OpenAI-compatible HTTP)  ⇄  your model server
```

### What it can do

- **Read, edit, build, test, and debug** the project open in Xcode through Xcode's native MCP tools (Xcode declares its own MCP server in the session's `mcpServers` list, and Terrapin discovers the live tool list from it at runtime).
- **Browse the web** with built-in `web_fetch` and `web_search` tools (Tavily when `TAVILY_API_KEY` is set, DuckDuckGo otherwise).
- **Run a full agentic loop**: prompt the model, execute the tool calls it requests, feed the results back, and repeat until it produces a final answer (up to 50 turns).
- **Stream** answer and thinking tokens to Xcode as they are generated.
- **Stay within the model's context window** by auto-detecting the server's context length and compacting older history when it gets close.
- **Reuse the server's KV cache** by pinning each session to a stable slot (llama.cpp), so follow-up turns only process the delta.
- **Resume previous sessions** — session state (working directory + chat history) is persisted to `~/.terrapin/sessions/`, so `session/load` restores a conversation after a restart. Sessions not updated for 30 days are removed automatically on startup.
- **Pick up project instructions** from an `AGENTS.md` file in the working directory.
- **Load skills** — reusable instruction packs (`SKILL.md` files) discovered from the project, user, and bundled directories, and loaded on demand via the `use_skill` tool.

## How it works

When Xcode sends a prompt, Terrapin:

1. Loads (or creates) the session's chat history and builds the system prompt from the bundled template, injecting the working directory and any `AGENTS.md` instructions.
2. Starts the MCP servers the client declared for the session (Xcode declares its own MCP server in the session's `mcpServers` list) and registers their tools.
3. Sends the history to the model's `/v1/chat/completions` endpoint along with all available tools, streaming the response.
4. If the model returns tool calls, it executes each one (Xcode MCP tools or web tools), appends the results to the history, and loops back to step 3.
5. When the model returns a final answer, it streams the text to Xcode and saves the updated history.

The Xcode tools are not hard-coded. Xcode declares its own MCP server in the session's `mcpServers` list, Terrapin performs the MCP handshake against it, and pulls the live tool list, so it automatically supports whatever tools your Xcode build exposes. Which of those tools the model is offered — and how each tool call is presented in the IDE (its `kind` and `title`) — is decided by a per-client `MCPToolPolicy`: Xcode's policy offers a curated set of build, test, diagnostic, and documentation tools (file access stays with the native tools), Android Studio's policy currently offers everything its "ide-tools" bridge advertises, and any other client gets an unrestricted policy. The native file tools additionally route through the IDE's Xcode tools under the hood (when the declared server offers them): `read_file` → `XcodeRead` (reads see unsaved editor changes), `write_file` → `XcodeWrite`, `move_file` → `XcodeMV`, `delete_file` → `XcodeRM`, and `list_directory` → `XcodeLS` — so the IDE always stays in sync, with a fallback to the ACP client channel when the IDE does not offer the tool or the call fails.

The same applies to any ACP client that declares its own MCP servers. If `session/new` or `session/load` carries an `mcpServers` list (Android Studio sends one — an `nc` pipe into the IDE's "ide-tools" server), Terrapin spawns each stdio server, runs the MCP handshake, and registers the tools the server advertises, filtered by the connected client's policy. The servers are torn down when the session is deleted.

**Platform networking.** On Windows, all HTTP goes through a small async WinHTTP transport (`Sources/CTerrapinWinHTTP`) — a workaround for a swift-corelibs-foundation bug in which uploads over ~64 KB stall forever (issue #5532). macOS and Linux use URLSession as before, and there is no user-visible behavior difference.

## Requirements

- macOS 15 or later, or Windows
- Xcode 27 for the Xcode integration (provides its own MCP server and the ACP agent host); on Windows the generic client template is used automatically
- Swift 6.4 toolchain
- A running OpenAI-compatible server (`llama.cpp`, LM Studio, `mlx` server, etc.)

## Building

```sh
swift build
```

The executable is produced at `.build/debug/terrapin`. You can also run it directly with:

```sh
swift run terrapin
```

## Configuration

Terrapin is configured with CLI arguments, which take precedence over environment variables.

| Flag | Environment variable | Default | Description |
| --- | --- | --- | --- |
| `--server` | `AI_SERVER_URL` | `http://localhost:8080` | Base URL of the OpenAI-compatible server. The client posts to `<server>/v1/chat/completions`. |
| `--model` | `AI_MODEL` | `default` | Model name sent in each chat-completion request. |
| `--context-window` | `AI_CONTEXT_WINDOW` | auto-detected | Override the context window size (in tokens). By default it is read from the server's `/v1/models` endpoint. |
| `--slots` | `AI_SLOTS` | `1` | Number of server-side context slots (llama.cpp `-np` / `n_parallel`). Sessions are pinned to a slot so the KV cache is reused across turns. |
| `--debug-log` | `AI_DEBUG_LOG` | `false` | Write each request body to `~/.terrapin/logs/NNNN.json` for prefix-stability debugging. |
| `--default-client` | `AI_DEFAULT_CLIENT` | `xcode` | Client assumed when the connecting ACP client does not identify itself (`xcode`, `androidstudio`, `snail`, or `generic`). |
| `--skills-dir` | `AI_SKILLS_DIR` | none | Additional skill directories. The flag is repeatable; the environment variable is colon-separated on macOS/Linux and semicolon-separated on Windows. |

One additional, optional variable:

| Variable | Description |
| --- | --- |
| `TAVILY_API_KEY` | If set, `web_search` uses the Tavily API; otherwise it falls back to DuckDuckGo. |

## Diagnostics

Every request to the AI server is logged to stderr (and to Xcode/Android Studio's console or agent log output) as one line per phase:

- `LLM request -> POST ...` — the request: URL, model, slot, body size, message/tool counts.
- `LLM response head: HTTP <status> (…s)` — the response head arrived, with elapsed time.
- `LLM error response: HTTP <status> …` + `LLM error response body: …` — non-2xx responses, with the body (capped at 2,000 characters).
- `LLM error chunk: …` — a server-reported error inside the SSE stream (e.g. an `{"error":{"code":"request_timeout"}}` chunk), surfaced verbatim as `⚠️ AI server error: …` in the conversation.
- `LLM stream interrupted: …` — the body dropped mid-stream, with the exact `URLError` code.
- `LLM idle watchdog fired: …` — no bytes for 300 seconds.
- `LLM turn complete: …` / `LLM turn failed: …` — per-turn timing and outcome.

`--debug-log` additionally writes the exact request bodies to `~/.terrapin/logs/NNNN.json` for prefix-stability debugging.

## Usage

1. **Start a local model server.** For example, with `llama.cpp`:

   ```sh
   llama-server -m /path/to/model.gguf -np 4 -c 32768 --port 8080
   ```

2. **Run Terrapin**, pointing it at the server:

   ```sh
   terrapin --server http://localhost:8080 --model default --slots 4
   ```

3. **Point Xcode at it.** Xcode 27 launches the binary as a custom ACP agent and communicates over `stdin`/`stdout`. From there you can ask it to read, edit, build, and test your project.

### ACP protocol

Terrapin reads one JSON-RPC message per line from `stdin` and writes JSON-RPC responses and notifications to `stdout`. It handles:

| Method | Behavior |
| --- | --- |
| `initialize` | Returns the protocol version, agent capabilities, and agent info. |
| `session/new` | Creates a session (returns a `sessionId`) and records the working directory. |
| `session/load` | Restores a persisted session and replays its conversation as `session/update` notifications, then returns. |
| `session/delete` | Removes a persisted session. Deleting an unknown session succeeds silently. |
| `session/prompt` | Runs an agent turn, streaming `session/update` notifications (`agent_message_chunk`, `agent_thought_chunk`), then returns `stopReason: end_turn`. |
| `session/cancel` | Returns `stopReason: cancelled`. |

### Client detection

On `initialize`, Terrapin reads the client's `clientInfo` (name/title) to identify the connecting client. Xcode gets the Xcode-specific system prompt and its own MCP toolset (declared in the session's `mcpServers`); Android Studio gets the Android Studio prompt; Snail gets the Snail (Rust TUI) prompt; any other ACP client (VS Code, Zed, ...) gets a generic prompt and the client-agnostic tools (native ACP file tools + web tools). When a client does not identify itself, `--default-client` decides. Regardless of client, any stdio MCP servers the client declares in the session's `mcpServers` parameter are started and their tools registered.

## Tools

- **Xcode MCP tools** — Xcode declares its own MCP server in the session's `mcpServers` list; Terrapin runs the handshake against it and registers the tools it advertises, filtered by the connected client's `MCPToolPolicy` (which also decides each tool call's `kind`/`title`). Tool calls run over the same JSON-RPC transport and stream `tool_call` / `tool_call_update` notifications, exactly like any other declared server.
- **Client-declared MCP servers** — stdio servers from the ACP `mcpServers` parameter (e.g. Android Studio's `ide-tools`) are spawned per session, handshaken, and their full tool list registered. Tool calls run over the same JSON-RPC transport and stream `tool_call` / `tool_call_update` notifications; image content blocks are attached to the tool result for vision models. The legacy standalone-SSE transport (`sse`-type servers with a separate event stream opened at startup) works on all platforms: the stream is long-lived and never cut by a timeout - its body is consumed for the life of the connection.
- **Native ACP file tools** — `read_file`, `write_file`, `edit_file`, `grep_file`, `list_directory`, `move_file`, `delete_file`. `read_file` reads text files as text, and image files (PNG, JPEG, GIF, WebP, TIFF, BMP, HEIC) as images: it sniffs the format from the file's leading bytes, downsamples the longest edge to ~1568px, re-encodes it under a 1MB budget, and sends it to the model as an `image_url` content part (data URL). On platforms without image-decoding support (e.g. Windows) the image is passed through unchanged — original bytes, no resizing — capped only by the 25MB file limit. Image payloads live only in the in-memory conversation — persisted history keeps a note in their place instead of the base64.
- **`web_fetch`** — fetches an HTTP/HTTPS URL and returns its text content.
- **`web_search`** — searches the live web (Tavily or DuckDuckGo).
- **`use_skill`** — loads the full instructions of a skill from the `AVAILABLE SKILLS` catalog in the system prompt.

## Skills

Terrapin supports **skills**: reusable instruction packs stored as markdown files. A skill is a directory containing a `SKILL.md` file with YAML frontmatter:

```markdown
---
name: git-release-notes
description: Generate release notes from git history. Use when the user asks for changelogs or release notes.
---
# Git Release Notes
1. Run `git log --oneline <last-tag>..HEAD` ...
2. Group commits by type ...
```

Skills are discovered from these locations (highest precedence first; the first definition of a name wins):

| Location | Scope |
| --- | --- |
| `<workspace>/.terrapin/skills/<name>/` | Project — commit to the repo to share with the team |
| `~/.terrapin/skills/<name>/` | User — personal, applies to all projects |
| `--skills-dir` / `AI_SKILLS_DIR` (colon-separated) | Extra directories |
| Bundled `Resources/skills/<name>.md` | Shipped with the binary |

Only each skill's name and description are injected into the system prompt (the `AVAILABLE SKILLS` section). When a request matches a skill's description, the model calls `use_skill` to load the full instructions. A skill may reference sibling files in its directory (scripts, templates, reference docs), which the model can open with `read_file`.

Bundled skills use a flat layout — one uniquely named `.md` file per skill (e.g. `Resources/skills/git-commit.md`) — because the Swift build system flattens package resource directories into the bundle root, so two `SKILL.md` files in nested directories would collide. The frontmatter `name` still wins; the file's base name is the fallback.

To create a custom skill:

```sh
mkdir -p ~/.terrapin/skills/git-release-notes
# then write ~/.terrapin/skills/git-release-notes/SKILL.md
```

New skills are picked up when a new session starts.

## Testing Terrapin

To test that Terrapin can successfully connect with the AI server, enter the following via stdin:

```
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"debug1","cwd":"/tmp","prompt":"Reply with exactly: one"}}
{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"debug1","prompt":"Reply with exactly: two"}}
```

### `/debug` command

To replay raw JSON to the ACP client without involving the model, send `/debug <file>` as a prompt. The file holds one JSON object per `---`-delimited block, and each object is passed straight through `sendJSON` to the client (the session history is left untouched):

```
{
  "jsonrpc": "2.0",
  "method": "session/update",
  "params": { "sessionId": "debug1", "update": { "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": "hello" } } }
}
---
{
  "jsonrpc": "2.0",
  "method": "session/update",
  "params": { "sessionId": "debug1", "update": { "sessionUpdate": "agent_thought_chunk", "content": { "type": "text", "text": "thinking..." } } }
}
```

### `/compact` command

To compact a session's history on demand, send `/compact` as a prompt. Automatic compaction only fires when the estimated token count exceeds 90% of the context window; `/compact` bypasses that threshold and trims the conversation down to the most recent messages that fit within half the window. The outcome is reported through the usual compaction notifications, and the compacted history is saved to the session.

## Project structure

```
Terrapin/
├── Package.swift
├── LICENSE
├── README.md
├── assets/
│   └── terrapin.jpg               # README logo
└── Sources/
    ├── Agent/
    │   ├── Agent.swift                  # Agentic execution loop
    │   ├── LLMClient.swift              # LLM client protocol + response types
    │   └── OpenAICompatibleClient.swift # SSE streaming client for /v1/chat/completions
    ├── CLI/
    │   ├── main.swift                   # Entry point: wires config, tools, agent, server
    │   ├── ACPServer.swift              # ACP JSON-RPC server over stdin/stdout
    │   ├── Config.swift                 # CLI args + env var configuration
    │   └── Resources/
    │       ├── system_prompt_xcode.md          # Xcode-specific system prompt template
    │       ├── system_prompt_generic.md        # Generic (non-Xcode) system prompt template
    │       ├── system_prompt_androidstudio.md  # Android Studio (Kotlin/Compose) system prompt template
    │       ├── system_prompt_snail.md          # Snail (Rust TUI) system prompt template
    │       ├── platform_instructions_mac.md     # macOS platform block for {{PLATFORM_INSTRUCTIONS}}
    │       ├── platform_instructions_windows.md # Windows platform block for {{PLATFORM_INSTRUCTIONS}}
    │       ├── platform_instructions_linux.md   # Linux platform block for {{PLATFORM_INSTRUCTIONS}}
    │       └── skills/                  # Bundled skills (one <name>.md per skill)
    ├── CTerrapinWinHTTP/               # Windows HTTP transport (async WinHTTP C shim)
    │   ├── include/terrapin_winhttp.h  # Contract: callbacks, lifetime, error codes
    │   └── terrapin_winhttp.c          # Implementation
    ├── Enums/
    │   └── MCPError.swift
    ├── Helpers/
    │   ├── ContextManager.swift         # Context-window detection + history compaction
    │   ├── HTTP.swift                   # Shared HTTP helper (HTTP.send; per-platform transports)
    │   ├── NetworkMonitor.swift         # Connectivity monitoring
    │   ├── SkillCatalog.swift           # Skill discovery + SKILL.md frontmatter parsing
    │   ├── StreamingBody.swift          # Transport-agnostic chunk queue + head waiter
    │   └── WinHTTPTransport.swift       # WinHTTP bridge (Windows transport behind HTTP.send)
    ├── Logger/
    │   ├── Loggable.swift               # Logging protocol
    │   ├── OSLogger.swift               # os.Logger implementation
    │   └── ConsoleLogger.swift          # stderr implementation
    ├── Stores/
    │   ├── ChatMessage.swift            # Chat message + tool-call models
    │   ├── ClientKind.swift             # ACP client detection (Xcode, Android Studio, or generic)
    │   ├── SessionStore.swift           # Per-session history + working directory
    │   └── ToolDefinition.swift         # OpenAI-compatible tool schema models
    └── Tools/
        ├── ToolProvider.swift           # Tool provider protocol + registry
        ├── WebTools.swift               # web_fetch + web_search
        ├── SkillTools.swift             # use_skill
        ├── MCPStdioClient.swift         # client-declared stdio MCP servers (ACP mcpServers)
        └── MCPHTTPClient.swift          # client-declared HTTP/SSE MCP servers (ACP mcpServers)
```

## License

MIT — see [LICENSE](LICENSE).
