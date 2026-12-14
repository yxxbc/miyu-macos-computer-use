# Community research: non-focus-stealing, click-through virtual cursor overlays on macOS

Date of research: 2026-12-14 · Target OS of this machine: macOS 27
Scope (read-only research + this file; no other files changed):
`vercel-labs/agent-desktop`, `trycua/cua` (CuaDriver), and public Swift
`NSPanel` click-through overlay implementations. Compared against our current
implementation in `macos-computer-use/native/main.swift` (`OverlayPanel` /
`OverlayView` / `OverlayDaemon`, lines ~717–1185 at time of writing).

---

## 1. vercel-labs/agent-desktop — decoupled renderer child + Unix socket

Sources:
- `crates/macos/src/system/cursor_overlay/cursor_overlay_bridge.m`
  https://github.com/vercel-labs/agent-desktop/blob/main/crates/macos/src/system/cursor_overlay/cursor_overlay_bridge.m
- `crates/macos/src/system/cursor_overlay/cursor_overlay_chrome_bridge.m`
  (defines `ADWindow`, `ADPump`, `ADFreezeLayer`, levels)
  https://github.com/vercel-labs/agent-desktop/blob/main/crates/macos/src/system/cursor_overlay/cursor_overlay_chrome_bridge.m
- `crates/macos/src/system/cursor_overlay/child.rs` (renderer loop, socket)
  https://github.com/vercel-labs/agent-desktop/blob/main/crates/macos/src/system/cursor_overlay/child.rs
- `crates/macos/src/system/cursor_overlay/spawn.rs` (spawn + peer/frame-ack liveness)
  https://github.com/vercel-labs/agent-desktop/blob/main/crates/macos/src/system/cursor_overlay/spawn.rs
- `crates/macos/src/system/cursor_overlay/cursor_overlay_display_bridge.m`
  https://github.com/vercel-labs/agent-desktop/blob/main/crates/macos/src/system/cursor_overlay/cursor_overlay_display_bridge.m
- Lifecycle fix PR #789 (renderer must be verified peer-PID + frame-ack before reporting `rendered: true`):
  https://github.com/vercel-labs/agent-desktop/pull/789
- Socket-before-sleep fix (draw on arrival, `poll()` on listener):
  https://github.com/vercel-labs/agent-desktop/commit/893a4140d35261c5f8e3a6aa646d1558bb4f386f
- Hide-keeps-landing fix (#715):
  https://github.com/vercel-labs/agent-desktop/commit/e8934a5e95e1d212c74ead95cd3e4701c04eca31

### Architecture
- The main agent-desktop process contains **no overlay windows**. It spawns a
  **separate renderer child** (same executable, gated by env markers
  `AGENT_DESKTOP_CURSOR_OVERLAY_CHILD=<protocol>` +
  `AGENT_DESKTOP_CURSOR_OVERLAY_SOCKET=<path>`, new process group, stdin =
  first control JSON). The parent then polls the session Unix socket: verifies
  the peer PID (`peer.rs`) and sends a `Show` control expecting a 1-byte
  frame acknowledgement before it may report success (PR #789). This is the
  "did it actually draw?" proof our implementation lacks.
- Child loop (`child.rs::run`): non-blocking `UnixListener::accept`.
  On `WouldBlock` it calls `bridge::idle()` (ObjC pump, see §4) and
  `poll()`s the listener for up to 8 ms, so a control is drawn in the frame
  it arrives instead of after a fixed sleep. After `CURSOR_IDLE_REST_MS`
  quiet it fades out (`bridge::rest()`) but **remembers the landing point**
  (fixed in #715: only a failed drag forgets the landing).
- The initial control is read from **stdin** before the socket is bound;
  session liveness is re-checked every 1 s; socket is `0600`.

### Windows: many *small* windows, not fullscreen
`ADWindow(frame)` (chrome bridge) — used for cursor (240×240 pt stage),
label bubble (sized to pill + 8 pt margin), ripple (108×108), highlight,
caret, trail. Key parameters verbatim:

```objc
static const NSWindowLevel ADEffectLevel = NSPopUpMenuWindowLevel + 1;
NSWindow *ADWindow(NSRect frame) {
    window = [[NSWindow alloc] initWithContentRect:frame
                                   styleMask:NSWindowStyleMaskBorderless
                                     backing:NSBackingStoreBuffered defer:NO];
    window.opaque = NO;
    window.backgroundColor = NSColor.clearColor;
    window.hasShadow = NO;
    window.ignoresMouseEvents = YES;
    window.releasedWhenClosed = NO;
    window.hidesOnDeactivate = NO;
    window.level = NSPopUpMenuWindowLevel + 2;   // cursor/bubble
    window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary;
    view = [[NSView alloc] initWithFrame:NSMakeRect(0,0,frame.width,frame.height)];
    view.wantsLayer = YES;
    window.contentView = view;
    ADFreezeLayer(view.layer);   // actions: transform/opacity/position/bounds/hidden = NSNull
}
```
Ripple/highlight/caret/trail windows override `level = ADEffectLevel`
(`NSPopUpMenuWindowLevel + 1`). Cursor window is *moved* with
`setFrameOrigin:` per frame (`mainHeight - y - tipY`), i.e. the window
itself glides; only a tiny stage is composited. No `sharingType` is set
(default `NSWindowSharingReadOnly`), so its own captures include the cursor
by design; exclusion is a capture-side concern (§5).

### Rendering / animation drive
- Layer-backed views + `CAShapeLayer`s. `ADFreezeLayer` disables implicit
  layer animations (`layer.actions = {transform/opacity/position/bounds/hidden: NSNull}`),
  so programmatic changes are instant; effects that should animate use
  explicit `CAKeyframeAnimation`/`CABasicAnimation` (ripple, highlight
  pop/fade, bubble fade/pop, trail fade) — these are driven by the
  WindowServer/CA clock, **not** by a runloop pump.
- Movement frames are pre-computed by core (Rust) into an array of
  `{x, y, ripple}`; the bridge iterates them: `ADMoveCursor` →
  `ADPump(app)` → `sleep(frameSeconds)`. `ADPump` is:
  ```objc
  void ADPump(NSApplication *app) {
      [app updateWindows];
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.0005]];
  }
  ```
  i.e. a 0.5 ms runloop spin *on the thread that owns the windows* (the
  child renderer process's main thread), plus `updateWindows`, then sleep.
  `agent_desktop_cursor_overlay_run` also calls
  `[app setActivationPolicy:NSApplicationActivationPolicyAccessory]` and
  `[app finishLaunching]` before creating windows.
- Coordinates: input CG top-left; conversion uses
  `CGDisplayBounds(CGMainDisplayID()).size.height` (main display height),
  **not** `NSScreen.main.frame.height`. `ADScreenAt` (display bridge) maps a
  CG point to the containing `NSScreen` by converting each screen frame to
  top-left space against the main display bounds. Refresh rate is read per
  screen from `CGDisplayCopyDisplayMode` and clamped 60–120 Hz for frame
  pacing; `accessibilityDisplayShouldReduceMotion` disables highlight cue.

## 2. trycua/cua — CuaDriver overlay (`platform-macos/src/cursor/overlay.rs`)

Sources:
- https://github.com/trycua/cua/blob/main/libs/cua-driver/rust/crates/platform-macos/src/cursor/overlay.rs
- Capture side: `libs/cua-driver/rust/crates/platform-macos/src/capture.rs`,
  `screenshot_display_bytes_excluding_overlay`:
  https://github.com/trycua/cua/blob/main/libs/cua-driver/rust/crates/platform-macos/src/capture.rs
- Issue: driver captures include its own overlay (macOS: explicit
  `NSWindowSharingReadOnly` + `screencapture -x`):
  https://github.com/trycua/cua/issues/4194
- Issue: overlay only on main display (secondary-display bug) — context for
  per-display surfaces below:
  https://github.com/trycua/cua/issues/5336
- Docs: in-process host cannot draw (no AppKit host) → prefer `CuaDriver.app`
  daemon via LaunchServices:
  https://github.com/trycua/cua/blob/main/docs/content/docs/cua-driver/guides/use-the-sdk.mdx

### Architecture
- MCP/tokio server on a **background thread**; AppKit on the **OS main
  thread**. `register_tools_with_cursor(...)` only installs state/channel;
  the host `main()` must then call
  `platform_macos::cursor::overlay::run_on_main_thread()` on the main
  thread ("For programs that don't restructure `main` … the overlay is skipped").
- `run_on_main_thread()` (main thread): if no graphic session
  (`has_graphic_access()` false — SSH/LaunchDaemon/CI), it **parks headlessly**
  instead of touching AppKit, because `+[NSApplication sharedApplication]`
  aborts (SIGABRT in `_RegisterApplication`) with no WindowServer access.
  Otherwise `run_appkit`:
  ```rust
  assert MainThreadMarker::new()  // compile-time main-thread proof
  app = NSApplication.sharedApplication
  app.setActivationPolicy(2)      // NSApplicationActivationPolicyProhibited: no Dock/menu, never active
  app.finishLaunching()           // needed for NSApp.run()
  surfaces = rebuild_surfaces(active_layout)  // one NSWindow per display
  spawn render_loop thread (background)
  install_activation_repin_observer()
  app.run()                       // blocks forever
  ```
- Channel: tools → `send_command(OverlayCommand)` → global
  `SyncSender<OverlayMsg>`; background render loop drains the receiver.
  Idle fast-path: blocking `recv_timeout(250ms)` (80 ms when hover-polling),
  **no 60 fps wakeup, no pixmap alloc** when nothing animates.

### Windows: one fullscreen surface per display, normal level + pinning
`create_surface` (all on main queue `on_appkit`/`dispatch_sync_f`):

```rust
win = NSWindow.alloc.initWithContentRect: screen_frame styleMask:0 /*borderless*/ backing:2 defer:false
setOpaque:false; setBackgroundColor:clearColor; setHasShadow:false
setIgnoresMouseEvents:true
setSharingType:1        // NSWindowSharingReadOnly — EXPLICIT, see §5
setLevel:0              // NSNormalWindowLevel on purpose (see below)
setCollectionBehavior: (1 | 1<<8 | 1<<4 | 1<<6)
   // CanJoinAllSpaces | Stationary(1<<4) | IgnoresCycle(1<<6) | FullScreenAuxiliary(1<<8)
setReleasedWhenClosed:false; setHidesOnDeactivate:false
contentView.wantsLayer = true; tile = CALayer; addSublayer:tile
```
Key design decision, opposite to "statusBar = always on top": the overlay
lives at **normal level** so it appears in `CGWindowList layer=0` (agent
`list_windows` sees it) and is z-ordered **directly above its target window**
via `orderWindow:NSWindowAbove relativeTo:<target wid>` ("pin above"),
repaired on `NSWorkspaceDidActivateApplicationNotification` and periodically
(~1 s defensive repin). Rationale in code comments: a statusBar-level cursor
would paint over *unrelated* foreground apps; a normal-level pinned cursor
never does, and a background action on another Space hides instead of
painting over the user's current Space (PR #3886). Unpinned standalone moves
use plain `orderFrontRegardless`.

### Rendering / animation drive
- Background render thread at ~60 fps (16 ms frame budget, sleep remainder)
  **only while pixels can change**: renders animation state (spring/glide/
  pulse/badge) into a per-display `tiny_skia::Pixmap` (premultiplied RGBA,
  per-display backing scale), converts to `CGImage`
  (`kCGImageAlphaPremultipliedLast | ByteOrder32Big`), then
  `dispatch_async(main_queue)` → `CATransaction` (actions disabled) →
  `tileLayer.setContentsScale` + `setFrame:` + `setContents:`. All AppKit
  mutations happen on the main queue; pixel work never touches AppKit.
- Display layout is re-polled every 250 ms; surfaces are rebuilt off-screen
  first, then swapped (failed rebuild keeps old surfaces). This is the fix
  class for issue #5336 (per-display surfaces, not main-display-only).
- Surfaces start **ordered out**; a show is a request-id + settle protocol
  (`assembleShow`/`settle_show`) so a stale callback cannot settle a newer
  show. Arrival is signalled back to the waiting tool call via a per-key
  oneshot (8 s timeout) — the action waits for its cursor by *signal*,
  not by pumping the caller's runloop.

## 3. Public Swift `NSPanel` click-through overlays (pattern consensus)

Canonical `NSPanel` parameters recur across independent projects
(DictationHUD, NeonPointer, NotchBay/Dynamic Island guide,
screen-timer, OmniWM drag ghost):

```swift
final class OverlayPanel: NSPanel {
    override init(...) {
        super.init(contentRect: screen.frame,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = .statusBar            // DictationHUD, NotchBay; others .popUpMenu / screenSaver+1
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
```
Sources:
- DictationHUDPanel (Telegram Dictator): 
  https://github.com/TelegramMessenger/Dictator/blob/main/Sources/AgentHarnessApp/Dictation/DictationHUD.swift
- NeonPointer (`OverlayPanel: NSPanel`, CAShapeLayer drawing):
  https://github.com/Tanishi-z/NeonPointer (article/code discussed at
  https://qiita.com/tanishi-z/items/62a1de75bf3b959c685a)
- Dynamic Island guide (level/ignoresMouse/collectionBehavior trio):
  https://notchbay.com/blog/how-to-build-a-dynamic-island-for-mac
- screen-timer (click-through corner overlay, `LSUIElement`):
  https://github.com/aakashns/screen-timer
- Drag-ghost variant at `screenSaver+1`:
  https://github.com/OmniNull/OmniWM/blob/main/Sources/OmniWM/UI/WorkspaceBar/WorkspaceBarDragGhost.swift

Consensus: `.borderless + .nonactivatingPanel`, `canBecomeKey/Main == false`
(often missing in simpler posts — without it a panel can still become key on
click if `ignoresMouseEvents` is ever relaxed), `isFloatingPanel`,
`hidesOnDeactivate = false`, `isReleasedWhenClosed = false`,
`collectionBehavior` including `.canJoinAllSpaces + .fullScreenAuxiliary +
.stationary + .ignoresCycle`, app policy `.accessory` (or `.prohibited` in
CuaDriver). Level varies by intent: `.statusBar`/popUpMenu+ for
always-visible HUDs; CuaDriver deliberately uses normal+pin (§2).

## 4. Main-thread / runloop requirements (the part that breaks silently)

1. **AppKit objects are main-thread-only.** Both projects hard-enforce it:
   CuaDriver `MainThreadMarker::new()` panics off-main; vercel creates all
   windows in the renderer's main thread and pumps *its* runloop. Creating
   `NSPanel`/`NSView` or calling `orderFrontRegardless`/`setFrame:` from a
   worker thread is undefined (crashes in `_buildLayerTree` /
   `_RegisterApplication` are the usual symptoms).
2. **Something must run the main runloop.** Options seen in the wild:
   - `NSApp.run()` forever (CuaDriver `run_appkit`; our daemon does this in
     `runDaemonServer`);
   - manual pump on the owning thread: `[NSRunLoop runUntilDate: 0.5ms]`
     + `[app updateWindows]` between frames (vercel `ADPump`), used inside
     a blocking render call on the main thread;
   - `DispatchQueue.main.async/sync` bounce from worker threads for every
     AppKit mutation (CuaDriver `on_appkit` via `dispatch_sync_f` on
     `_dispatch_main_q` from Rust).
   Animations themselves do **not** need any of this if they are CA
   animations (`CABasic/CAKeyframeAnimation` on layers): the render server
   drives them. They need the runloop only to *start/commit* them and for
   `drawRect`-based (non-layer) views to repaint.
3. **`RunLoop.main.run(mode:before:)` from a non-main thread / or re-entrantly
   from main while `NSApp.run()` is active is not a valid pump.** It spins
   the *calling* thread's view of the main runloop object, can deadlock
   against `NSApp.run()`'s nested event handling, and does not guarantee
   the layer tree commits before the next `needsDisplay`. Both upstreams
   avoid it: vercel pumps its *own* current runloop on its main thread;
   CuaDriver never pumps — it dispatches to the main queue and waits on a
   signal/semaphore.
4. **No WindowServer session → don't touch AppKit.** CuaDriver checks
   `has_graphic_access()` before `sharedApplication` and parks; touching
   AppKit headless aborts the process. (Our daemon is LaunchServices-
   launched in a GUI session, so this is a guard, not the active bug.)
5. **`finishLaunching` before window creation** (both upstreams call it when
   not using `NSApp.run()` framing). With `NSApp.run()` it happens implicitly.

## 5. Screenshot / ScreenCaptureKit exclusion — what actually works

- **There is no public API to make a window un-capturable.** Apple DTS
  (Developer Forums thread 792152, macOS 15.4+): *"At this time there are no
  public APIs for preventing screen capture."*
  https://developer.apple.com/forums/thread/792152
- **`NSWindow.sharingType = .none` (`NSWindowSharingNone`) is legacy.**
  Apple docs: *"A legacy constant that macOS no longer uses… Don't use this
  value to hide or omit content from being captured."*
  https://developer.apple.com/documentation/appkit/nswindow/sharingtype-swift.enum/none
  Empirically it is still honoured by *some* paths (legacy `CGWindowList`,
  `screencapture`, some third-party recorders — hence screenpipe/Dodaios/
  Electron `setContentProtection` still set it, see
  https://github.com/screenpipe/screenpipe/issues/2147 and
  https://github.com/electron/electron/blob/main/patches/chromium/feat_filter_out_non-shareable_windows_in_the_current_application_in.patch),
  but **ScreenCaptureKit captures it anyway** on current macOS, and a
  window-capture (`SCContentFilter(desktopIndependentWindow:)`) composites
  whatever is visually on top regardless of sharing flags.
- **The reliable mechanism is on the capture side:** the capturer excludes
  the overlay's window IDs:
  `SCContentFilter(display:excludingWindows:)` /
  `init(display:excludingApplications:excludingWindows:)`:
  https://developer.apple.com/documentation/screencapturekit/sccontentfilter/init(display:excludingwindows:)
  CuaDriver does exactly this: `screenshot_display_bytes_excluding_overlay`
  looks up `overlay_window_id()` and builds an SCK display filter excluding
  it; the `screencapture -x` fallback explicitly *reports* that it could not
  exclude the overlay (issue #4194 — with `sharingType=ReadOnly` the overlay
  is otherwise baked into recordings, by design, for browser-session cursors).
- Consequence for us: our agent's own screenshots must exclude our overlay
  window numbers in `SCContentFilter(display:excludingWindows:)` (we
  currently pass `excludingWindows: []` — see §7). Third-party tools
  (OBS, meeting recorders) will include the cursor unless they honour
  `sharingType=.none` or exclude us; setting `.none` is still worth doing as
  a best-effort for those tools, but it must not be relied on for SCK.
  Note CuaDriver sets `ReadOnly` *explicitly* precisely so its own
  recordings include the cursor — the opposite goal from ours.

## 6. Why an overlay can "not draw" / draw in the wrong place — checklist

| Symptom | Likely cause (seen upstream) |
|---|---|
| Nothing visible at all | Panels created but never ordered front; or created off-main and silently dead; or `NSApp.run()` never reached (main blocked in `accept()`); or app has no GUI session and AppKit aborted. |
| Visible live, missing in recording | `sharingType=.readOnly` (default) + capturer excluding nothing — that's *included*; missing means capturer used `.none` honouring path, or window-capture of another app. Opposite case (cursor baked into agent screenshots) = capturer didn't exclude (§5). |
| Cursor hugs screen edge / wrong display | Per-display surfaces missing (main-only window, issue #5336) or CG→AppKit conversion using main screen height for a point on a secondary screen, or forgetting screen-frame origin offset. |
| Cursor under target window | Normal-level window not pinned above target; or `statusBar` level reset when another app/fullscreen Space becomes active without repin. |
| Animation frozen, static frame only | `drawRect` view with no runloop pump / no `needsDisplay` loop; or implicit CA animations fighting manual `setFrame:` (vercel freezes layer actions for this reason). |
| Clicks land on overlay / focus stolen | `ignoresMouseEvents` not set, or panel became key (missing `canBecomeKey=false`), or activation policy `.regular` + `makeKeyAndOrderFront`. |
| Crash `_buildLayerTree` / `_RegisterApplication` | AppKit touched off main thread, or `orderFront` racing layer-tree update from a request thread. |

## 7. Comparison with our current implementation

Our `OverlayPanel` (main.swift ~853–872) already matches the Swift consensus
on: `[.borderless, .nonactivatingPanel]`, `isFloatingPanel`, `isOpaque=false`,
`backgroundColor=.clear`, `hasShadow=false`, `ignoresMouseEvents=true`,
`level=.statusBar`, `collectionBehavior=[.canJoinAllSpaces,
.fullScreenAuxiliary, .stationary, .ignoresCycle]`, `hidesOnDeactivate=false`,
`becomesKeyOnlyIfNeeded=true`, view sized to panel frame (previously zero —
already fixed), panels ordered out by default and shown only during activity,
daemon main thread runs `NSApp.run()` with accept loop off-main (correct
shape, same as CuaDriver). Differences that matter:

### Most likely wrong — #1: manual runloop pumping from request threads, and `drawRect` animation with no CA driver
`clickFeedback` (1011), `sayBubble` (1022), `flourish` (1038) mutate
`view.clickAt/sayText/gesture` and call `RunLoop.main.run(...)` **on the
caller's thread** (daemon request threads), while `glide` (982) correctly
hops to main but then *also* pumps `RunLoop.main.run` inside the main-queue
block — i.e. re-entrant pumping inside `NSApp.run()`. Our view is a plain
`NSView.draw(_:)` (no layer, no `CAShapeLayer`, no CA animations), so every
frame depends on this pump + `needsDisplay` actually causing a commit before
the next iteration. Upstreams never do this: vercel moves a *window* and
pumps its own runloop on its owning main thread with `updateWindows`;
CuaDriver dispatches `setContents` to the main queue and waits on a signal.
This is the prime suspect for "panel ordered front but nothing/one stale
frame drawn, intermittent".
Also in the same class: `showCursorTarget` sets
`overlay.view?.highlight` directly from the request thread (line ~1828,
outside the semaphore block only the main-queue part is safe — the glide
afterwards re-enters), and `cmdSessionStart` touches `overlay.view?.agentLabel`
/ `statusText` from the request thread after `main.sync`. And
`noteUserInput` does `store.load()/save()` from the global-monitor callback
thread concurrently with request handling (data race on `Store`, separate
from drawing but same "wrong thread" family).

### Most likely wrong — #2: coordinates are global-AppKit but views are per-screen-local, multi-display broken
We create **one panel per `NSScreen`** but keep **one shared `OverlayView`
state** (`view = panels.first?.view`) and compute positions with
`appKitPoint(fromCG:)` = `(x, mainH - y)` — global AppKit coords fed into a
view whose local origin is its own panel's bottom-left. This is only correct
when the target is on the **first/main screen at origin (0,0)**; on any
secondary screen (or with a non-(0,0) main origin) the cursor draws offset
or off-panel entirely — exactly CuaDriver issue #5336's symptom, and
`cgTopLeftToAppKit(_:screen:)` (874, unused correctly) shows the per-screen
conversion was started but not wired. vercel avoids the whole class by
using one small movable window + main-height conversion; CuaDriver avoids it
with per-display surfaces + display-local tiles. We have neither.
For a single-display machine this bug is latent, which fits
"works on the dev machine, not on the user's".

### Most likely wrong — #3: screenshots don't exclude the overlay (and no `sharingType` decision)
`captureDisplayImage` passes `excludingWindows: []`
(`SCContentFilter(display:excludingWindows:)`), and `captureWindowImage`
captures a single window which composites overlays on top anyway. Panels
never set `sharingType` (SDK default = readOnly), so the agent's own
desktop/window captures bake our cursor/pill into the PNG the model reads —
upstream issue #4194 verbatim. Even after fixing the filter, window captures
of *other* apps will composite the overlay; the only robust mitigations are
(a) exclude our window IDs in our own SCK captures and (b) hide the layer
during capture (order out → capture → restore), plus optionally set
`sharingType=.none` best-effort for third-party tools (not reliable for SCK,
§5). Related smaller gaps: no `canBecomeKey/canBecomeMain=false` overrides
(masked today by `ignoresMouseEvents`), level `.statusBar` chosen without a
repin story (fine for a HUD, but it will paint over unrelated fullscreen apps
— if that's unwanted, CuaDriver's normal+pin is the reference), and no
liveness proof like vercel's peer-PID + frame-ack (we report `overlay_alive`
from pid existence only).

## 8. Copy-pasteable correct shapes (upstream-verified)

**(a) vercel `ADWindow` + pump (small movable window, own main thread)** — §1.
Key lines: `level = NSPopUpMenuWindowLevel + 2`, `ignoresMouseEvents=YES`,
`collectionBehavior = CanJoinAllSpaces|FullScreenAuxiliary`,
`view.wantsLayer=YES`, `ADFreezeLayer`, `ADPump = updateWindows +
runUntilDate:0.5ms`, `finishLaunching` before first window.

**(b) CuaDriver per-display surface (Swift equivalent of `create_surface`)**:
```swift
let win = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                   backing: .buffered, defer: false)
win.isOpaque = false; win.backgroundColor = .clear; win.hasShadow = false
win.ignoresMouseEvents = true
win.level = .init(0)                       // normal; pin above target instead
win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
win.isReleasedWhenClosed = false; win.hidesOnDeactivate = false
win.contentView?.wantsLayer = true         // tile CALayer per display
// orderWindow(.above, relativeTo: targetWindowNumber) on main queue; repin on app activation
```
Main-thread scaffolding: `setActivationPolicy(.prohibited or .accessory)` →
`finishLaunching()` → create surfaces on main → spawn render thread →
`NSApp.run()`; workers only `DispatchQueue.main.async/sync` (or
`dispatch_sync_f(_dispatch_main_q)`) AppKit calls and wait on signals.

**(c) Swift HUD panel** — DictationHUDPanel in §3 (add
`canBecomeKey/Main=false` + `isExcludedFromWindowsMenu=true`).

**(d) Screenshot exclusion (ours to add)**:
```swift
let mine = panels.map { SCWindow(id: CGWindowID($0.windowNumber)) } // resolve via SCShareableContent by windowID
let filter = SCContentFilter(display: disp, excludingWindows: mine)
```
plus hide-layer-around-capture for window captures (§5).

**(e) Animation without runloop pumping**: layer-backed view +
`CAShapeLayer` + explicit `CAAnimation`s for pulse/ripple/fade; move the
*cursor layer/window* per frame from the main thread and commit with
`CATransaction.flush()` (vercel caret does exactly this). For glide-wait
semantics, signal completion from the animation delegate / arrival callback
(CuaDriver oneshot pattern) instead of pumping `RunLoop.main.run` on the
request thread.

---

### Bottom line for our fix order
1. Make **all** overlay mutations main-thread-only via `main.async` +
   semaphore/signal (remove request-thread `RunLoop.main.run` pumps and
   direct `view?.…` writes); consider layer+CA animations so frames don't
   depend on `drawRect` pumps at all.
2. Fix per-screen coordinate conversion (display-local points per panel,
   screen-frame origin subtracted) or adopt vercel's single movable window.
3. Exclude overlay window IDs from our SCK display captures (+ hide during
   window captures); decide `sharingType=.none` explicitly (best-effort only).
