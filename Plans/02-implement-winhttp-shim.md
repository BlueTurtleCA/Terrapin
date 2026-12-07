# Step 2 — Implement the WinHTTP shim (`terrapin_winhttp.c`)

**Status:** done (2026-12-05) — shim implemented, stress-verified (9-scenario smoke
suite, release + debug, 12/12 runs clean); `swift build` green
**Depends on:** step 1 (target declared in the manifest)
**Files touched:** `Sources/CTerrapinWinHTTP/terrapin_winhttp.c` (new);
`Sources/CTerrapinWinHTTP/include/terrapin_winhttp.h` (only if a contract detail below
forces an adjustment — update the header and this doc if so)

## Why

The header at `include/terrapin_winhttp.h` is the complete contract (designed in the
408-investigation session): an asynchronous WinHTTP transport whose callbacks deliver
the response head and body chunks, immune to the libdispatch write-readiness bug that
stalls Foundation uploads over ~64 KB on Windows. This step implements it.

## Contract recap (from the header — do not change semantics)

- `th_begin(method, scheme, host, port, url_path, headers_blob, body, body_len,
  head_timeout_ms, callbacks, ctx) -> th_request *`. `url_path` is the percent-encoded
  path+query starting with `/`. The blob must NOT carry `Host`/`Content-Length`
  (WinHTTP generates them). The body is copied internally. Returns NULL on failure;
  `th_last_error()` (per-thread) carries the reason.
- Callbacks (`on_head`, `on_chunk`, `on_done`) fire on WinHTTP worker threads. They
  must not block and must not call back into the shim synchronously.
- `on_done` fires at most once, never after `th_cancel`.
- `th_cancel` is idempotent, callable from any thread, a no-op once terminal, and
  never invokes `on_done`.
- Records are never freed (WinHTTP callbacks can arrive after handle close; the record
  outlives the handle so late callbacks are safe to ignore).

## Design

### Record

```c
typedef struct th_request {
    LONG state;                 /* 0=live, 1=terminal (Interlocked) */
    SRWLOCK lock;               /* guards handle fields + state transitions */
    HINTERNET hSession, hConnect, hRequest;
    th_callbacks callbacks;
    void *ctx;
    unsigned char *bodyCopy;    /* freed only on teardown-after-copy failures */
    unsigned int bodyLen;
    unsigned char readBuf[65536];
    DWORD bytesRead;            /* written by WinHTTP on READ_COMPLETE */
} th_request;
```

- `state` is transitioned with `InterlockedCompareExchange`/`InterlockedExchange` so
  `th_cancel` racing a callback decides the outcome exactly once. The SRWLOCK guards
  the handle fields (close-once) and the read-context fields.
- A global counter (Interlocked) caps live requests; over the cap →
  `TH_ERR_TOO_MANY_LIVE`.
- `th_last_error` is thread-local (`__declspec(thread)` int under MSVC), set by
  `th_begin` right before returning NULL.

### `th_begin` flow

1. Validate: non-null method/scheme/host; scheme ∈ {http, https}; port 1–65535;
   `body_len > 0` ⇒ `body != NULL`. Failure → set TLS error, return NULL.
2. Live-count check → `TH_ERR_TOO_MANY_LIVE`.
3. Allocate + zero the record (never freed).
4. `WinHttpOpen`:
   - Loopback hosts (`localhost`, `127.*`, `::1`) → `WINHTTP_ACCESS_TYPE_NO_PROXY`,
     so a system PAC/proxy can never hijack local AI servers.
   - Everything else → the system default proxy configuration (matches URLSession
     behavior). **Verify the exact access-type constant/argument against
     `winhttp.h` during implementation.**
5. `WinHttpConnect` (port already defaulted by the caller; IPv6 literal handling is a
   step-6 verification item — re-add brackets here if WinHTTP rejects bare `::1`).
6. `WinHttpOpenRequest`: method, `url_path` (NULL → `/`), and
   `SECURITY_FLAG_SECURE` for https, 0 otherwise. HTTP/1.1 is all WinHTTP speaks —
   fine for splash/llama.cpp SSE.
7. `WinHttpSetTimeouts(hRequest, head_timeout_ms, head_timeout_ms, head_timeout_ms,
   INFINITE)` — resolve/connect/send bounded; **receive stays INFINITE forever** so
   body reads are never cut (the head wait is bounded end-to-end by the Swift-side
   watchdog calling `th_cancel`, which satisfies the contract's head bound).
8. `WinHttpSetStatusCallback(hRequest, on_winhttp_callback, <flags>, record)` —
   register only: SEND_COMPLETE, HEADERS_AVAILABLE, READ_COMPLETE, REQUEST_ERROR,
   CLOSED (exact flag names per `winhttp.h`).
9. Copy the body (`malloc`/`memcpy`) — WinHTTP may re-read it for auth/redirect
   retries and reads after `th_begin` returns in async mode.
10. `WinHttpSendRequest(hRequest, headers_blob, <len>, bodyCopy, bodyLen,
    bodyLen, (DWORD_PTR)record)` — the `dwContext` carries the record into every
    callback (no global registry needed). `FALSE` return → teardown, TLS error =
    `GetLastError()` (a WinHTTP `ERROR_WINHTTP_*` code), return NULL.

### Callback dispatch (`on_winhttp_callback`)

State machine keyed on the record's `state` + the notification:

- **Terminal / unknown state** → ignore and return.
- **SEND_COMPLETE** → no-op (headers wait continues).
- **HEADERS_AVAILABLE**:
  1. Under lock: confirm still live.
  2. `WinHttpQueryHeaders` for the status
     (`WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER`) and the raw header blob
     (`WINHTTP_QUERY_RAW_HEADERS_CRLF`); copy both into shim-owned storage
     (WinHTTP's buffer is valid only for the duration of the call).
  3. Release lock, then invoke `on_head(ctx, status, rawHeaders)`.
  4. Issue the first async `WinHttpReadData(hRequest, readBuf, sizeof readBuf,
     &bytesRead, ...)`. Issuing a read from inside a status callback is the standard
     async pattern — verify against SDK docs during implementation.
- **READ_COMPLETE**: read `bytesRead` (WinHTTP wrote it on completion):
  - `> 0` → `on_chunk(ctx, readBuf, bytesRead)` outside the lock, then issue the
    next read.
  - `== 0` → end of body: teardown, `on_done(ctx, 0)` outside the lock.
- **REQUEST_ERROR**: the status buffer is a `WINHTTP_ASYNC_RESULT`
  (`dwError`, `dwResult`). Map: a failed read whose `dwError` is
  `ERROR_HANDLE_EOF` → clean end (`on_done(ctx, 0)`); anything else → teardown +
  `on_done(ctx, dwError)`. **EOF detection (0-byte READ_COMPLETE vs ERROR_HANDLE_EOF
  via REQUEST_ERROR) is behavior-verified in step 5/6; the terminal-state latch
  guarantees at most one `on_done` either way.**
- **CLOSED** → ignore (teardown already ran or cancel owns it).

Teardown (idempotent, lock-guarded): mark terminal, close request/connect/session
handles. Closing with async operations in flight is safe — late callbacks find the
record terminal and return.

### Cancellation (`th_cancel`)

Take the lock; if terminal → return. Mark terminal, close handles, free the body
copy, release lock. Never invoke `on_done`, never wait on WinHTTP threads. Because
user callbacks are always invoked with the lock released, a (contract-forbidden)
`th_cancel` from inside a callback cannot deadlock on the record lock — but the
Swift bridge (step 3) must still never call `th_cancel` synchronously from a
callback; it flips flags / schedules instead.

## Open items to verify during implementation (behavior, not design)

1. Exact proxy access-type constant for "system default" in `winhttp.h`.
2. `READ_COMPLETE` bytes-read delivery (the `lpdwNumberOfBytesRead` pointer contract)
   and EOF signaling (see above).
3. Re-entrancy rules for issuing `WinHttpReadData` from a status callback.
4. Whether `WinHttpSendRequest`'s header-length parameter wants 0/NUL-terminated or
   an explicit length for the blob.

### Answers (measured on this machine, SDK 10.0.26100.0)

1. `WINHTTP_ACCESS_TYPE_DEFAULT_PROXY` for non-loopback hosts; loopback
   (`localhost`, `127.*`, `::1`) → `WINHTTP_ACCESS_TYPE_NO_PROXY` so a system PAC can
   never hijack local AI servers.
2. The pointer contract is a trap: in async mode MSDN says `lpdwNumberOfBytesRead`
   **must be NULL** ("passing a pointer can cause a memory fault") and measurement
   confirms WinHTTP never writes it. The byte count arrives as
   `dwStatusInfoLength` on `READ_COMPLETE` (0 = end of body), and
   `lpStatusInfo` points at the *same buffer* passed to `WinHttpReadData` — so the
   chunk data is already in `readBuf`, no copy needed. EOF is signalled either by
   `DATA_AVAILABLE(0)` / `READ_COMPLETE(0)` or by `REQUEST_ERROR` with
   `ERROR_HANDLE_EOF` (any operation, not just reads); the terminal latch dedupes.
3. Re-entrancy is real and load-bearing: `WinHttpReceiveResponse` called from the
   `SENDREQUEST_COMPLETE` callback dispatches `HEADERS_AVAILABLE` **synchronously on
   the same thread, inside the call** (probe-confirmed). Issuing reads/probes from a
   status callback is the standard async pattern and works — but it means the
   record lock must never be held across any WinHTTP call or user callback
   (see deviations below).
4. `dwHeadersLength` counts **characters**, not bytes — passing a byte count with a
   NUL-free blob failed with error 87. Use `-1` (NUL-terminated) and ensure the
   blob is NUL-terminated.

## Implementation deviations (measured, not optional)

The design above is the plan as written; two pieces were forced to change by
measured WinHTTP behavior. The contract header (`terrapin_winhttp.h`) is unchanged —
these are internal protocol changes only.

### 1. Span-based termination (replaces "lock held across WinHTTP calls")

The planned teardown ("take the lock; close handles under it") **deadlocked**: probe-
confirmed, `WinHttpReceiveResponse` dispatches `HEADERS_AVAILABLE` inline on the
calling thread while it is still on the stack, so a callback on the same thread tries
to take a lock its own frame already holds — and any WinHTTP call made under the lock
can re-enter the callback. The shipped protocol:

- The record lock is **never held across a WinHTTP call or a user callback** — it
  only guards short state transitions.
- A reentrant `busy` span counter + `spanOwner` thread id guards handle *use* and
  callback delivery: entry into any WinHTTP call site (or callback delivery) enters a
  span; handles are closed only when `busy == 0`.
- `th_cancel` latches terminal, then **drains** `busy` (skipping the drain when
  called from the span-owner thread, which by definition is inside a span); the last
  span exit closes the handles when `busy == 0 && terminal`
  (`th_close_and_release`).
- The cancel ack (`REQUEST_ERROR` / `ERROR_WINHTTP_OPERATION_CANCELLED`) is handled
  **before** the span gate, because it must be processed on an already-terminal
  record — it frees the deferred body copy there.
- Consequence (documented in the .c): if a cancel ack never arrives, the body copy
  stays allocated — a bounded one-shot leak, acceptable per the contract's
  "records are never freed" philosophy.

### 2. Availability-driven read loop (replaces blind fixed-size reads)

Measured: a blind `WinHttpReadData(readBuf, 65536, NULL)` **batches the whole body
until end-of-response** — a close-delimited SSE trickle and a chunked trickle both
arrived as a single `READ_COMPLETE` at stream end. That would stall live LLM token
streams until generation finished: unacceptable.

The shipped loop reads exactly what was advertised:

```
HEADERS_AVAILABLE → WinHttpQueryDataAvailable (async probe; first probe deferred
                     until ReceiveResponse has unwound — see answer 3 above)
  → DATA_AVAILABLE(n)   (n bytes buffered; probe completes when data arrives)
  → WinHttpReadData(readBuf, min(n, 64 KB), NULL)
  → READ_COMPLETE(m)    (deliver on_chunk, then probe again — self-sustaining)
  → DATA_AVAILABLE(0) / READ_COMPLETE(0) / ERROR_HANDLE_EOF → end
```

Measured result: chunked and close-delimited trickles deliver **per arrival**
(case 9: 3 chunks 1.5 s apart, each delivered within ~ms of arrival). An
`opState` (IDLE/QUERY/READ) guard makes the loop robust to overlapping
notifications; `DATA_AVAILABLE` arriving while a read is in flight is a no-op
(the in-flight completion re-probes).

### 3. Minor

- Registered callback flags: `SENDREQUEST_COMPLETE | HEADERS_AVAILABLE |
  DATA_AVAILABLE | READ_COMPLETE | REQUEST_ERROR`. The planned `CLOSED` flag is not
  registered (it was ignored anyway; teardown is owned by cancel/natural end).
- `WinHttpOpen` passes a NULL agent string; `WinHttpSetTimeouts` uses
  `(head, head, head, INFINITE)` as planned.
- Live cap 256 → `TH_ERR_TOO_MANY_LIVE`; TLS error via `__declspec(thread)`.
- `TH_LOG` probes remain in the shipped code (inert unless `-DTH_DEBUG`).

## Acceptance

- Compiles clean under the MSVC toolchain via SwiftPM on Windows (no warnings worth
  fixing; C89/C99-safe constructs only).
- Behavior proven by the step-5 integration suite — headline cases: 256 KB upload
  completes (the #5532 regression), head timeout via cancel, mid-stream cancel with
  late callbacks ignored, at-most-one `on_done` under every path.

## Verification log (step 2 done)

Built with the Swift toolchain clang (6.4.3+Asserts) against SDK 10.0.26100.0;
a throwaway C smoke driver (`winhttp-smoke\smoke.c`, outside the repo) links the
real `terrapin_winhttp.c` against a winsock mini-server and exercises the public
contract directly.

- `swift build` green with the new `.c` in the tree (exit 0, no warnings).
- **Smoke suite: 9 scenarios, 8 release runs + 4 debug (`-DTH_DEBUG`) runs, all
  clean after two harness fixes** (single-threaded accept loop starved case 9;
  head-recv swallowed body bytes, intermittently hanging case 3 — both test-side).
  Headline results:
  1. small GET — head + body delivered, `on_done(0)`.
  2. header echo — raw headers arrive verbatim through `on_head`.
  3. **256 KB upload — the #5532 regression shape — completes end-to-end**, server
     echo matches byte-for-byte; body copy freed on natural close.
  4. close-delimited "SSE" — 3×8 B delivered incrementally (post-availability-loop).
  5. chunked transfer-encoding — deframed by WinHTTP, 18 B body correct.
  6. slow head (800 ms) — arrives intact within the bound.
  7. **cancel mid-flight** — `on_done` never fires; deferred body copy is released
     by the `ERROR_WINHTTP_OPERATION_CANCELLED` ack; late callbacks ignored.
  8. connection refused — `on_done(12029)` (`ERROR_WINHTTP_CANNOT_CONNECT`).
  9. **trickle stream (3 chunks, 1.5 s apart) — per-arrival delivery confirmed**:
     each `DATA_AVAILABLE→READ_COMPLETE` pair lands within milliseconds of the
     server's write; stream end is `DATA_AVAILABLE(0)` → `on_done(0)`.
- `on_done` at-most-once and never-after-cancel held under every path (terminal
  latch + span drain).
- Key measured behaviors are recorded under "Answers" and "Implementation
  deviations" above; they are load-bearing for step 3's bridge design.