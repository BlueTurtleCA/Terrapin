# Step 3 — Swift transport: `WinHTTPTransport.swift` + `HTTP.send` branch

**Status:** done (2026-12-05) — `swift build` green (no warnings, Swift 6 mode);
85/85 existing tests pass; the bridge was exercised end-to-end with a throwaway
probe (256 KB upload byte-exact through the real client stack; incremental
streaming confirmed — see the verification log)
**Depends on:** steps 1–2
**Files touched:** `Sources/Helpers/WinHTTPTransport.swift` (new);
`Sources/Helpers/HTTP.swift` (branch + header comment);
`Sources/Helpers/StreamingBody.swift` (keep-alive slot only)

## Why

All network traffic funnels through `HTTP.send` (LLM completions, MCP streamable
HTTP, web fetches, model-info probes, network monitor), so swapping the Windows
transport here fixes every 64 KB+ upload stall at once. The shim's callbacks bridge
into the **existing** `HeadWaiter` + `StreamingBodyFeed` machinery — no new streaming
plumbing, and `HTTPBody.Iterator` / the client's 300 s idle watchdog keep working
untouched.

## Scope

- **Windows:** every `HTTP.send` call goes through WinHTTP (user decision: full
  replacement, not just the LLM path — MCP streamable-HTTP POSTs can also exceed
  64 KB).
- **Linux:** unchanged (URLSession delegate path).
- **Darwin:** unchanged.
- The `session:` parameter of `send(request:timeout:session:)` stays in the
  signature (callers unchanged); it is simply unused on Windows.

## New file: `Sources/Helpers/WinHTTPTransport.swift`

Entire file inside `#if os(Windows)`. `import CTerrapinWinHTTP`.

### URL decomposition (pure function, unit-tested in step 5)

`URLComponents(url:resolvingAgainstBaseURL:)` → scheme (`http`/`https` only, else
throw), host (non-empty), `port ?? (https ? 443 : 80)`, path = `percentEncodedPath`
(empty → `"/"`), `url_path` = path + `"?" + percentEncodedQuery` when a query is
present. IPv6 literals: `URLComponents.host` strips brackets — verify what
`WinHttpConnect` accepts and re-add brackets if needed (step 6 item; test `[::1]`).

### Header blob

From `request.allHTTPHeaderFields`: `"Name: Value\r\n"` pairs, excluding
`Host`/`Content-Length` (case-insensitive; WinHTTP generates both). Defensively
strip CR/LF from values. Empty dict → pass `NULL`/`""`.

### Callback bridge

- `final class BridgeContext` holding the `StreamingBodyFeed`, `HeadWaiter`, the
  response `URL`, and a `headDelivered` flag. Handed to C as
  `Unmanaged.passUnretained(ctx).toOpaque()`; a keep-alive object (below) retains it
  for the request's lifetime.
- Three top-level `@convention(c)` trampolines (no captures; recover the context via
  `Unmanaged<BridgeContext>.fromOpaque(ctx!).takeUnretainedValue()`):
  - **on_head:** parse the raw blob — first line `HTTP/1.1 <code> …` → status;
    remaining `Name: Value` lines → lowercased header dict. Build
    `HTTPURLResponse(url:mimeType:statusCode:allHeaderFields:)` and feed it through
    the existing `makeResponse(httpResponse:body:)` path with
    `HTTPBody(streaming: feed)`. Resume `HeadWaiter.head(response)`.
  - **on_chunk:** copy into `Data` (buffer is only valid for the call duration),
    `feed.push(data)`.
  - **on_done:** map the code (below), then: if no head arrived yet →
    `headWaiter.failed(mapped)`; always `feed.complete(error: mapped)` (nil for 0).
    The terminal latch in C guarantees this runs at most once.

### Error mapping

- `0` → success (`feed.complete(nil)`).
- `ERROR_WINHTTP_TIMEOUT` → `URLError(.timedOut)` (keeps existing log/diagnostics
  shapes).
- Everything else → `NSError(domain: "WinHTTP", code: <winhttp code>, userInfo:
  [NSLocalizedDescriptionKey: …])` so the existing `describeError` prints the exact
  code instead of a bare localized description.

### Watchdog + cancellation (mirror the current non-Darwin path exactly)

- `timeout` bounds connect + response head; the body is never cut:
  - Watchdog `Task`: sleep `timeout` → on fire: set `firedFlag`, `th_cancel(req)`,
    `headWaiter.failed(URLError(.timedOut))` (mirrors the existing
    `firedFlag`/cancellation distinction).
  - `withTaskCancellationHandler` `onCancel`: `th_cancel(req)`,
    `headWaiter.failed(CancellationError())`, `feed.cancel()`.
  - After `th_cancel`, `on_done` never fires (contract) — that is why the canceler
    itself fails the head waiter, same as the URLSession path does.
  - **Never call `th_cancel` synchronously from inside a C callback** (shim contract);
    the bridge only cancels from the watchdog/cancel paths.

### Keep-alive

`final class WinHTTPHandle { let request: th_request?; deinit { if let request {
th_cancel(request) } } }` — created in `th_begin`'s wrapper, stored so the body's
lifetime owns it. Give `StreamingBodyFeed` a generic slot for it
(`var keepAliveExtra: AnyObject?`, or a `#if os(Windows)`-typed field — pick whichever
compiles cleanly on Linux too). If the caller drops the response without consuming
it, the feed deinit → handle deinit → `th_cancel` → clean teardown.

## Changes to `HTTP.swift`

Non-Darwin branch of `send(request:timeout:session:)` becomes:

```swift
#else
#if os(Windows)
return try await sendWinHTTP(request: request, timeout: timeout)
#else
return try await sendStreaming(request: request, timeout: timeout, session: session)
#endif
#endif
```

(Exact nesting per taste; `sendWinHTTP` lives in the new file.) Update the file's
header comment block: Windows = async WinHTTP transport (workaround for
swift-corelibs-foundation #5532 upload stalls), Linux = URLSession delegate, Darwin
unchanged.

## Implementation notes (measured deviations from the sketch above)

The sketch was followed except where measurement forced a change:

1. **No `headDelivered` flag.** `HeadWaiter` caches its first outcome, so `on_done`
   calls `headWaiter.failed(mapped)` unconditionally: a no-op when the head already
   arrived (caller owns the response), and the wake-up when the request died before
   the head. One less piece of state to synchronize across WinHTTP threads.
2. **Ownership graph** (the plan's "generic slot" option, typed):
   `StreamingBodyFeed --keepAliveWinHTTP--> WinHTTPHandle --bridge--> WinHTTPBridge`,
   with `WinHTTPBridge.feed` **weak** to break the cycle. The field lives in
   `StreamingBody.swift` under `#if os(Windows)` (invisible on Linux). Dropping an
   unconsumed response: feed deinit → handle deinit → `th_cancel`. The handle also
   retains the bridge so the trampolines' unretained context pointer stays valid.
3. **`feed.cancel()` cancels the wire too.** `StreamingBodyFeed.cancel()` now calls
   `keepAliveWinHTTP?.cancel()` (Windows-only block). Without it, cancelling body
   iteration (user stops an LLM turn) would leave the server generating into a dead
   stream until it finished on its own.
4. **Trampolines are inline closures** at the `th_callbacks(...)` call site so their
   parameter types are inferred from the imported member types exactly. Named
   `@convention(c)` lets needed explicit annotations that did not match this
   toolchain's import. Measured import facts (useful for step 5):
   - `void *ctx` → `UnsafeMutableRawPointer?` in callback members; the `th_begin`
     parameter accepts nil.
   - `th_request *` → `OpaquePointer?` (`th_begin` return).
   - `const char *` → `UnsafePointer<Int8>`, `const unsigned char *` →
     `UnsafePointer<UInt8>`; `int` → `Int32`, `unsigned int` → `UInt32`.
   - `Unmanaged.toOpaque()` returns `UnsafeMutableRawPointer` here, and
     `fromOpaque` takes `UnsafeRawPointer` (`OpaquePointer` does **not** convert
     implicitly — probe-confirmed).
   - Swift 6 language mode is active (`-swift-version 6`): file-scope lets must be
     Sendable; module emission skips function bodies
     (`-experimental-skip-non-inlinable-function-bodies-without-types`) — probe
     type-misuse tricks must live in file-scope initializers to see diagnostics.
5. **IPv6 brackets handled now** (the plan deferred to step 6): `WinHTTPTarget`
   re-adds brackets to any colon-bearing host (`::1` → `[::1]`).
6. **`makeResponse(httpResponse:body:)`** went from `private` to internal so the
   transport file reuses it (the plan's "feed it through the existing path").
7. `th_begin` failure: `th_last_error()` is read on the calling thread (it is
   thread-local) and mapped through the same error mapping.

## Acceptance

- `swift build` green on Windows; existing `OpenAICompatibleClientTests` (fabricated
  transport seam) and all other tests unchanged and green.
- `swift build`/`swift test` green on macOS with the package graph identical to
  before.
- Behavior proven end-to-end by step 5 (in-process server) and step 6 (real splash).

## Verification log (step 3 done)

- `swift build` green — exit 0, no warnings, Swift 6 strict concurrency.
- `swift test`: **85 tests in 10 suites pass** — including `StreamingBodyTests`
  (the feed machinery this step touched) and the stub-transport client tests
  (they inject a `transport:` closure, so the new path does not affect them).
- **End-to-end bridge probe** (throwaway: the `Probe` target driving the real
  `OpenAICompatibleClient` → `HTTP.send` → WinHTTP path against a C stand-in LLM
  endpoint on 127.0.0.1:8099; original `Probe/main.swift` restored afterwards):
  - **256 KB chat-completions POST** (the #5532 regression shape): the stand-in
    server received **262289 of 262289** body bytes; the SSE reply was parsed
    through head-wait → feed → HTTPBody → client SSE parsing; content correct;
    turn completed in 0.3 s.
  - **Direct `HTTP.send` streaming**: three close-delimited SSE beats 400 ms apart
    arrived as **three separate chunks** at +0.41/+0.82/+1.23 s — incremental
    delivery through the bridge (no end-of-response batching).
  - Head parsing verified (status 200, headers lowercased via `makeResponse`).
- macOS graph: untouched by construction — every new code path is
  `#if os(Windows)` and `Package.swift` is unchanged; not verifiable on this host.
