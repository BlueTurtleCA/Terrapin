# Step 6 — End-to-end verification against real splash, then cleanup

**Status:** done (2026-12-06)
**Depends on:** steps 2–5 green
**Files touched:** `Sources/Probe/main.swift` + `Package.swift` (Probe removal at the
end only); additionally `Tests/HelpersTests/WinHTTPTestServer.swift` +
`WinHTTPTransportTests.swift` (redirect/IPv6 carry-overs became permanent tests) and
`.vscode/launch.json` (dropped the two Probe launch configs)

## Why

Unit tests prove the shim; only the real wire proves the fix. The 408 happened on
the network path to splash (a Mac over the LAN), and the previous session learned
the hard way that **loopback probes mislead** — a fast local path absorbs the whole
body into the send buffer without ever blocking, so the stall never triggers.

## 1. Extend the Probe

`Sources/Probe/main.swift` currently hardcodes `127.0.0.1:8099` and one 256 KB body.
Change it to take arguments:

- `argv[1]` = base URL (e.g. `http://<splash-host>:8099`), `argv[2…]` = body sizes
  in bytes (default sweep: `62000 65535 200000 262144`).
- For each size: build the same ~`size`-byte user message, POST via
  `OpenAICompatibleClient.complete(...)`, print size → result/elapsed/error.
- Keep it throwaway (its header comment already says it is removed after the probe
  runs).

## 2. Baseline (optional, if cheap)

Optionally reproduce the stall on the **old** URLSession path first (stash the fix,
run the sweep against splash over the LAN): expect ≤ ~62,000 to pass and ≥ 65,535 to
408 after ~30 s. This confirms the test rig sees the bug before claiming the fix
cures it. Skip if the production 408 evidence is considered sufficient.

## 3. Post-fix sweep

Run the sweep against the real splash server over the network path:

- **All sizes complete** — especially 65,535 and 200,000+, which used to stall.
- Watch Terrapin's stderr diagnostics (from the earlier session's work):
  `LLM request -> POST … body=N bytes` followed by `LLM response head: HTTP 200`
  for every request; no `request_timeout` 408s, no `LLM stream interrupted`.
- Note: splash must be running with a model loaded; the probe's `/v1/chat/completions`
  call is a real inference run.

## 4. Real agent session

Run one multi-turn agent conversation with tool calls until the prompt history grows
past ~64 KB (the exact shape of request 101 that 408'd):

- The turn whose `body=N bytes` first crosses ~65,000 must succeed.
- Tool failures inside the session remain non-fatal (unchanged behavior).

## 5. Behavioral difference checks (carry-overs from the transport swap)

- **Redirects:** verify WinHTTP follows redirects by default (affects `web_fetch` /
  DuckDuckGo). Quick check: fetch a URL that 301s through the new path. If it does
  not follow, add `WINHTTP_OPTION_MAX_REDIRECTS` in `th_begin` (small step-2 addendum)
  to match URLSession.
- **IPv6 literal:** `http://[::1]:port/` through the new path (step 3 open item).
- **Proxy edge:** if a system proxy/PAC is configured, confirm a loopback endpoint
  still connects directly (the shim's NO_PROXY rule) — skip if no proxy is configured.
- **https endpoint:** one manual check against any https server Terrapin talks to
  (Tavily or a remote MCP server) — TLS is WinHTTP/Schannel's job, untested by the
  step-5 suite.

## 6. Cleanup

- Delete `Sources/Probe/` and remove the `Probe` target from `Package.swift`
  (per the target's own comment: "this target is removed after the probe runs").
- Final matrix: `swift build` + `swift test` green on Windows; `swift build` (+
  `swift test` if quick) on macOS.
- **No commits** — leave everything in the working tree; the user commits. Summarize
  the changed/added/deleted files for the user at the end.

## Acceptance

- Sweep passes all sizes over the network path; a real session crosses 64 KB with no
  408.
- Redirect/IPv6/https spot-checks behave like URLSession.
- Probe removed; builds and tests green on both platforms; working tree left uncommitted.

## Verification log (2026-12-06, Windows, Swift 6.4.3+Asserts)

Live target: splash at `http://192.168.12.13:9191` (resident model
`unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_XS`, 280k context, alias `default`).

### Post-fix sweep (section 3) — 4/4 sizes OK over the LAN path

| Requested size | Body bytes sent | Head | Turn elapsed |
| --- | --- | --- | --- |
| 62,000 | 62,147 | HTTP 200 (2.1s) | 18.3s |
| 65,535 | 65,682 | HTTP 200 (2.1s) | 146.5s (inference) |
| 200,000 | 200,147 | HTTP 200 (2.0s) | 52.0s |
| 262,144 | 262,291 | HTTP 200 (2.1s) | 15.7s |

Every request logged the diagnostic pair `LLM request -> POST ... body=N bytes` →
`LLM response head: HTTP 200`. No 408s, no `request_timeout`, no stream
interruptions. The 65,535/200,000/262,144 shapes are exactly the ones the old
URLSession path stalled on forever.

### Real agent session (section 4) — history past 64 KB, no 408

Drove the real `terrapin` CLI over ACP (stdio JSON-RPC: initialize →
session/new → three session/prompt turns):

- Turn 1: ~70 KB prompt → first request body = **81,609 B** (crosses the old
  stall threshold on the first request) → HTTP 200 → reply "OK", 21s.
- Turn 2: tool-call turn → bodies **81,874 B / 82,367 B**; the model issued a
  real `list_directory` tool call (executed via the local fallback) → reply
  "7", 47s.
- Turn 3: follow-up on the grown history → body **82,686 B** → one-sentence
  summary of the listing, 8s.

All four LLM requests: HTTP 200 (~2.1s head), `stopReason=end_turn` on every
turn. Tool failures stayed non-fatal by construction (none occurred).

### Behavioral difference checks (section 5)

- **Redirects:** WinHTTP follows the 301 by default — proven as a permanent
  integration test (server 301s `/start` → `/final`; client surfaces the final
  200 and body; server's recorded request is the redirected one). No
  `WINHTTP_OPTION_MAX_REDIRECTS` addendum needed.
- **IPv6 literal:** proven as a permanent integration test — server bound to
  `[::1]` (new `ipv6` option on the test server); the bracketed literal works
  end to end through target decomposition, the shim's NO_PROXY loopback rule,
  and `WinHttpConnect`. Step-3 open item closed.
- **Proxy edge:** skipped per plan — measured direct access (WinHTTP: "Direct
  access (no proxy server)", WinINET: ProxyEnable=0, no PAC URL).
- **https:** probe against `https://html.duckduckgo.com` (one of Terrapin's
  real https endpoints) → `LLM response head: HTTP 200 (0.3s)` — DNS, TCP,
  TLS (Schannel), and HTTP all work through the WinHTTP transport. (The probe
  then fails parsing as a chat completion — expected against a non-chat
  endpoint.)

### Cleanup (section 6)

- `Sources/Probe/` deleted; `Probe` target removed from `Package.swift`; the
  two Probe launch configs removed from `.vscode/launch.json`.
- Post-removal: `swift build` green (no errors/warnings from this work);
  `swift test` — **252/252** (Tools 47/6, Helpers 120/18, Agent 85/10).
- macOS: not verifiable from this Windows host. All step-5/6 test code is
  `#if os(Windows)`-gated (compiles to nothing elsewhere); the Package.swift
  change is platform-neutral. Run `swift build` + `swift test` on a Mac to
  close the matrix.

## Deviations from the plan

1. **Baseline (section 2) skipped** — user-confirmed: the production 408
   evidence plus the live confirmation of the fix made re-stalling the old
   path unnecessary risk/churn.
2. **Redirect/IPv6 checks became permanent tests** instead of one-off manual
   probes — they exercise the real client stack and guard the behaviors
   forever. Required small test-server additions (redirect behavior fields,
   `ipv6` bind option), hence the extra files touched.
3. **Probe model name** changed from "probe" to "default" — splash rejects
   unknown models with a structured 404. Moot after removal.
4. **`.vscode/launch.json` cleanup** beyond the plan's file list — leaving the
   Probe launch configs would have pointed at a deleted target.
5. Session-driver artifact, NOT a Terrapin issue: a `Capacity / MaxCapacity /
   Length` table appeared in the session log — it was the throwaway PowerShell
   driver leaking `StringBuilder.Clear()`'s return value into its pipeline. A
   verbatim stdout capture confirmed Terrapin's JSON-RPC stream is clean.