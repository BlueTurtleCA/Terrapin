# Step 1 — Wire the WinHTTP C target into the package

**Status:** done (2026-12-05) — buildable as soon as step 2's `.c` lands
**Depends on:** nothing, but only *builds* together with step 2 (a C target needs at least one source file)
**Files touched:** `Package.swift`

## Why

The fix for the periodic Windows 408 (swift-corelibs-foundation #5532 — uploads whose
headers+body exceed one ~64 KB socket send-buffer fill stall forever) is a WinHTTP
transport behind the existing `HTTP.send` choke point. The C shim's contract header
already exists at `Sources/CTerrapinWinHTTP/include/terrapin_winhttp.h`; the package
manifest must declare the target so SwiftPM compiles it and exposes it to Swift.

The target is Windows-only: macOS builds keep `URLSession.bytes(for:)`, Linux keeps the
existing URLSession delegate path (corelibs-foundation on Linux is libcurl-based and is
not affected by the bug).

## Changes to `Package.swift`

Two host-conditional values at the top of the manifest, then a concatenation at the
end of the `targets:` array. (Note: `#if` is **not** allowed inside a collection
literal — "expected expression in container literal" — so the Windows-only target
cannot be inlined next to `Helpers`; it lives in a conditional array instead.)

1. Conditional dependency + target declarations (before `let package`):

```swift
#if os(Windows)
let helpersDependencies: [Target.Dependency] = ["Stores", "CTerrapinWinHTTP"]
// Swift does not allow `#if` inside a collection literal, so the Windows-only
// target is declared here and concatenated onto the `targets:` array below.
let winhttpTargets: [Target] = [
    .target(
        name: "CTerrapinWinHTTP",
        linkerSettings: [
            .linkedLibrary("winhttp")
        ]
    )
]
#else
let helpersDependencies: [Target.Dependency] = ["Stores"]
let winhttpTargets: [Target] = []
#endif
```

(`[Target.Dependency]` — not `[String]` — is required: `.target(dependencies:)`
rejects a plain string array; string literals only work in literal position.)

2. `Helpers` uses the shared list:

```swift
.target(
    name: "Helpers",
    dependencies: helpersDependencies
),
```

3. Close the `targets:` array with the concatenation:

```swift
    ] + winhttpTargets // CTerrapinWinHTTP on Windows builds (declared above).
)
```

Declaration order in the manifest is irrelevant to SwiftPM (dependencies resolve by
name), so appending at the end is fine.

## Notes

- `#if os(Windows)` in the manifest keys off the host building the package; since
  Terrapin is built natively on each platform, host == target platform. macOS and
  Linux package graphs stay byte-identical to today.
- The default public header path (`Sources/CTerrapinWinHTTP/include`) already matches
  the existing header location — no `cSettings` needed. The Swift module name will be
  `CTerrapinWinHTTP` (imported in step 3).
- `winhttp.lib` ships with the Windows SDK that the MSVC toolchain uses; no vendored
  binaries.
- **Coupling warning:** SwiftPM errors on a target with no sources. Land step 1 and
  step 2 together; do not attempt a build in between.
- The `Probe` executable target stays in the manifest until step 6 (it is the
  verification tool for this fix).

## Acceptance

- On Windows (after step 2 lands): `swift build` resolves and compiles
  `CTerrapinWinHTTP`, and `Helpers` can `import CTerrapinWinHTTP`.
- On macOS/Linux: `swift build` and `swift test` behave exactly as before; no new
  targets appear in the graph.

## Verification log (step 1 done; awaiting step 2)

- `swift package describe` resolves the full graph on Windows: `CTerrapinWinHTTP`
  present as a library target, `Helpers` depends on it.
- `swift build` fails exactly where the coupling predicts: the C target produces no
  `CTerrapinWinHTTP.objlib` (no sources yet). Everything else — all Swift targets,
  including `Helpers` — compiles, and the link line already carries `-lwinhttp`,
  confirming the linker settings.
- The `#else` branch keeps the macOS/Linux graph identical (`winhttpTargets = []`,
  `Helpers` depends on `Stores` only).
- Repo stays unbuildable on Windows **by design** until step 2 adds
  `terrapin_winhttp.c`.