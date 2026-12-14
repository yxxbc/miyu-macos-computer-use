import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

// MARK: - App / window discovery

struct AppInfo { var pid: Int32; var name: String; var bundleId: String }
func runningApps() -> [AppInfo] {
    var out: [AppInfo] = []
    for app in NSWorkspace.shared.runningApplications {
        out.append(AppInfo(pid: app.processIdentifier,
                           name: app.localizedName ?? "",
                           bundleId: app.bundleIdentifier ?? ""))
    }
    return out
}
func resolveApp(_ query: String) -> AppInfo? {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    if q.isEmpty { return nil }
    let apps = runningApps()
    func norm(_ s: String) -> String {
        return s.lowercased().components(separatedBy: CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{FEFF}")).joined()
    }
    if let hit = apps.first(where: { $0.bundleId.lowercased() == q }) { return hit }
    if let hit = apps.first(where: { norm($0.name) == q }) { return hit }
    if let hit = apps.first(where: { norm($0.name).contains(q) || q.contains(norm($0.name)) }) { return hit }
    return nil
}
func appName(pid: Int32) -> String {
    if let app = NSRunningApplication(processIdentifier: pid) {
        return app.localizedName ?? app.bundleIdentifier ?? "pid \(pid)"
    }
    return "pid \(pid)"
}
func axAppElement(pid: Int32) -> AXUIElement { AXUIElementCreateApplication(pid) }
func axWindows(pid: Int32) -> [AXUIElement] {
    let app = axAppElement(pid: pid)
    guard let v = axCopy(app, kAXWindowsAttribute), CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
    return v as! [AXUIElement]
}
func cgWindowId(of axWindow: AXUIElement) -> Int64 {
    // kAXWindowNumberAttribute exists on macOS 10.15+ in most apps; fall back to 0.
    guard let v = axCopy(axWindow, "AXWindowNumber"), CFGetTypeID(v) == CFNumberGetTypeID() else { return 0 }
    return Int64((v as! NSNumber).int64Value)
}
func windowTitle(_ w: AXUIElement) -> String {
    return (axStr(w, kAXTitleAttribute)).map { String($0.prefix(120)) } ?? ""
}
func windowBounds(_ w: AXUIElement) -> [Double] { axBounds(w) }

// Resolve a live AXUIElement for a stored RefRecord by re-walking the window
// tree along the saved index path, then verifying role+name fingerprint.
func resolveRef(_ rec: RefRecord) -> AXUIElement? {
    guard let snap = store.snapshots[rec.snapshotId] else { return nil }
    let wins = axWindows(pid: snap.pid)
    var win: AXUIElement?
    if snap.windowId != 0 {
        win = wins.first(where: { cgWindowId(of: $0) == snap.windowId })
    }
    if win == nil { win = wins.first }
    guard let root = win else { return nil }
    if rec.pathKey.isEmpty { return root }
    var cur = root
    for part in rec.pathKey.split(separator: ".") {
        guard let idx = Int(part) else { return nil }
        let kids = axChildren(cur)
        guard idx >= 0 && idx < kids.count else { return nil }
        cur = kids[idx]
    }
    let role = axStr(cur, kAXRoleAttribute) ?? ""
    let name = axStr(cur, kAXTitleAttribute) ?? axStr(cur, kAXDescriptionAttribute) ?? ""
    // Signature check: role must match and (name matches or either side empty).
    if role != rec.role { return nil }
    if !rec.name.isEmpty && !name.isEmpty && name != rec.name { return nil }
    return cur
}
func elementFromRefString(_ ref: String) -> (AXUIElement, RefRecord)? {
    // ref forms: "@s3:e12" (full) or "e12" within the newest snapshot.
    var key = ref
    if !key.hasPrefix("@"), let latest = store.snapshots.values.max(by: { $0.createdAt < $1.createdAt }) {
        key = "@\(latest.id):\(key.hasPrefix("e") ? key : "e" + key)"
    }
    for snap in store.snapshots.values {
        if let rec = snap.refs[key], let el = resolveRef(rec) { return (el, rec) }
    }
    // Also accept a bare numeric index into the newest snapshot.
    if let latest = store.snapshots.values.max(by: { $0.createdAt < $1.createdAt }) {
        let bare = key.split(separator: ":").last.map(String.init) ?? key
        for (rid, rec) in latest.refs where rid == bare || rid.hasSuffix(":" + bare) {
            if let el = resolveRef(rec) { return (el, rec) }
        }
    }
    return nil
}

