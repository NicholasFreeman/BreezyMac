---
name: popover-observation-leak-fix
description: "Why BreezyMac's popover tears down its host on close and keeps the hidden tick off @Published state; the accepted macOS 26 Observation accrual"
metadata:
  node_type: memory
  type: project
  originSessionId: 2a113f8b-b106-4b65-a864-5de2d36ebfdc
  modified: 2026-12-12T00:37:31.142Z
---

Fixed in v0.6.5 (commits e18b32d + f8c2815, tag v0.6.5). The "UI slows down after
~72 h of uptime" report was an unbounded Swift **Observation-registrar leak**, not
a classic memory/thread/fd leak.

Root cause: the status-bar popover's `NSHostingController` was built once and
retained for the app's whole life, so the SwiftUI chart view stayed subscribed to
`AppState` even while hidden. In any engaging mode the 2 s control tick runs 24/7
and mutated `@Published` state every tick (thermalState unconditionally;
telemetry.* via the hidden temps read), re-evaluating the retained chart graph and
leaking ~1 registrar/sec (≈253k live registrars, ~200 MB, over ~70 h). The
ever-growing registrar made each update O(n) → the progressive slowdown.

Diagnostic signature worth remembering: a live `heap <pid>` count of
`Observation._ManagedCriticalState<...ObservationRegistrar...>` ≈ uptime in
seconds (one per `Chart`/`Canvas` per 2 s refresh). `sample` showed the main
thread drowning in `AnyKeyPath.hash` / `ObservationRegistrar.Context.registerTracking`.

Two load-bearing invariants now — do NOT regress:
- **Popover host is built lazily on show and set to nil in `popoverDidClose`**
  (StatusBarController) — nothing may observe `AppState` while the popover is hidden.
- **The hidden control tick must not touch `@Published AppState`** — control temps
  live in `FanController.controlSnapshot`; `telemetry`/`thermalState` are published
  only when the UI is visible / on a real change.

ACCEPTED residual (won't-fix; macOS 26 framework behavior): while the popover is
actually open, SwiftUI still accrues ~1 registrar/sec on each re-render — Canvas
and Swift Charts alike. It is bounded to active viewing and fully reclaimed on
close (host teardown; verified ~130 → ~0). Do not chase it. Popover charts use a
plain `Canvas` (not Swift Charts) to keep open-popover CPU ~0% and avoid the
self-sizing layout loop (related to [[breezymac-phase-and-open-questions]]).

**REVISIT on macOS 27+ (not yet characterized).** Everything above — the leak,
the fixes, and the accepted residual — was measured only on macOS 26, the sole
supported target as of v0.6.5. macOS 27 has shipped; its SwiftUI/Observation
internals may change this behavior either way: the per-render registrar churn may
be gone (making the open-popover residual a non-issue and the Canvas rewrite less
necessary), or it may take a new shape that the teardown/off-@Published fixes no
longer fully cover. Trigger to act: a user files a GitHub issue mentioning
macOS 27, or the maintainer moves to it. Then re-run the diagnostics on 27 —
`heap <pid>` registrar count vs uptime, and `sample <pid>` for the hot path —
with the popover both open and closed, and re-confirm that closing still reclaims
to ~0, before assuming this remains fixed.
