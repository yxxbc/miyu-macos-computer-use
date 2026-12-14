import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Command handlers

func cmdStatus(_ req: [String: Any]) -> [String: Any] {
    store.load()
    let perms = permissionState()
    let ax = perms["accessibility"] as? String == "granted"
    let scr = perms["screen_recording"] as? String == "granted"
    var screens: [[String: Any]] = []
    for (i, s) in NSScreen.screens.enumerated() {
        screens.append(["index": i, "frame": [s.frame.origin.x, s.frame.origin.y, s.frame.width, s.frame.height],
                        "scale": s.backingScaleFactor, "main": s == NSScreen.main])
    }
    let front = NSWorkspace.shared.frontmostApplication
    return ok(["platform": "macos", "os": ProcessInfo.processInfo.operatingSystemVersionString,
               "accessibility": perms["accessibility"] ?? "unknown",
               "screen_recording": perms["screen_recording"] ?? "unknown",
               "console_session": perms["console_session"] ?? "unknown",
               "frontmost_app": front?.localizedName ?? "", "frontmost_pid": Int(front?.processIdentifier ?? 0),
               "screens": screens,
               "overlay_on": store.overlayOn, "overlay_alive": overlayIsAlive(),
               "session_label": store.sessionLabel,
               "user_paused": store.userPaused,
               "last_user_input_at": store.lastUserInputAt,
               "user_idle_seconds": store.lastUserInputAt > 0 ? Date().timeIntervalSince1970 - store.lastUserInputAt : -1,
               "capabilities": ["observe_ax", "screenshot_sck", "ax_actions", "post_to_pid_input",
                                "virtual_cursor_overlay", "headed_cursor_restore", "guide_window_drag", "daemon_socket"],
               "daemon": daemonStatus(),
               "self_path": selfExecutablePath(), "self_app": selfAppPath(), "self_name": (selfAppPath() as NSString).lastPathComponent,
               "ready_for_ax": ax, "ready_for_screenshot": ax && scr])
}
