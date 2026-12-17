<p align="center">
  <img src="assets/terrapin.jpg" width="256" alt="Terrapin">
</p>

# Terrapin

Terrapin is an agent-client protocol server for Xcode 27 that runs against any OpenAI-compatible endpoint, including local models. Build your own custom harness.

## What is Terrapin?

Terrapin is a self-hosted coding agent that plugs directly into Xcode. It speaks the **Agent Client Protocol (ACP)** over `stdin`/`stdout`, so Xcode can launch it as a custom agent and drive it with plain JSON-RPC. On the other side, it talks to **any OpenAI-compatible chat-completions server** — `llama.cpp`, LM Studio, an `mlx` server, or a remote endpoint — which means you can run the whole thing on your own hardware with a local model.

```
Xcode  ⇄  (ACP / JSON-RPC)  ⇄  Terrapin  ⇄  (OpenAI-compatible HTTP)  ⇄  your model server
```

Highlights:

- **Read, edit, build, test, and debug** the project open in the IDE, through the IDE's own MCP tools plus native ACP file and terminal tools.
- **A full agentic loop** (up to 500 turns): prompt the model, execute the tool calls it requests, feed the results back, and repeat until it produces a final answer.
- **Streaming** answer and thinking tokens to the client as they are generated.
- **Context management**: auto-detects the server's context length, evicts stale tool results, and compacts older history when it approaches the limit (`/compact` forces it on demand).
- **KV cache reuse** by pinning each session to a stable server slot (llama.cpp), so follow-up turns only process the delta.
- **Resumable sessions** — state and chat history persist to `~/.terrapin/sessions/`, so `session/load` restores a conversation after a restart.
- **Project instructions and skills** — picks up `AGENTS.md` from the working directory and loads reusable skill packs on demand.
- **Web access** — built-in `web_fetch` and `web_search` tools that fail fast when the machine is offline.
- **Vision** — image files can be returned to the model as images, gated on the server's report of the model's vision support.
- **Any ACP client** — Xcode, Android Studio, Snail, or a generic client each get their own system prompt and toolset.

## How it works

When a client sends a prompt, Terrapin:

1. Loads (or creates) the session's chat history and builds the system prompt from a bundled per-client template, injecting the working directory, platform instructions, and any `AGENTS.md` instructions.
2. Starts the MCP servers the client declared for the session and registers their tools alongside the built-in ones.
3. Sends the history to the model's `/v1/chat/completions` endpoint along with all available tools, streaming the response.
4. If the model returns tool calls, it executes each one, appends the results to the history, and loops back to step 3.
5. When the model returns a final answer, it streams the text to the client and saves the updated history.

**Tools are discovered, not hard-coded.** Xcode declares its own MCP server in the session's `mcpServers` list; Terrapin performs the MCP handshake against it and pulls the live tool list, so it automatically supports whatever tools your Xcode build exposes. The same applies to any ACP client that declares servers — Android Studio, for example, sends an `nc` pipe into the IDE's "ide-tools" server. Terrapin spawns or connects to each declared server (stdio, streamable HTTP, or legacy SSE) and registers the tools it advertises; the servers are torn down when the session is deleted.

Which tools the model is offered — and how each tool call is presented in the IDE (its `kind` and `title`) — is decided by a per-client `MCPToolPolicy`: Xcode's policy offers a curated set of build, test, diagnostic, and documentation tools (file access stays with the native tools), Android Studio's offers a fixed set of IDE tools, and Snail and generic clients are unrestricted. Vision-only tools (SwiftUI and Compose preview rendering) are withheld from models the server reports as non-vision.

**Platform networking.** On Windows, all HTTP goes through a small async WinHTTP transport (`Sources/CTerrapinWinHTTP`) that works around a swift-corelibs-foundation bug in which uploads over ~64 KB stall forever (issue #5532). macOS and Linux use URLSession; there is no user-visible behavior difference.

## Requirements

- macOS 15 or later, or Windows
- Xcode 27 for the Xcode integration (provides its own MCP server and the ACP agent host); on Windows the generic client template is used automatically
- Swift 6.4 toolchain
- A running OpenAI-compatible server (`llama.cpp`, LM Studio, `mlx` server, etc.)

## Getting started

Start a local model server — for example, with `llama.cpp`:

```sh
llama-server -m /path/to/model.gguf -np 4 -c 32768 --port 8080
```

Build and run Terrapin, pointing it at the server:

```sh
swift build
.build/debug/terrapin --server http://localhost:8080 --model default --slots 4
```

(`swift run terrapin` works too.) Then point your ACP client at the binary: Xcode 27 launches it as a custom agent and communicates over `stdin`/`stdout`. From there you can ask it to read, edit, build, and test your project.

### Configuration

CLI arguments take precedence over environment variables.

| Flag | Environment variable | Default | Description |
| --- | --- | --- | --- |
| `--server` | `AI_SERVER_URL` | `http://localhost:8080` | Base URL of the OpenAI-compatible server. The client posts to `<server>/v1/chat/completions`. |
| `--model` | `AI_MODEL` | first listed | Model name sent in each chat-completion request. When unset, Terrapin uses the first model the server lists at `/v1/models`, falling back to the `default` alias when the server lists none. |
| `--context-window` | `AI_CONTEXT_WINDOW` | auto-detected | Override the context window size (in tokens). By default it is read from the server's `/v1/models` endpoint, falling back to 16384. |
| `--slots` | `AI_SLOTS` | `1` | Number of server-side context slots (llama.cpp `-np` / `n_parallel`). Sessions are pinned to a slot so the KV cache is reused across turns. |
| `--debug-log` | `AI_DEBUG_LOG` | `false` | Write each LLM request body and MCP tool call to `~/.terrapin/logs/` for prefix-stability debugging. |
| `--default-client` | `AI_DEFAULT_CLIENT` | `xcode` | Client assumed when the connecting ACP client does not identify itself (`xcode`, `androidstudio`, `snail`, or `generic`). |
| `--skills-dir` | `AI_SKILLS_DIR` | none | Additional skill directories. The flag is repeatable; the environment variable is colon-separated on macOS/Linux and semicolon-separated on Windows. |
| `--prompt-file` | `AI_PROMPT_FILE` | none | Path to a markdown file whose contents replace the bundled client-specific system prompt template for every session — one Terrapin process per mode/persona (e.g. `snail --server-command "terrapin --prompt-file ~/.config/my-agent/system-prompt.md"`). The file supports the same `{{CWD}}`, `{{PLATFORM_INSTRUCTIONS}}`, `{{TERMINAL_TOOLS}}`, and other placeholders as the bundled templates. Tilde prefixes expand; a missing or empty file is a startup error. |
| `--reasoning-levels` | `AI_REASONING_LEVELS` | model-reported | Comma-separated reasoning levels advertised in the `thought_level` session config option. By default Terrapin advertises the levels the model itself reports (the `efforts` in its `reasoning` object at `/v1/models`), prefixed with `none`, and advertises no selector when the server reports none. An empty value always advertises no reasoning selector. |
| — | `TAVILY_API_KEY` | unset | If set, `web_search` uses the Tavily API; otherwise it falls back to DuckDuckGo. |

## Tools

- **IDE and client-declared MCP tools** — whatever the session's declared MCP servers advertise, filtered by the client's `MCPToolPolicy` (which also decides each call's presentation). Tool calls run over the same JSON-RPC transport and stream `tool_call` / `tool_call_update` notifications.
- **Native ACP file tools** — `read_file`, `write_file`, `edit_file`, `grep_file`, `list_directory`, `move_file`, `delete_file`. When the client's declared server offers them, reads and writes route through the IDE's tools under the hood (`read_file` → `XcodeRead`, `write_file` → `XcodeWrite`, `move_file` → `XcodeMV`, `delete_file` → `XcodeRM`, `list_directory` → `XcodeLS`) so the IDE always stays in sync — reads see unsaved editor changes — with a fallback to the ACP client channel and then the local disk. `read_file` also reads image files (PNG, JPEG, GIF, WebP, TIFF, BMP, HEIC) as images: it sniffs the format from the file's leading bytes and, on platforms with image decoding, downsamples the longest edge to ~1568px and re-encodes under a 1MB budget before sending it to the model; other platforms pass the bytes through unchanged, capped by the 25MB file limit. Image payloads live only in the in-memory conversation — persisted history keeps a note in their place.
- **Terminal tools** — `run_command` (one-shot) plus `terminal_create`, `terminal_output`, `terminal_wait_for_exit`, `terminal_kill`, and `terminal_release` for long-running commands. Offered only when the client advertises the ACP `terminal` capability; terminals are embedded in their tool call so the client can show live output, and any the session still holds are released on cancel or delete.
- **`update_plan`** — lets the model report its current working plan, which the client renders as an ACP plan and which survives compaction and session reload. (See [docs/PROTOCOL.md](docs/PROTOCOL.md).)
- **`web_fetch`** — fetches an HTTP/HTTPS URL and returns its text content; content larger than ~50KB is saved to `.terrapin/web/` in the workspace with a preview returned instead.
- **`web_search`** — searches the live web (Tavily when `TAVILY_API_KEY` is set, DuckDuckGo otherwise). Both web tools fail fast with an actionable message when the machine is offline, and the model is told when connectivity changes.
- **`use_skill`** — loads the full instructions of a skill from the catalog in the system prompt.

## Sessions

Session state (working directory, chat history, plan, model and reasoning selections) persists to `~/.terrapin/sessions/`; `session/load` restores it and replays the conversation to the client. Sessions not updated for 30 days are removed on startup.

Clients can steer a running turn with `_session/steering`: the message is injected at the next model-call boundary, or the client is told to re-send it as an ordinary prompt when no turn is running. The model and reasoning level can be changed mid-session through ACP session config options (see [docs/PROTOCOL.md](docs/PROTOCOL.md)).

## Skills

Terrapin supports **skills**: reusable instruction packs stored as markdown. A skill is a directory containing a `SKILL.md` file with YAML frontmatter:

```markdown
---
name: git-release-notes
description: Generate release notes from git history. Use when the user asks for changelogs or release notes.
---
# Git Release Notes
1. Run `git log --oneline <last-tag>..HEAD` ...
```

Skills are discovered from these locations (highest precedence first; the first definition of a name wins, and at most 50 skills are advertised):

| Location | Scope |
| --- | --- |
| `<workspace>/.terrapin/skills/<name>/` | Project — commit to the repo to share with the team |
| `~/.terrapin/skills/<name>/` | User — personal, applies to all projects |
| `--skills-dir` / `AI_SKILLS_DIR` | Extra directories |
| Bundled `Resources/skills/<name>.md` | Shipped with the binary |
| `<workspace>/.agents/skills/<name>/` and `<workspace>/.agent/skills/<name>/` | Project — standard agent-skills directories (e.g. skills installed by `android skills add --project=.`) |
| `~/.agents/skills/<name>/` | User — standard agent-skills directory |

Only each skill's name and description go into the system prompt; when a request matches, the model calls `use_skill` to load the full instructions. A skill may reference sibling files (scripts, templates, docs), which the model can open with `read_file`. New skills are picked up when a new session starts.

## Project structure

```
Terrapin/
├── Package.swift
├── docs/                      # Protocol reference + diagnostics guide
├── assets/                    # README logo
└── Sources/
    ├── CLI/                   # Entry point, ACP JSON-RPC server, config,
    │                          # bundled prompt templates and skills
    ├── Agent/                 # Agentic loop, LLM client protocol,
    │                          # SSE streaming client for /v1/chat/completions
    ├── Tools/                 # Tool providers: web, skills, plans, native
    │                          # ACP file/terminal tools (ACP/), stdio and
    │                          # HTTP/SSE MCP clients, per-client tool policy
    ├── Helpers/               # Context detection + compaction, HTTP
    │                          # transports (incl. the WinHTTP bridge), skill
    │                          # catalog, streaming bodies, network monitor
    ├── Stores/                # Chat message + tool-call models, session
    │                          # persistence, client detection, on-disk paths
    ├── Logger/                # os.Logger (Apple) / stderr logging
    ├── Enums/                 # Shared enums (MCP errors)
    └── CTerrapinWinHTTP/      # Windows-only async WinHTTP C shim
```

Tests live in `Tests/` (Helpers, Tools, and Agent test targets).

## More documentation

- [docs/PROTOCOL.md](docs/PROTOCOL.md) — the ACP methods Terrapin handles, session config options, plans, the `/compact` and `/debug` commands, and a manual smoke test.
- [docs/DIAGNOSTICS.md](docs/DIAGNOSTICS.md) — where logs go, the per-request log lines, and what `--debug-log` writes.

## License

MIT — see [LICENSE](LICENSE).