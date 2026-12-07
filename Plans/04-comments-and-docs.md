# Step 4 — Comment and documentation touch-ups

**Status:** done (2026-12-05) — all touch-ups applied; `swift build` green
(no warnings), 85/85 tests pass; stale-comment sweep clean
**Depends on:** steps 2–3 (so the comments describe the shipped reality)
**Files touched:** `Sources/Helpers/HTTP.swift`, `Sources/Helpers/StreamingBody.swift`,
`Sources/CTerrapinWinHTTP/include/terrapin_winhttp.h` (only if step 2 adjusted the
contract), `README.md`

## Why

The codebase documents its transport layers heavily in file-header comments (the
408 investigation relied on them), and those comments currently describe a Windows
URLSession path that will no longer exist. Keep them truthful.

## Changes

### `Sources/Helpers/HTTP.swift`

- Header comment block: rewrite the "Platform behaviour" section —
  - Apple platforms: unchanged (`URLSession.bytes(for:)`).
  - **Windows: async WinHTTP shim** (`CTerrapinWinHTTP`), chosen to work around
    swift-corelibs-foundation #5532 (uploads whose headers+body exceed one ~64 KB
    socket send-buffer fill stall forever after the first `WSAEWOULDBLOCK`).
  - Linux: unchanged (delegated URLSession, libcurl-based, unaffected).
- `sendStreaming` doc comment: note it is now the Linux-only path.
- `send(request:timeout:session:)` doc: note the `session` parameter is ignored on
  Windows (WinHTTP opens its own handles per request).

### `Sources/Helpers/StreamingBody.swift`

- Header comment: `StreamingBodyFeed`/`HeadWaiter` are now **transport-agnostic** —
  fed by the WinHTTP shim on Windows and by the URLSession delegate on Linux.
- `StreamingDelegate`: note it is used on Linux only (dead but harmless on Windows;
  decide during implementation whether to gate it `#if !os(Windows)` — keep the file
  compiling either way).
- Document the new generic keep-alive slot (step 3) on `StreamingBodyFeed`.

### `Sources/CTerrapinWinHTTP/include/terrapin_winhttp.h`

- No changes expected. If step 2's behavior verification (EOF signaling, proxy
  constant, IPv6 host form) forced a contract adjustment, update the header comment
  in the same commit.

### `README.md`

- One short note (Diagnostics section or a new "Networking" line): Windows builds
  use a WinHTTP transport for all HTTP to avoid the Foundation upload-stall bug
  (#5532); no user-facing behavior change expected. Keep it to 2–3 sentences.

## Acceptance

- No stale comments describing a Windows URLSession transport.
- `swift build` green on Windows and macOS after edits.

## Verification log (step 4 done)

- **`HTTP.swift`** — the header comment block, the `send(request:timeout:session:)`
  doc (session unused on Windows), and the `sendStreaming` doc (Linux-only) were
  already rewritten during step 3; verified in place, nothing further needed.
- **`StreamingBody.swift`** — header comment rewritten during step 3; the
  `StreamingBodyFeed` class doc now describes both transports and the keep-alive
  slot. **Decision taken: gate.** `StreamingDelegate` and the
  `keepAliveDelegate` field are now `#if !os(Windows)` (Linux-only), and
  `sendStreaming`'s guard became `#if !canImport(Darwin) && !os(Windows)` —
  required because `sendStreaming` references `StreamingDelegate` and is never
  called on Windows (the `send` branch returns `sendWinHTTP` there). The Windows
  binary no longer carries the dead URLSession delegate code.
- **`terrapin_winhttp.h`** — comment-only correction (no contract semantics
  changed): the "calling th_cancel from inside a callback would deadlock" note is
  stale since step 2's span protocol. Replaced with the measured behavior: from
  the callback's own thread `th_cancel` latches the record terminal and returns
  at once (span-exit performs the teardown); from any other thread it drains and
  closes; no further callbacks fire once terminal is latched.
- **`OpenAICompatibleClient.swift`** — the dedicated-session comment no longer
  claims Windows derives a fresh session from it (the session is unused there;
  WinHTTP opens its own handles per request).
- **`README.md`** — added a three-sentence "Platform networking" note at the end
  of "How it works", and completed the project-structure listing (Helpers now
  shows HTTP/NetworkMonitor/StreamingBody/WinHTTPTransport; new
  `CTerrapinWinHTTP/` target listed).
- `swift build` green on Windows (exit 0, no warnings); `swift test` 85/85.
- macOS: unaffected by construction — every edited guard is Windows-based
  (`StreamingBody.swift` is `#if !canImport(Darwin)` in its entirety, the
  new gates exclude/include Windows only, the header is not in the macOS graph,
  README/comments are inert); not verifiable on this host.
- Stale-comment sweep (`Windows and Linux stream`, `delegate-fed streaming`,
  `non-Darwin streaming transport`, Windows/URLSession comment grep): only the
  new accurate comments remain.