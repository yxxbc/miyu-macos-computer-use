// miyu-computer-use: macOS Computer Use helper for Miyu agents.
//
// One-shot CLI: reads a JSON request on stdin, prints one JSON envelope on
// stdout. Long-lived work (the cursor overlay + user-takeover watch) runs as a
// detached daemon spawned by `ensure-overlay`. State (refs, snapshots) lives
// in a JSON file under MIYU_STATE_DIR so separate invocations share it.
//
// Design (after vercel-labs/agent-desktop + trycua/cua):
//  - Observation: accessibility tree with snapshot-scoped refs @s<N>:e<M>;
//    interactive-only compact tree by default, drill into a root ref.
//  - Actions: background-first ladder. AX semantic actions (press, set value,
//    expand/check...) never move the real cursor or steal focus. Pointer
//    clicks fall back to CGEvent posted to the target pid; only explicit
//    `headed` delivery touches the real cursor, and it restores position.
//  - Delivery is reported honestly: delivered_verified / delivered_unverified
//    / not_delivered, plus an effect estimate after a short re-read.
//  - The overlay is a non-activating, mouse-transparent NSPanel layer: a
//    virtual cursor, a target highlight frame and a status pill. It never
//    takes keyboard focus; Esc anywhere pauses the agent (takeover).
//  - Permission guide window: `permissions guide` fingerprint-confirms
//    (LocalAuth), then shows a window whose draggable icon the owner can
//    drop into System Settings; status polls live until both grants land.
import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

// MARK: - main

func main() {
    let args = CommandLine.arguments
    if args.count > 1 && args[1] == "overlay-daemon" {
        ensureStateDir()
        store.load()
        let daemon = OverlayDaemon()
        daemon.label = store.sessionLabel.isEmpty ? "agent" : store.sessionLabel
        daemon.start()
        return
    }
    if args.count > 1 && args[1] == "guide-window" {
        let kind = args.count > 2 ? args[2] : "accessibility"
        ensureStateDir()
        store.load()
        NSApplication.shared.setActivationPolicy(.regular)
        let ctl = GuideController(selfPath: selfExecutablePath(), kind: kind)
        withExtendedLifetime(ctl) { ctl.run() }
        return
    }
    if args.count > 1 && args[1] == "serve" {
        // Launched by LaunchServices (open -n -g ... --args serve): this
        // process is its own responsible process, so TCC grants attach to
        // MiyuComputerUse.app itself. Serve until killed.
        runDaemonServer()
    }
    ensureStateDir()
    // One-shot client: prefer the long-lived daemon (it owns the grants).
    // NSApplication is initialized LAZILY — only when the daemon path
    // fails and we fall back to in-process dispatch. AppKit startup costs
    // ~100ms per call and aborts outright without a GUI session, so the
    // hot path must not touch it.
    let req = readStdinJSON()
    let op = optString(req, "op") ?? "status"
    if ensureDaemonViaLaunchServices() {
        let resp = daemonRequest(req)
        if resp["ok"] as? Bool != nil {
            printEnvelope(resp)
            exit(resp["ok"] as? Bool == true ? 0 : 1)
        }
        store.note("daemon request failed, falling back: \(resp)")
    }
    // Fallback only (dev runs outside the bundle / daemon unavailable):
    // now, and only now, pay for AppKit.
    NSApplication.shared.setActivationPolicy(.accessory)
    let result = dispatch(op, req)
    store.save()
    printEnvelope(result)
    exit(result["ok"] as? Bool == true ? 0 : 1)
}
main()
