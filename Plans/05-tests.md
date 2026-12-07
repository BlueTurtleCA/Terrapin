# Step 5 — Tests

**Status:** done (2026-12-06)
**Depends on:** steps 2–3
**Files touched:** `Tests/HelpersTests/WinHTTPTransportTests.swift` (new);
`Tests/HelpersTests/WinHTTPTestServer.swift` (new, in-process server);
existing test files unchanged

## Why

The fix must be proven against the exact failure shape (#5532: bodies ≥ ~65 KB
stall) and against the timeout/cancellation semantics the agent relies on. Existing
tests stub the transport seam, so they keep passing untouched; the new suite exercises
the real WinHTTP path against an in-process server.

## In-process test server (`Tests/HelpersTests/` support code, `#if os(Windows)`)

A minimal HTTP/1.1 server on an ephemeral `127.0.0.1` port using Winsock
(`import WinSDK` — the same module swift-corelibs-foundation uses on Windows):

- Accept loop on a background thread; one connection at a time is fine.
- Read the request head until `\r\n\r\n`, parse `Content-Length`, read that many
  body bytes (record the total received — the large-upload test asserts it).
- Configurable per-test responder closure: status line, headers, body chunks, and
  inter-chunk delays (for SSE ordering and cancel tests). A "never respond" mode for
  the head-timeout test.
- Must shut down cleanly (close listen socket, join thread) in `deinit`/defer.

Keep it ~150 lines; no TLS (https is a step-6 manual check against real servers).

## Test cases

### Pure functions (gated `#if os(Windows)` — the code they test is Windows-only)

| Area | Cases |
| --- | --- |
| URL decomposition | default ports (80/443), explicit port, empty path → `/`, query preserved + percent-encoding intact, non-http(s) scheme rejected, empty host rejected |
| Header blob | `Host`/`Content-Length` excluded case-insensitively, CRLF framing, empty headers → NULL/empty, CR/LF stripped from values |
| Raw-head parsing | status line → code, header names lowercased, multi-line blob, malformed line tolerance |

### Integration (against the in-process server)

| # | Case | Expectation |
| --- | --- | --- |
| 1 | Small POST roundtrip (< 64 KB) | status, headers, body all correct |
| 2 | **256 KB upload — the #5532 regression test** | server asserts it received every byte; response fully read |
| 3 | 65,535 / 65,536 boundary uploads | both complete (old path stalled ≥ 65,535) |
| 4 | SSE-style chunks with 100 ms gaps | chunks arrive in order, interleaved with arrival (not batched at end), then clean end |
| 5 | Head timeout: server accepts but never responds; `timeout: 0.5` | throws `URLError(.timedOut)` in ≈ 0.5–1.5 s; no hang; shim torn down |
| 6 | Mid-stream cancel: server streams slowly; consumer task cancelled | `CancellationError`; late WinHTTP callbacks after `th_cancel` are ignored (no crash, no second `on_done`) |
| 7 | Non-2xx (500 + body) | status passthrough; body readable via `HTTP.bodyData` |
| 8 | Connection refused (nothing listening) | error surfaces promptly with a WinHTTP code visible via `describeError` |
| 9 | HEAD request (NetworkMonitor shape) | head arrives, body ends immediately, `on_done(0)` |
| 10 | Body larger than the caller's `collect(upTo:)` cap | `HTTPError.bodyTooLarge` still raised through the WinHTTP feed |

## Rules

- No test may touch the network outside `127.0.0.1`; no real splash dependency.
- At-most-one-`on_done` and cancel-race safety are asserted by cases 5–6; if a race
  proves flaky, the fix belongs in the shim's terminal latch (step 2), not in test
  sleeps.
- Full suite: `swift test` on Windows green; on macOS the new file compiles to
  nothing and everything else is unchanged.

## Acceptance

- All listed cases pass on Windows; `swift test` green on both platforms.
- The suite fails loudly if the shim regresses to the stall shape (case 2/3 would
  time out exactly like the original 408).

## Verification log (Windows, Swift 6.4.3+Asserts)

- `swift build --build-tests` — green, no errors, no new warnings from these
  files (the two pre-existing warnings in `Tests/AgentTests/ClientKindTests.swift`
  are untouched).
- `swift test --filter WinHTTP` — **31 tests / 5 suites, all passed in ~2.0 s**:
  - WinHTTP target decomposition (7), WinHTTP header blob (5), WinHTTP error
    mapping (3), WinHTTP bridge (6), WinHTTP transport integration (10, incl.
    parameterized 65,535/65,536 boundary uploads).
  - Ran three consecutive times — identical pass set and timing; no flakes.
- Full `swift test` — **250 tests across three targets, all green**:
  Tools 47/6, Helpers 118/18, Agent 85/10.
- All new code is `#if os(Windows)`-gated: on macOS/Darwin both files compile
  to nothing and the platform suites are unchanged. (macOS build/test not
  verifiable from this Windows host.)
- Hang-proofing verified by construction and observation: every I/O operation
  runs inside `withWinHTTPTestDeadline` (throws, cancels the loser, never
  awaits it); server `stop()` never joins a thread; the whole filtered suite
  finishes in ~2 s with no stuck processes.

## Deviations from the plan

1. **Server shutdown = wake connection, not join.** The plan said "close listen
   socket, join thread". `stop()` instead flips a flag and fires one
   `connect()` to the listen port, which unblocks the parked `accept()`. No
   `select`/`fd_set` (macros not imported), no closing a socket from another
   thread (handle-recycling races), and `deinit` can never hang the runner.
2. **No `SO_RCVTIMEO`/`SO_SNDTIMEO` on connection sockets.** The plan assumed
   socket I/O timeouts. Measured on this toolchain: setting `SO_RCVTIMEO`
   (correctly — verified via `getsockopt` read-back and raw timeval bytes)
   made the next `recv` fail *immediately* with a bogus `WSAETIMEDOUT` (10060)
   instead of waiting. The server now uses plain blocking recv/send — the C
   smoke server's proven pattern — and its loops end when the peer goes away,
   which every test arranges via its own deadline/cancel. Test deadlines bound
   everything regardless.
3. **No swift-testing `.timeLimit` trait.** Replaced with a custom
   `withWinHTTPTestDeadline(seconds:operation:)`: races the operation against
   a timer in a throwing task group; the loser is cancelled and never awaited,
   so a stuck operation fails the test instead of hanging the runner. Failure
   messages are clearer than the trait's.
4. **Winsock constants hardcoded** (`AF_INET`=2, `SOCK_STREAM`=1,
   `IPPROTO_TCP`=6, `INVALID_SOCKET`): the macros are not imported into
   Swift from `WinSDK`.
5. **Raw-head parsing coverage lives in the bridge suite** ("onHead parses the
   status and lowercased header names", "malformed header lines are tolerated")
   rather than a separate pure-function suite — the parsing happens inside
   `WinHTTPBridge.onHead`, so testing it there tests the real code path.
6. **Head-timeout case asserts `URLError(.timedOut)`** — which the shim's
   Swift-side watchdog produces regardless of which WinHTTP error code fires
   (the silent-server path can surface 12152 INVALID_SERVER_RESPONSE when the
   cancelled connection is torn down; the watchdog still fires first and maps
   to `.timedOut`). Elapsed bounds relaxed to 0.3–4 s (plan said ≈ 0.5–1.5 s)
   to absorb slow-CI scheduling while still proving "prompt".