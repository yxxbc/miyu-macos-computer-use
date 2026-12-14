import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Permissions

func selfExecutablePath() -> String {
    if let p = Bundle.main.executablePath, !p.isEmpty { return p }
    return CommandLine.arguments.first ?? "miyu-computer-use"
}
// The .app bundle TCC grants attach to (bare binaries appear in Settings as
// anonymous duplicates and are easy to authorize by mistake).
func selfAppPath() -> String {
    let exe = selfExecutablePath()
    var p = exe
    for _ in 0..<4 {
        if (p as NSString).lastPathComponent == "MacOS" {
            let app = (p as NSString).deletingLastPathComponent
            return (app as NSString).deletingLastPathComponent
        }
        p = (p as NSString).deletingLastPathComponent
    }
    return exe
}
func selfDragTargetURL() -> URL {
    let app = selfAppPath()
    if app.hasSuffix(".app") { return URL(fileURLWithPath: app) }
    return URL(fileURLWithPath: selfExecutablePath())
}
func permissionState() -> [String: Any] {
    let axTrusted = AXIsProcessTrusted()
    let scr = CGPreflightScreenCaptureAccess()
    return ["accessibility": axTrusted ? "granted" : "denied",
            "screen_recording": scr ? "granted" : "denied",
            "input_monitoring": "unknown",
            "console_session": CGDisplayIsActive(CGMainDisplayID()) != 0 ? "active" : "inactive",
            "_scr_preflight": scr,
            "self_path": selfExecutablePath(),
            "self_app": selfAppPath(),
            "self_name": (selfAppPath() as NSString).lastPathComponent]
}
// macOS 13+ deep links: the body must be the Settings extension bundle id
// plus the reveal anchor. A bare anchor ("Privacy_Accessibility") silently
// falls back to General on current systems — use the full form, verified
// against Chromium's mac_util and the Permiso panel list.
func settingsURL(for kind: String) -> String {
    let anchor = kind == "screen_recording" ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
    return "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)"
}
func settingsAnchor(for kind: String) -> String {
    return kind == "screen_recording" ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
}
func openSettingsPane(kind: String) {
    // Cold-start race (macOS 27 verified): System Settings restoring its
    // previous pane swallows the first deep link and lands on General.
    // Warm it first when not running, then send the URL twice with a short
    // gap so the reveal wins after the window exists.
    let running = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.apple.systempreferences" }
    let url = settingsURL(for: kind)
    if !running {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        }
        Thread.sleep(forTimeInterval: 0.9)
    }
    if let u = URL(string: url) {
        NSWorkspace.shared.open(u)
        Thread.sleep(forTimeInterval: 0.35)
        NSWorkspace.shared.open(u)
    }
}
func guidePermissions(kind: String) { openSettingsPane(kind: kind) }

// Fingerprint/password confirmation before the guide window opens. macOS
// does not let any app write TCC grants itself; this is the owner saying
// "yes, show me" with Touch ID (falls back to password). Never grants
// anything by itself and never bypasses the Settings toggle.
func confirmOwnerIntent() -> (ok: Bool, method: String, error: String) {
    let ctx = LAContext()
    ctx.localizedFallbackTitle = "使用密码"
    var err: NSError?
    guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
        return (false, "unavailable", err?.localizedDescription ?? "no biometry/password")
    }
    let sem = DispatchSemaphore(value: 0)
    var okFlag = false
    var errMsg = ""
    ctx.evaluatePolicy(.deviceOwnerAuthentication,
                       localizedReason: "打开 Miyu Computer Use 权限引导（把图标拖进系统设置并勾选）") { success, error in
        okFlag = success
        if let e = error { errMsg = e.localizedDescription }
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 60)
    let method = ctx.biometryType == .touchID ? "touchid" : (ctx.biometryType == .faceID ? "faceid" : "password")
    return (okFlag, method, errMsg)
}

