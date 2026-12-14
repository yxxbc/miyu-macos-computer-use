# Overlay prototype — result (macOS 27.2.1, 2026-12-14)

## Verdict: ✅ VISIBLE

A standalone, immediately-ordered-front NSPanel at `.statusBar` (level 25)
**does render** the virtual cursor arrow, the status pill, the wave and the
「主人好」typewriter bubble, and is captured by ScreenCaptureKit when the
*capturing* process has Screen Recording TCC. The panel parameters copied
from the package are not the problem.

Verification screenshots (captured by the already-authorized package daemon
via `computer_use screenshot`, because the fresh prototype identity has no
Screen Recording grant yet — see "Capture caveat"):

- `screenshots/verify-full-say.png` — full display during `say` phase:
  top-left pill 「原型 · say「主人好」· 原型验证中 · level=statusBar」visible
  above the Firefox title bar; center bubble 「主…」+ white arrow at screen
  centre (captured ~1s into the typewriter, hence first character).
- `screenshots/crop-center-say.png` — centre crop: dark rounded bubble with
  「主」+ white arrow cursor below-left of it.
- `screenshots/verify-full-hold.png` / `screenshots/crop-center-hold.png` —
  hold phase: pill 「原型 · hold停留 · …」+ white arrow (blue edge low-contrast
  on light background in the crop; arrow shape clearly present).
- `screenshots/verify-full-say-annotated.png`, `verify-full-hold-annotated.png`
  — same frames with red boxes around pill / bubble.
- Logs: `logs/run-statusBar.log`, `logs/run-daemonshot2.log`,
  `logs/run-say.log`, `logs/run-say2.log` — each phase logs
  `panelVisible=true winNum=… frame=(0,0,1470,956) level=25 alpha=1.0`,
  glide ends at centre `(735,478)`, self-exits after `OVERLAY_HOLD`.

Animation executed as specified: glide (0–1.2s, (120,120)→centre) →
wave (1.2–2.8s) → say「主人好」typewriter (2.8–10s window, 6s duration) →
hold → auto-exit. No process left running (`ps` clean after each run).

## Capture caveat (why verify via daemon, not self-capture)

- Prototype's own SCScreenshotManager capture: `SCStreamErrorDomain Code=-3801
  用户拒绝了…TCC` — new bundle id `io.github.miyu-agent.overlay-prototype`
  has no Screen Recording grant. Expected; same would apply to any re-sign.
- Shell `screencapture -x`: `could not create image from display` (exit 1) —
  children of Miyu.app inherit its *denied/pending* responsibility on macOS 27
  (a "Miyu.app wants to record" prompt was on screen). Not a panel bug.
- Daemon screenshot (`SCContentFilter(display:excludingWindows:[])`, the
  package's own `captureDisplayImage`): succeeds and **includes** the
  prototype panel. So: panel is in the capture stream, `sharingType=.readOnly`
  (CGWindowSharingState=1 in window-list dump), level 25, on-screen.

Note the package's window-specific screenshot path
(`SCContentFilter(desktopIndependentWindow:)`) captures only that window —
by design it will never show the overlay. Display capture with
`excludingWindows: []` does include it. If product screenshots must never
show the cursor, exclude the overlay window ids there; if they must show it,
use display capture (already the fallback when window_id==0).

## What differs from the package implementation

Same panel recipe (`.borderless+.nonactivatingPanel`, `ignoresMouseEvents`,
`isOpaque=false/background=.clear`, `level=.statusBar`,
`collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]`,
view sized to screen frame — package comment at OverlayPanel notes the
zero-sized view bug was already fixed there). Prototype changes that matter:

1. **Lifecycle / runloop — the likely root cause.** Package daemon:
   panels are created hidden (`ensureStarted`: "do NOT order front here"),
   shown only via `showLayer()` after `DispatchQueue.main.sync/async` hops
   from worker threads, animated by *nested* `RunLoop.main.run(before:)`
   pumping inside `glide/sayBubble/flourish/clickFeedback` (called on request
   threads), and auto-hidden after 2.5s idle. Any missed hop, semaphore
   timeout (2s/4s), or the auto-hide timer firing between show and draw
   leaves the layer invisible with no error. Prototype: dedicated process,
   `orderFrontRegardless()` immediately at startup, `NSApp.run()` from the
   start, animation driven by `NSScreen.displayLink` (+ 0.5s safety Timer)
   on the main runloop — zero nested pumping, zero cross-thread AppKit.
   → Fix direction for package: keep all panel/show/draw work on main,
   drive animation from DisplayLink/Timer, request threads only signal+wait.
2. **Layer-backed view.** Prototype sets `view.wantsLayer = true`.
   Package `OverlayView` does not. Harmless here (buffered backing still
   composites), but layer-backing is the modern compositing path and matches
   community guidance; not proven necessary by this test.
3. **Explicit `sharingType = .readOnly`.** Stated for clarity; package relies
   on the default (also readOnly). Window dump confirms state 1 either way.
   → Not the bug. No `showsScreenCapture`/`isExcludedFromCapture` needed
   (that API does not exist for NSWindow on this SDK; capture inclusion is
   controlled by `sharingType` + the capturer's filter).
4. **Level A/B not needed.** `.statusBar` (25) worked and captured fine;
   `.screenSaver` env option exists in prototype but was not required.
   → Level is not the bug.
5. **Self-exit / timing.** Prototype exits by itself (`OVERLAY_HOLD`),
   which made automated verification reliable. Package daemon intentionally
   stays alive; its 2.5s auto-hide makes screenshot verification racy —
   a screenshot taken >2.5s after the last action legitimately shows no
   cursor. Timing, not rendering, may explain "never seen" reports if
   verification used `screenshot` after the glide finished.

## Reproduce

```bash
cd macos-computer-use/research/overlay-prototype
./build.sh                      # swiftc + codesign (Apple Development identity)
OVERLAY_HOLD=18 OVERLAY_LOG=$PWD/logs/run.log ./OverlayProto.app/Contents/MacOS/OverlayProto &
# within ~4s, capture display with an authorized process, e.g.
# computer_use {op:"screenshot"}  (package daemon) — or grant Screen
# Recording to OverlayProto.app in System Settings and use ./run-test.sh
```

Env: `OVERLAY_LEVEL=statusBar|screenSaver`, `OVERLAY_HOLD=<seconds>`,
`OVERLAY_LOG=<path>`, `OVERLAY_SHOT_DIR=<path>` (self-capture; needs TCC grant).

Files: `main.swift`, `build.sh`, `Info.plist` (bundle
`io.github.miyu-agent.overlay-prototype`, `LSUIElement`),
`run-test.sh`, `screenshots/`, `logs/`. Nothing outside this directory was
modified; the running package daemon (pid 73876) was not touched.
