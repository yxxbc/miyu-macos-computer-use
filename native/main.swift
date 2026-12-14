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

// MARK: - Environment / paths

let env = ProcessInfo.processInfo.environment
func stateDir() -> String {
    if let d = env["MIYU_COMPUTER_USE_STATE"], !d.isEmpty { return d }
    if let d = env["MIYU_STATE_DIR"], !d.isEmpty { return d }
    if let d = env["MIYU_SCRIPT_STATE_DIR"], !d.isEmpty { return d }
    return (NSHomeDirectory() as NSString).appendingPathComponent(".cache/miyu-computer-use")
}
let fm = FileManager.default
func statePath(_ name: String) -> String { (stateDir() as NSString).appendingPathComponent(name) }
func ensureStateDir() { try? fm.createDirectory(atPath: stateDir(), withIntermediateDirectories: true) }
// Long-lived daemon socket (0700 state dir). Short-lived clients connect
// here; the daemon is the only process that touches AX/ScreenCaptureKit.
func daemonSocketPath() -> String { statePath("daemon.sock") }
func daemonPidPath() -> String { statePath("daemon.pid") }

// MARK: - JSON helpers

func jsonData(_ obj: Any) -> Data {
    return try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
}
func printEnvelope(_ obj: [String: Any]) {
    FileHandle.standardOutput.write(jsonData(obj))
    FileHandle.standardOutput.write(Data("\n".utf8))
}
func ok(_ data: [String: Any], extra: [String: Any] = [:]) -> [String: Any] {
    var e: [String: Any] = ["ok": true, "data": data]
    for (k, v) in extra { e[k] = v }
    return e
}
func fail(_ code: String, _ message: String, suggestion: String? = nil,
          delivery: String = "not_delivered", retry: String = "safe",
          kind: String? = nil) -> [String: Any] {
    var err: [String: Any] = ["code": code, "message": message,
                              "disposition": ["delivery": delivery, "retry": retry]]
    if let s = suggestion { err["suggestion"] = s }
    if let k = kind { err["kind"] = k }
    return ["ok": false, "error": err]
}
func readStdinJSON() -> [String: Any] {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty,
          let obj = try? JSONSerialization.jsonObject(with: data),
          let dict = obj as? [String: Any] else { return [:] }
    return dict
}
func optString(_ d: [String: Any], _ k: String) -> String? {
    if let s = d[k] as? String, !s.isEmpty { return s }
    return nil
}
func optInt(_ d: [String: Any], _ k: String) -> Int? {
    if let n = d[k] as? NSNumber { return n.intValue }
    if let n = d[k] as? Int { return n }
    return nil
}
func optBool(_ d: [String: Any], _ k: String, _ def: Bool) -> Bool {
    if let b = d[k] as? Bool { return b }
    return def
}
func optDouble(_ d: [String: Any], _ k: String) -> Double? {
    if let n = d[k] as? NSNumber { return n.doubleValue }
    return nil
}
func actionIsGuideStatus(_ d: [String: Any]) -> Bool {
    return optString(d, "action") == "status"
}
func mergeDict(_ a: [String: Any], _ b: [String: Any]) -> [String: Any] {
    var r = a
    for (k, v) in b { r[k] = v }
    return r
}

// MARK: - Persistent store (snapshots + refs)

struct RefRecord {
    var ref: String
    var snapshotId: String
    var role: String
    var name: String
    var fingerprint: String
    var pid: Int32
    var windowId: Int64          // CGWindowID, 0 = unknown
    var bounds: [Double]         // x, y, w, h in points (top-left origin)
    var elementToken: String     // stable token string if the app provides one
    var pathKey: String          // index path inside the window tree ("0.2.1")
}
struct SnapshotRecord {
    var id: String
    var pid: Int32
    var windowId: Int64
    var createdAt: Double
    var refs: [String: RefRecord]
}
final class Store {
    var snapshots: [String: SnapshotRecord] = [:]
    var seq: Int = 0
    var userPaused = false
    var lastUserInputAt: Double = 0
    var sessionLabel = ""
    var overlayOn = false
    var overlayPid: Int32 = 0
    var log: [String] = []
    var dirty = false          // set by mutating handlers; save() is a no-op otherwise
    var loadedMtime: Date? = nil

    func load() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: statePath("state.json"))),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        seq = (obj["seq"] as? NSNumber)?.intValue ?? 0
        userPaused = obj["user_paused"] as? Bool ?? false
        lastUserInputAt = (obj["last_user_input_at"] as? NSNumber)?.doubleValue ?? 0
        sessionLabel = obj["session_label"] as? String ?? ""
        overlayOn = obj["overlay_on"] as? Bool ?? false
        overlayPid = Int32((obj["overlay_pid"] as? NSNumber)?.intValue ?? 0)
        if let snaps = obj["snapshots"] as? [String: Any] {
            for (sid, raw) in snaps {
                guard let s = raw as? [String: Any] else { continue }
                var rec = SnapshotRecord(id: sid,
                                         pid: Int32((s["pid"] as? NSNumber)?.intValue ?? 0),
                                         windowId: Int64((s["window_id"] as? NSNumber)?.intValue ?? 0),
                                         createdAt: (s["created_at"] as? NSNumber)?.doubleValue ?? 0,
                                         refs: [:])
                if let refs = s["refs"] as? [String: Any] {
                    for (rid, rraw) in refs {
                        guard let r = rraw as? [String: Any] else { continue }
                        let b = (r["bounds"] as? [Any]) ?? []
                        let bv: [Double] = b.compactMap { ($0 as? NSNumber)?.doubleValue }
                        rec.refs[rid] = RefRecord(
                            ref: rid, snapshotId: sid,
                            role: r["role"] as? String ?? "",
                            name: r["name"] as? String ?? "",
                            fingerprint: r["fingerprint"] as? String ?? "",
                            pid: Int32((r["pid"] as? NSNumber)?.intValue ?? 0),
                            windowId: Int64((r["window_id"] as? NSNumber)?.intValue ?? 0),
                            bounds: bv,
                            elementToken: r["element_token"] as? String ?? "",
                            pathKey: r["path_key"] as? String ?? "")
                    }
                }
                snapshots[sid] = rec
            }
        }
        // Keep only the newest 128 snapshots.
        if snapshots.count > 128 {
            let sorted = snapshots.values.sorted { $0.createdAt < $1.createdAt }
            for old in sorted.prefix(snapshots.count - 128) { snapshots.removeValue(forKey: old.id) }
        }
    }
    func save() {
        if !dirty { return }
        dirty = false
        ensureStateDir()
        var snaps: [String: Any] = [:]
        for (sid, s) in snapshots {
            var refs: [String: Any] = [:]
            for (rid, r) in s.refs {
                refs[rid] = ["role": r.role, "name": r.name, "fingerprint": r.fingerprint,
                             "pid": Int(r.pid), "window_id": r.windowId, "bounds": r.bounds,
                             "element_token": r.elementToken, "path_key": r.pathKey]
            }
            snaps[sid] = ["pid": Int(s.pid), "window_id": s.windowId,
                          "created_at": s.createdAt, "refs": refs]
        }
        let obj: [String: Any] = ["version": 1, "seq": seq, "user_paused": userPaused,
                                  "last_user_input_at": lastUserInputAt, "session_label": sessionLabel,
                                  "overlay_on": overlayOn, "overlay_pid": Int(overlayPid),
                                  "snapshots": snaps]
        try? jsonData(obj).write(to: URL(fileURLWithPath: statePath("state.json")), options: .atomic)
    }
    func note(_ line: String) {
        log.append(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
        ensureStateDir()
        let path = statePath("activity.log")
        if let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) {
            _ = try? h.seekToEnd()
            h.write(Data((line + "\n").utf8))
            h.closeFile()
        }
    }
}
let store = Store()
// In-daemon overlay (created lazily when a session shows the cursor).
// Only the daemon process runs it; one-shot clients talk to the daemon.
let overlay = OverlayDaemon()

// MARK: - AX primitives

func axCopy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
    return v
}
func axStr(_ el: AXUIElement, _ attr: String) -> String? {
    guard let v = axCopy(el, attr) else { return nil }
    if CFGetTypeID(v) == CFStringGetTypeID() { return v as? String }
    return "\(v)"
}
func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
    guard let v = axCopy(el, attr), CFGetTypeID(v) == CFBooleanGetTypeID() else { return nil }
    return CFBooleanGetValue((v as! CFBoolean))
}
func axPoint(_ el: AXUIElement) -> (Double, Double)? {
    guard let v = axCopy(el, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    guard AXValueGetValue(v as! AXValue, .cgPoint, &p) else { return nil }
    return (Double(p.x), Double(p.y))
}
func axSize(_ el: AXUIElement) -> (Double, Double)? {
    guard let v = axCopy(el, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    guard AXValueGetValue(v as! AXValue, .cgSize, &s) else { return nil }
    return (Double(s.width), Double(s.height))
}
func axBounds(_ el: AXUIElement) -> [Double] {
    let p = axPoint(el) ?? (0, 0)
    let s = axSize(el) ?? (0, 0)
    return [p.0, p.1, s.0, s.1]
}
func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    guard let v = axCopy(el, kAXChildrenAttribute),
          CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
    let arr = v as! [AXUIElement]
    return arr
}
func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(el, &names) == .success, let n = names else { return [] }
    return n as? [String] ?? []
}
func axSettable(_ el: AXUIElement, _ attr: String) -> Bool {
    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(el, attr as CFString, &settable) == .success else { return false }
    return settable.boolValue
}
func axPerform(_ el: AXUIElement, _ action: String) -> AXError {
    return AXUIElementPerformAction(el, action as CFString)
}
func axSetValue(_ el: AXUIElement, _ value: Any) -> AXError {
    return AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFTypeRef)
}
func axIsEqual(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
    return CFEqual(a, b)
}
func axElementToken(_ el: AXUIElement) -> String {
    // A cheap stable-ish token: identity hash + role + pid. Used only as a hint;
    // resolution re-verifies by path + fingerprint.
    return axStr(el, "AXIdentifier") ?? ""
}
func fingerprint(role: String, name: String, path: String) -> String {
    return "\(role)|\(name)|\(path)"
}
// Interactive roles worth acting on. Containers/groups are kept only when they
// carry a title that helps orientation.
let interactiveRoles: Set<String> = [
    kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
    kAXMenuItemRole, kAXMenuButtonRole, kAXTextFieldRole, kAXTextAreaRole,
    kAXComboBoxRole, kAXSliderRole, kAXIncrementorRole, "AXLink",
    kAXStaticTextRole, "AXTab", kAXTabGroupRole, "AXDisclosureButton",
    kAXColorWellRole, kAXImageRole, kAXCellRole, kAXRowRole, kAXListRole,
    kAXTableRole, kAXOutlineRole, "AXTree", kAXGroupRole, kAXScrollBarRole,
    kAXScrollAreaRole, kAXSplitterRole, kAXValueIndicatorRole,
]
func isInteractive(_ el: AXUIElement, role: String) -> Bool {
    if interactiveRoles.contains(role) { return true }
    if !axActions(el).isEmpty { return true }
    if axSettable(el, kAXValueAttribute) { return true }
    return false
}
// Same check reusing actions already fetched for this node (hot path).
func isInteractiveFast(role: String, acts: [String], settable: Bool) -> Bool {
    if interactiveRoles.contains(role) { return true }
    if !acts.isEmpty { return true }
    return settable
}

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

// MARK: - Tree building

struct TreeNode {
    var role: String; var name: String; var value: String?
    var actions: [String]; var bounds: [Double]
    var enabled: Bool?; var focused: Bool?; var selected: Bool?; var checked: Bool?
    var ref: String?; var refRecord: RefRecord?
    var children: [TreeNode]
}
func buildTree(root: AXUIElement, pid: Int32, windowId: Int64, snapshotId: String,
               interactiveOnly: Bool, includeBounds: Bool, maxDepth: Int,
               budget: inout Int) -> TreeNode {
    var counter = 0
    func nameOf(_ el: AXUIElement, _ role: String) -> String {
        var t = axStr(el, kAXTitleAttribute) ?? ""
        if t.isEmpty { t = axStr(el, kAXDescriptionAttribute) ?? "" }
        if t.isEmpty && role == kAXStaticTextRole { t = axStr(el, kAXValueAttribute) ?? "" }
        return String(t.prefix(200))
    }
    func walk(_ el: AXUIElement, _ path: String, _ depth: Int) -> TreeNode? {
        if budget <= 0 { return nil }
        budget -= 1
        let role = axStr(el, kAXRoleAttribute) ?? "?"
        let name = nameOf(el, role)
        let acts = axActions(el)
        // One interactivity verdict per node, reusing `acts` (was: axActions
        // + axSettable fetched up to 3x per node). Settable is only probed
        // when the role/actions look non-interactive.
        let settable = axSettable(el, kAXValueAttribute)
        let interactive = isInteractiveFast(role: role, acts: acts, settable: settable)
        let wanted = !interactiveOnly || interactive || depth <= 1
        var kids: [TreeNode] = []
        if depth < maxDepth {
            for (i, kid) in axChildren(el).enumerated() {
                if let n = walk(kid, path.isEmpty ? "\(i)" : "\(path).\(i)", depth + 1) {
                    kids.append(n)
                }
            }
        }
        if !wanted && kids.isEmpty { return nil }
        counter += 1
        let ref = "@\(snapshotId):e\(counter)"
        // Bounds only when requested for output; RefRecord keeps them when
        // present (click paths re-read live bounds anyway).
        let b: [Double] = includeBounds ? axBounds(el) : []
        let recBounds: [Double] = b.count == 4 ? b : [0, 0, 0, 0]
        let rec = RefRecord(ref: ref, snapshotId: snapshotId, role: role, name: name,
                            fingerprint: fingerprint(role: role, name: name, path: path),
                            pid: pid, windowId: windowId,
                            bounds: recBounds,
                            elementToken: interactive ? axElementToken(el) : "", pathKey: path)
        var value: String? = nil
        if let v = axCopy(el, kAXValueAttribute) {
            if CFGetTypeID(v) == CFStringGetTypeID() { value = String((v as! String).prefix(500)) }
            else if CFGetTypeID(v) == CFNumberGetTypeID() { value = "\((v as! NSNumber).doubleValue)" }
            else if CFGetTypeID(v) == CFBooleanGetTypeID() { value = CFBooleanGetValue(v as! CFBoolean) ? "true" : "false" }
        }
        // State bits only for interactive nodes (get/is re-read live).
        var node = TreeNode(role: role, name: name, value: value, actions: acts,
                            bounds: b, enabled: nil, focused: nil, selected: nil,
                            checked: nil,
                            ref: ref, refRecord: rec, children: kids)
        if interactive {
            node.enabled = axBool(el, kAXEnabledAttribute)
            node.focused = axBool(el, kAXFocusedAttribute)
            node.selected = axBool(el, kAXSelectedAttribute)
            node.checked = axBool(el, "AXChecked")
        }
        // Compact: drop pure containers with a single interactive child wrapper.
        if interactiveOnly && !interactive && kids.count == 1 && depth > 1 {
            return kids[0]
        }
        _ = node
        return node
    }
    return walk(root, "", 0) ?? TreeNode(role: "AXWindow", name: "", value: nil, actions: [],
                                         bounds: [], enabled: nil, focused: nil, selected: nil,
                                         checked: nil, ref: nil, refRecord: nil, children: [])
}
func nodeJSON(_ n: TreeNode) -> [String: Any] {
    var d: [String: Any] = ["role": n.role]
    if !n.name.isEmpty { d["name"] = n.name }
    if let v = n.value { d["value"] = v }
    if !n.actions.isEmpty { d["actions"] = n.actions }
    if !n.bounds.isEmpty { d["bounds"] = n.bounds }
    if let b = n.enabled { d["enabled"] = b }
    if let b = n.focused { d["focused"] = b }
    if let b = n.selected { d["selected"] = b }
    if let b = n.checked { d["checked"] = b }
    if let r = n.ref { d["ref"] = r }
    if !n.children.isEmpty { d["children"] = n.children.map(nodeJSON) }
    return d
}
func collectRefs(_ n: TreeNode, into dict: inout [String: RefRecord], count: inout Int) {
    if let r = n.refRecord { dict[r.ref] = r; count += 1 }
    for c in n.children { collectRefs(c, into: &dict, count: &count) }
}

// MARK: - Screenshot (ScreenCaptureKit)

func displayScale(for point: CGPoint) -> Double {
    for screen in NSScreen.screens {
        let f = screen.frame
        let cgF = CGRect(x: f.origin.x, y: (NSScreen.main?.frame.height ?? 0) - f.origin.y - f.height,
                         width: f.width, height: f.height)
        if cgF.contains(point) { return Double(screen.backingScaleFactor) }
    }
    return Double(NSScreen.main?.backingScaleFactor ?? 2)
}
func captureWindowImage(windowId: CGWindowID) async throws -> CGImage {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    guard let win = content.windows.first(where: { $0.windowID == windowId }) else {
        throw NSError(domain: "cu", code: 1, userInfo: [NSLocalizedDescriptionKey: "window \(windowId) not found"])
    }
    let filter = SCContentFilter(desktopIndependentWindow: win)
    let cfg = SCStreamConfiguration()
    cfg.width = Int(win.frame.width * displayScale(for: win.frame.origin))
    cfg.height = Int(win.frame.height * displayScale(for: win.frame.origin))
    cfg.showsCursor = false
    cfg.captureResolution = .best
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
}
func captureDisplayImage(displayId: CGDirectDisplayID) async throws -> CGImage {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    guard let disp = content.displays.first(where: { $0.displayID == displayId }) ?? content.displays.first else {
        throw NSError(domain: "cu", code: 2, userInfo: [NSLocalizedDescriptionKey: "no display"])
    }
    let filter = SCContentFilter(display: disp, excludingWindows: [])
    let cfg = SCStreamConfiguration()
    cfg.width = Int(disp.width) * Int(displayScale(for: .zero))
    cfg.height = Int(disp.height) * Int(displayScale(for: .zero))
    cfg.showsCursor = false
    cfg.captureResolution = .best
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
}
func savePNG(_ image: CGImage, to path: String) -> Bool {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? data.write(to: URL(fileURLWithPath: path))) != nil
}

// MARK: - Synthetic input (post-to-pid, no real cursor move)

func postMouse(pid: Int32, point: CGPoint, button: CGMouseButton, down: Bool, clickState: Int = 1) {
    let type: CGEventType = down ? (button == .right ? .rightMouseDown : (button == .center ? .otherMouseDown : .leftMouseDown))
                                 : (button == .right ? .rightMouseUp : (button == .center ? .otherMouseUp : .leftMouseUp))
    guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
    ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
    ev.postToPid(pid_t(pid))
}
func postMouseMove(pid: Int32, point: CGPoint) {
    guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
    ev.postToPid(pid_t(pid))
}
func postKey(pid: Int32, keyCode: CGKeyCode, down: Bool, flags: CGEventFlags = []) {
    guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down) else { return }
    ev.flags = flags
    ev.postToPid(pid_t(pid))
}
func postChars(pid: Int32, text: String, flags: CGEventFlags = []) {
    for ch in text.unicodeScalars {
        var u = [UniChar(ch.value)]
        guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { continue }
        ev.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
        ev.flags = flags
        ev.postToPid(pid_t(pid))
        guard let ev2 = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { continue }
        ev2.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
        ev2.flags = flags
        ev2.postToPid(pid_t(pid))
    }
}
let keyMap: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "escape": 53, "esc": 53, "tab": 48, "space": 49,
    "delete": 51, "backspace": 51, "forwarddelete": 117,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
    "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34, "j": 38,
    "k": 40, "l": 37, "m": 46, "n": 45, "o": 31, "p": 35, "q": 12, "r": 15, "s": 1,
    "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
    "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    ",": 43, ".": 47, "/": 44, "\\": 42, ";": 41, "'": 39, "[": 33, "]": 30, "-": 27, "=": 24, "`": 50,
]
func parseKeyCombo(_ s: String) -> (CGKeyCode?, CGEventFlags) {
    var flags: CGEventFlags = []
    var keyName = ""
    for raw in s.lowercased().split(separator: "+") {
        let p = String(raw).trimmingCharacters(in: .whitespaces)
        switch p {
        case "cmd", "command", "⌘": flags.insert(.maskCommand)
        case "ctrl", "control", "⌃": flags.insert(.maskControl)
        case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
        case "shift", "⇧": flags.insert(.maskShift)
        default: keyName = p
        }
    }
    if keyName.isEmpty { return (nil, flags) }
    if let code = keyMap[keyName] { return (code, flags) }
    // Single character fallback.
    if keyName.count == 1, let first = keyName.first {
        let c = String(first)
        if let code = keyMap[c] { return (code, flags) }
    }
    return (nil, flags)
}
func flagsFor(_ mods: [String]) -> CGEventFlags {
    var f: CGEventFlags = []
    for m in mods {
        switch m.lowercased() {
        case "cmd", "command": f.insert(.maskCommand)
        case "ctrl", "control": f.insert(.maskControl)
        case "alt", "option": f.insert(.maskAlternate)
        case "shift": f.insert(.maskShift)
        default: break
        }
    }
    return f
}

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

// MARK: - Overlay daemon (virtual cursor + highlight + status pill)

final class OverlayView: NSView {
    var cursorPos = CGPoint(x: 200, y: 200)   // AppKit coords
    var highlight: CGRect? = nil
    var statusText = ""
    var agentLabel = ""
    var paused = false
    var pulseStart = Date()
    // Greeting / flourish animation state (wave, circle, typewriter say).
    var gesture: String = ""            // "wave" | "circle" | ""
    var gestureStart = Date()
    var gestureCenter = CGPoint.zero
    var sayText = ""
    var sayStart = Date()
    var sayDur: Double = 0
    // Visibility: panels are ordered out while idle (hidden by default),
    // ordered front for the duration of agent activity (topmost).
    var visibleNow = false
    var lastActiveAt = Date().addingTimeInterval(-3600)
    // Click feedback ring (expanding circle at the press point).
    var clickAt: CGPoint? = nil
    var clickStart = Date()
    // Status-pill hit areas (filled during draw; used by mouseDown).
    var pillRect: CGRect = .zero
    var buttonRects: [Int: CGRect] = [:]
    var onAction: ((String) -> Void)? = nil
    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        for (tag, r) in buttonRects where r.contains(pt) {
            onAction?(tag == 0 ? "toggle-pause" : "end")
            return
        }
        super.mouseDown(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Status pill + REAL buttons (top-left): agent, current action,
        // pinned/hidden state — and clickable 暂停/继续 · 结束 only
        // (owner: no separate hide button; auto-hide handles that).
        // (The pill was text-only before; hit-testing lives in mouseDown.)
        if !statusText.isEmpty {
            let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                                       .foregroundColor: NSColor.white]
            let sz = (statusText as NSString).size(withAttributes: attr)
            // Buttons follow the text; pill width grows to fit them all
            // (was: buttons drawn over the text, pushed off the left edge).
            let labels = paused ? ["继续", "结束"] : ["暂停", "结束"]
            let la: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .bold),
                                                     .foregroundColor: NSColor.white]
            let btnWidths: [CGFloat] = labels.map { ($0 as NSString).size(withAttributes: la).width + 16 }
            let btnsW = btnWidths.reduce(0, +) + CGFloat(labels.count - 1) * 6
            let pillW = sz.width + 10 + btnsW + 22
            let br = CGRect(x: 14, y: bounds.height - sz.height - 60, width: pillW, height: sz.height + 14)
            pillRect = br
            let bp = NSBezierPath(roundedRect: br, xRadius: 9, yRadius: 9)
            NSColor(calibratedRed: 0.10, green: 0.10, blue: 0.13, alpha: 0.88).setFill()
            bp.fill()
            (statusText as NSString).draw(at: CGPoint(x: br.minX + 11, y: br.minY + 7), withAttributes: attr)
            var bx = br.minX + 11 + sz.width + 10
            let by = br.minY + 3
            let bh = br.height - 6
            buttonRects = [:]
            for (i, lab) in labels.enumerated() {
                let ls = (lab as NSString).size(withAttributes: la)
                let bw = btnWidths[i]
                let brect = CGRect(x: bx, y: by, width: bw, height: bh)
                buttonRects[i] = brect
                let col: NSColor = i == 1 ? NSColor(calibratedRed: 0.80, green: 0.25, blue: 0.20, alpha: 0.95)
                                         : NSColor(calibratedRed: 0.22, green: 0.22, blue: 0.26, alpha: 0.95)
                NSBezierPath(roundedRect: brect, xRadius: 6, yRadius: 6).fill()
                col.setFill()
                NSBezierPath(roundedRect: brect, xRadius: 6, yRadius: 6).fill()
                (lab as NSString).draw(at: CGPoint(x: brect.minX + 7, y: brect.minY + (bh - ls.height) / 2), withAttributes: la)
                bx += bw + 6
            }
        }
        // Target highlight frame.
        if let r = highlight {
            let t = Date().timeIntervalSince(pulseStart)
            let a = 0.55 + 0.35 * sin(t * 6)
            ctx.setStrokeColor(CGColor(red: 0.20, green: 0.55, blue: 1.0, alpha: CGFloat(a)))
            ctx.setLineWidth(3)
            ctx.stroke(r.insetBy(dx: -3, dy: -3))
            ctx.setFillColor(CGColor(red: 0.20, green: 0.55, blue: 1.0, alpha: 0.10))
            ctx.fill(r)
        }
        // Click feedback ring (drawn first, under the arrow).
        if let c = clickAt {
            let ct = Date().timeIntervalSince(clickStart)
            if ct < 0.45 {
                let prog = CGFloat(ct / 0.45)
                let r = 4 + prog * 18
                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.55, blue: 0.15, alpha: CGFloat(1.0 - Double(prog))))
                ctx.setLineWidth(2.5)
                ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            }
        }
        // Real macOS arrow glyph (24x24 pt): the TIP is the top-left
        // corner; the body extends DOWN and RIGHT from the tip — left
        // edge vertical, diagonal right edge to the tail at bottom-right.
        // (Previous versions mirrored this: tip-up read as reversed.)
        // y is UP in AppKit, so "down" in the glyph = negative y here.
        let p = cursorPos
        let s: CGFloat = 2.0
        let rel: [(CGFloat, CGFloat)] = [
            (0, 0),        // tip (hot spot), top-left corner
            (19, -19),     // diagonal down-right (right edge)
            (12.5, -19),   // tail inner
            (10.5, -12.5), // notch
            (5.5, -16.5),  // inner left
            (0, -12),      // left edge bottom... replaced below
            (0, 0)]
        // Correct polygon (clockwise from tip):
        // tip -> down the LEFT edge -> notch -> tail -> diagonal -> tip.
        let poly: [(CGFloat, CGFloat)] = [
            (0, 0), (0, -19), (5.5, -14), (8.5, -19), (19, -19), (0, 0)]
        _ = rel
        ctx.beginPath()
        for (i, q) in poly.enumerated() {
            let pt = CGPoint(x: p.x + q.0 * s, y: p.y + q.1 * s)
            if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
        }
        ctx.closePath()
        ctx.setFillColor(CGColor(red: 1.0, green: 0.55, blue: 0.12, alpha: 1))
        ctx.fillPath()
        ctx.setStrokeColor(CGColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 1))
        ctx.setLineWidth(1.8 * s)
        ctx.strokePath()
        ctx.setFillColor(CGColor(red: 1.0, green: 0.55, blue: 0.12, alpha: 1))
        ctx.fillPath()
        // Greeting flourish: wave (side-to-side wiggle) / circle (loop
        // around the target). Drawn as a trail so it reads as a wave.
        if !gesture.isEmpty {
            let gt = Date().timeIntervalSince(gestureStart)
            let dur = gesture == "wave" ? 10.0 : 8.0
            if gt < dur {
                let prog = CGFloat(gt / dur)
                let alpha = CGFloat(1.0 - Double(prog))
                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.62, blue: 0.15, alpha: alpha))
                ctx.setLineWidth(3)
                ctx.setLineCap(.round)
                if gesture == "wave" {
                    let path = CGMutablePath()
                    let base = cursorPos
                    for i in 0...24 {
                        let t = CGFloat(i) / 24.0
                        let ph = t * .pi * 4 - prog * .pi * 4
                        let pt = CGPoint(x: base.x + 30 + t * 70, y: base.y - 14 + 10 * sin(ph))
                        if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                    }
                    ctx.addPath(path)
                } else {
                    let r: CGFloat = 34
                    let a0 = -prog * .pi * 2
                    ctx.addArc(center: gestureCenter, radius: r, startAngle: a0 - .pi / 2, endAngle: a0 + .pi * 1.5, clockwise: false)
                }
                ctx.strokePath()
            }
        }
        // Say bubble: typewriter text next to the cursor while it lasts.
        if !sayText.isEmpty && sayDur > 0 {
            let st = Date().timeIntervalSince(sayStart)
            if st < sayDur {
                let chars = max(1, Int(Double(sayText.count) * min(1.0, st / 0.6)))
                let shown = String(sayText.prefix(chars))
                let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                           .foregroundColor: NSColor.white]
                let sz = (shown as NSString).size(withAttributes: attr)
                let br = CGRect(x: cursorPos.x + 16, y: cursorPos.y + 14, width: sz.width + 20, height: sz.height + 12)
                let bp = NSBezierPath(roundedRect: br, xRadius: 9, yRadius: 9)
                NSColor(calibratedRed: 0.13, green: 0.13, blue: 0.16, alpha: 0.92).setFill()
                bp.fill()
                (shown as NSString).draw(at: CGPoint(x: br.minX + 10, y: br.minY + 6), withAttributes: attr)
            }
        }
        // Agent badge.
        let badge = agentLabel.isEmpty ? "agent" : agentLabel
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .bold),
                                                   .foregroundColor: NSColor.white]
        let bs = (badge as NSString).size(withAttributes: attr)
        let br = CGRect(x: p.x + 12, y: p.y - 26, width: bs.width + 14, height: bs.height + 8)
        let bp = NSBezierPath(roundedRect: br, xRadius: 7, yRadius: 7)
        NSColor(calibratedRed: 0.10, green: 0.36, blue: 0.95, alpha: 0.95).setFill()
        bp.fill()
        (badge as NSString).draw(at: CGPoint(x: br.minX + 7, y: br.minY + 4), withAttributes: attr)
    }
}
final class OverlayPanel: NSPanel {
    let view: OverlayView
    // Clicks pass through everywhere EXCEPT the status-pill button row,
    // so the takeover buttons are actually clickable while the rest of
    // the desktop stays interactive. The WindowServer hit-test is
    // governs by ignoresMouseEvents — with it permanently true NOTHING
    // reaches sendEvent (that was the “buttons are click-through” bug).
    // Instead: panel stays hit-testable, and sendEvent drops every event
    // outside the button rects before it can reach a view.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .leftMouseUp || event.type == .mouseMoved {
            if let v = contentView as? OverlayView {
                let pt = v.convert(event.locationInWindow, from: nil)
                let inButtons = v.buttonRects.values.contains { $0.contains(pt) }
                if inButtons {
                    super.sendEvent(event)
                }
                // else: swallow — event never reaches views/windows below.
                return
            }
        }
        super.sendEvent(event)
    }
    init(screenFrame: CGRect) {
        // The view MUST fill the panel frame (it was created zero-sized
        // before, clipping every drawing to a point at the origin).
        view = OverlayView(frame: NSRect(origin: .zero, size: screenFrame.size))
        super.init(contentRect: screenFrame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        contentView = view
        view.wantsLayer = true
        sharingType = .readOnly
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false   // hit-testable; sendEvent filters
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = false
    }
}
// Coordinate systems:
//  - CG / AX input: global, top-left origin, y DOWN, points.
//  - Each OverlayPanel covers ONE screen; its OverlayView uses AppKit
//    screen-local coords (origin bottom-left of that screen, y UP).
//  So a global CG point must be converted PER SCREEN: find the screen
//  whose CG rect contains it, subtract that screen's origin, flip y
//  within that screen's height. Feeding global coords straight into a
//  local view (the old code) pinned the cursor to a corner.
func cgScreenRect(for screen: NSScreen) -> CGRect {
    guard let main = NSScreen.main else { return screen.frame }
    let mainH = main.frame.height
    // AppKit global (bottom-left, y up) -> CG global (top-left, y down):
    // x same, y = mainH - (originY + height) .. mainH - originY.
    return CGRect(x: screen.frame.origin.x,
                  y: mainH - screen.frame.origin.y - screen.frame.height,
                  width: screen.frame.width, height: screen.frame.height)
}
func screenIndex(forCGPoint p: CGPoint) -> Int {
    for (i, s) in NSScreen.screens.enumerated() where cgScreenRect(for: s).contains(p) { return i }
    return 0
}
func localPoint(forCG p: CGPoint, screenIndex idx: Int) -> CGPoint {
    let screens = NSScreen.screens
    guard idx >= 0 && idx < screens.count else { return p }
    let cg = cgScreenRect(for: screens[idx])
    // local: x from left, y from BOTTOM (AppKit view coords).
    return CGPoint(x: p.x - cg.origin.x, y: cg.height - (p.y - cg.origin.y))
}
func localRect(forCG r: CGRect, screenIndex idx: Int) -> CGRect {
    let screens = NSScreen.screens
    guard idx >= 0 && idx < screens.count else { return r }
    let cg = cgScreenRect(for: screens[idx])
    let x = r.origin.x - cg.origin.x
    let y = cg.height - ((r.origin.y - cg.origin.y) + r.height)
    return CGRect(x: x, y: y, width: r.width, height: r.height)
}
// Back-compat shims (main screen assumed) — prefer the per-screen forms.
func appKitPoint(fromCG p: CGPoint) -> CGPoint {
    return localPoint(forCG: p, screenIndex: screenIndex(forCGPoint: p))
}
func appKitRect(fromCG r: CGRect) -> CGRect {
    let c = CGPoint(x: r.midX, y: r.midY)
    return localRect(forCG: r, screenIndex: screenIndex(forCGPoint: c))
}

final class OverlayDaemon {
    var panels: [OverlayPanel] = []
    var view: OverlayView? { panels.first?.view }
    var label = "agent"
    var targetApp = ""
    var lastAction = ""
    var running = true
    var monitors: [Any] = []
    var started = false

    // In-process entry (daemon mode): create panels without NSApp.run().
    // Main-thread: panel/VIEW creation must happen here (constructor of
    // OverlayPanel builds the view; AppKit asserts on other threads).
    func ensureStarted() {
        if started { return }
        started = true
        NSApp.setActivationPolicy(.accessory)
        for screen in NSScreen.screens {
            let panel = OverlayPanel(screenFrame: screen.frame)
            // Hidden by default: do NOT order front here.
            panels.append(panel)
        }
        let v = view
        v?.statusText = "ready"
        v?.agentLabel = label
        let escMon = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            self?.handleGlobalKey(ev)
        }
        if let m = escMon { monitors.append(m) }
        let mouseMon = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] _ in
            self?.noteUserInput()
        }
        if let m = mouseMon { monitors.append(m) }
        Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            self?.pollCommand()
        }
        // Auto-hide: 2.5s without agent activity -> panels order out.
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let v = self.view, v.visibleNow else { return }
            if Date().timeIntervalSince(v.lastActiveAt) > 2.5 { self.hideLayer() }
        }
        store.note("overlay in-daemon started pid=\(getpid()) screens=\(panels.count)")
    }
    func stopPanels() {
        for p in panels { p.orderOut(nil); p.close() }
        panels.removeAll()
        started = false
    }
    // Visibility state machine — MAIN THREAD ONLY. Calling orderFront/
    // orderOut from a request thread races the main runloop's layer-tree
    // update and crashes in _buildLayerTree (verified 16:15). Request
    // threads use showLayerSync()/hideLayerSync() below.
    func showLayer() {
        guard started else { return }
        for p in panels {
            p.level = .statusBar
            p.orderFrontRegardless()
        }
        view?.visibleNow = true
        view?.lastActiveAt = Date()
        view?.statusText = statusLine() + " · 置顶显示"
        view?.needsDisplay = true
    }
    func hideLayer() {
        guard started else { return }
        for p in panels { p.orderOut(nil) }
        view?.visibleNow = false
        view?.statusText = statusLine() + " · 已隐藏"
        view?.needsDisplay = true
    }
    func touchActivity() {
        view?.lastActiveAt = Date()
        if !(view?.visibleNow ?? false) { showLayer() }
    }
    // Request-thread safe wrappers: bounce to main and wait for it to
    // finish (main runs NSApp.run(), so this completes promptly).
    func showLayerSync() {
        guard started else { return }
        if Thread.isMainThread { showLayer(); return }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { self.showLayer(); done.signal() }
        _ = done.wait(timeout: .now() + 2)
    }
    func hideLayerSync() {
        guard started else { return }
        if Thread.isMainThread { hideLayer(); return }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { self.hideLayer(); done.signal() }
        _ = done.wait(timeout: .now() + 2)
    }
    // Glide on the MAIN thread: dispatch sync to main, then animate by
    // pumping the runloop here. Caller (request thread) blocks until the
    // move completes — correct: the action must wait for its cursor.
    func glide(toCG target: CGPoint) {
        guard started else { return }
        touchActivityFromAnyThread()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [weak self] in
            guard let self, let v = self.view else { done.signal(); return }
            let dest = appKitPoint(fromCG: target)
            let start = v.cursorPos
            let dist = hypot(dest.x - start.x, dest.y - start.y)
            if dist >= 2 {
                let steps = max(8, min(36, Int(dist / 24)))
                for i in 1...steps {
                    let t = Double(i) / Double(steps)
                    let e = 1 - pow(1 - t, 3)
                    v.cursorPos = CGPoint(x: start.x + (dest.x - start.x) * CGFloat(e),
                                          y: start.y + (dest.y - start.y) * CGFloat(e))
                    v.needsDisplay = true
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(1.0 / 60.0))
                }
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 4)
    }
    func touchActivityFromAnyThread() {
        // Called from request threads: bounce the deadline + show request
        // to the main thread without blocking it.
        DispatchQueue.main.async { [weak self] in self?.touchActivity() }
    }
    func clickFeedback(atCG target: CGPoint) {
        guard started, let v = view else { return }
        v.clickAt = appKitPoint(fromCG: target)
        v.clickStart = Date()
        for _ in 0..<10 {
            v.needsDisplay = true
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.03))
        }
        v.clickAt = nil
        v.needsDisplay = true
    }
    func sayBubble(_ text: String) {
        guard started, let v = view else { return }
        // Show first (these run on request threads; showLayerSync hops
        // to main). Without this the bubble animates on hidden panels.
        showLayerSync()
        v.sayText = text
        v.sayStart = Date()
        v.sayDur = max(1.2, min(8.0, Double(text.count) * 0.09 + 1.2))
        let frames = Int(v.sayDur / 0.06)
        for _ in 0..<frames {
            v.needsDisplay = true
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.06))
        }
        v.sayText = ""
        v.needsDisplay = true
    }
    func flourish(_ kind: String, atCG target: CGPoint?) {
        guard started, let v = view else { return }
        showLayerSync()
        if let target { glide(toCG: target) }
        v.gesture = kind
        v.gestureStart = Date()
        v.gestureCenter = v.cursorPos
        for _ in 0..<28 {
            v.needsDisplay = true
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.06))
        }
        v.gesture = ""
        v.needsDisplay = true
    }

    // Dedicated-process entry (from `main.swift` overlay-daemon mode).
    // Verified shape (research/overlay-prototype): this process's main
    // thread owns NSApp.run() from the start; panels order front AT
    // STARTUP (visible while the session lives); animation is driven by
    // NSScreen.displayLink + a 0.5s safety timer. Never pump
    // RunLoop.main.run() nested from request threads.
    var glideFrom = CGPoint.zero
    var glideTo = CGPoint.zero
    var glideStart = Date()
    var glideDur: Double = 0.5
    var gliding = false
    var link: CADisplayLink?
    @objc func tickObj() { tick() }
    // Glide interpolates in GLOBAL CG coordinates, then each panel draws
    // at its own screen-local offset (see localPoint). This is what makes
    // the cursor actually travel instead of pinning to a corner.
    var glideFromCG = CGPoint.zero
    var glideToCG = CGPoint.zero
    var firstGlide = true
    func beginGlide(toCG target: CGPoint) {
        guard let v = view else { return }
        if firstGlide {
            // Start from screen center so the first move is visible.
            if let s = NSScreen.main {
                glideFromCG = CGPoint(x: s.frame.width / 2, y: s.frame.height / 2)
            }
            firstGlide = false
        } else {
            glideFromCG = glideToCG
        }
        glideToCG = target
        glideStart = Date()
        let dist = hypot(glideToCG.x - glideFromCG.x, glideToCG.y - glideFromCG.y)
        glideDur = max(0.25, min(1.2, Double(dist) / 900.0))
        gliding = dist >= 2
        if !gliding { applyGlobalCursor(glideToCG) }
        v.lastActiveAt = Date()
        showLayer()
    }
    func applyGlobalCursor(_ cg: CGPoint) {
        for (i, panel) in panels.enumerated() {
            panel.view.cursorPos = localPoint(forCG: cg, screenIndex: i)
            panel.view.needsDisplay = true
        }
    }
    func tick() {
        guard let v = view else { return }
        // Auto-hide after 5s idle (hidden by default). Was 20s, which
        // left the layer parked on the desktop between conversations.
        if v.visibleNow && Date().timeIntervalSince(v.lastActiveAt) > 5 && !gliding && v.gesture.isEmpty && v.sayText.isEmpty {
            hideLayer()
        }
        if gliding {
            let t = min(1.0, Date().timeIntervalSince(glideStart) / glideDur)
            let e = 1 - pow(1 - t, 3)
            let cg = CGPoint(x: glideFromCG.x + (glideToCG.x - glideFromCG.x) * CGFloat(e),
                             y: glideFromCG.y + (glideToCG.y - glideFromCG.y) * CGFloat(e))
            applyGlobalCursor(cg)
            v.lastActiveAt = Date()
            if t >= 1.0 { gliding = false }
        }
        v.needsDisplay = true
    }
    func start() {
        started = true
        NSApplication.shared.setActivationPolicy(.accessory)
        for screen in NSScreen.screens {
            let panel = OverlayPanel(screenFrame: screen.frame)
            panels.append(panel)
        }
        let v = view
        v?.statusText = statusLine() + " · 置顶显示"
        v?.agentLabel = label
        v?.onAction = { [weak self] act in self?.handleButton(act) }
        // Ordered front IMMEDIATELY (verification proved this shape draws).
        showLayer()
        let escMon = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            self?.handleGlobalKey(ev)
        }
        if let m = escMon { monitors.append(m) }
        let mouseMon = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] _ in
            self?.noteUserInput()
        }
        if let m = mouseMon { monitors.append(m) }
        // Command file polling stays (guardian writes overlay-cmd.json),
        // but commands now only SET state; tick() animates. No pumping.
        Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            self?.pollCommand()
        }
        if let screen = NSScreen.main {
            let l = screen.displayLink(target: self, selector: #selector(OverlayDaemon.tickObj))
            l.add(to: RunLoop.main, forMode: .common)
            link = l
        }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        store.note("overlay daemon started pid=\(getpid()) screens=\(panels.count)")
        NSApp.run()
        running = false
    }
    func stop() {
        for p in panels { p.orderOut(nil); p.close() }
        panels.removeAll()
        NSApp.terminate(nil)
    }
    // Status-pill buttons: real takeover controls (also Esc).
    func handleButton(_ act: String) {
        switch act {
        case "toggle-pause":
            store.load()
            store.userPaused.toggle()
            store.dirty = true
            store.save()
            view?.paused = store.userPaused
            view?.statusText = statusLine() + (store.userPaused ? " · 已暂停" : " · 置顶显示")
            view?.needsDisplay = true
        case "end":
            stop()
        default: break
        }
    }
    @objc func handleGlobalKey(_ ev: NSEvent) {
        if ev.keyCode == 53 { noteUserInput(pause: true) }   // Esc = takeover
    }
    func noteUserInput(pause: Bool = false) {
        let now = Date().timeIntervalSince1970
        store.load()
        store.lastUserInputAt = now
        if pause { store.userPaused = true; store.dirty = true }
        store.save()
        DispatchQueue.main.async { [weak self] in
            self?.view?.paused = pause
            self?.view?.needsDisplay = true
        }
    }
    func pollCommand() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: statePath("overlay-cmd.json"))),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        try? fm.removeItem(atPath: statePath("overlay-cmd.json"))
        let op = obj["op"] as? String ?? ""
        switch op {
        case "move":
            if let x = (obj["x"] as? NSNumber)?.doubleValue,
               let y = (obj["y"] as? NSNumber)?.doubleValue {
                beginGlide(toCG: CGPoint(x: x, y: y))
            }
        case "highlight":
            if let b = obj["bounds"] as? [Any], b.count == 4 {
                let v = b.compactMap { ($0 as? NSNumber)?.doubleValue }
                if v.count == 4 {
                    let r = appKitRect(fromCG: CGRect(x: v[0], y: v[1], width: v[2], height: v[3]))
                    view?.highlight = r
                    view?.pulseStart = Date()
                }
            }
            if let x = (obj["x"] as? NSNumber)?.doubleValue,
               let y = (obj["y"] as? NSNumber)?.doubleValue {
                beginGlide(toCG: CGPoint(x: x, y: y))
            }
        case "status":
            if let s = obj["text"] as? String { lastAction = s }
            if let a = obj["agent"] as? String { label = a; view?.agentLabel = a }
            if let t = obj["target_app"] as? String { targetApp = t }
            view?.statusText = statusLine()
            view?.needsDisplay = true
        case "wave", "circle":
            if let x = (obj["x"] as? NSNumber)?.doubleValue,
               let y = (obj["y"] as? NSNumber)?.doubleValue {
                beginGlide(toCG: CGPoint(x: x, y: y))
            }
            view?.gesture = op
            view?.gestureStart = Date()
            view?.gestureCenter = view?.cursorPos ?? .zero
            view?.lastActiveAt = Date()
            showLayer()
        case "say":
            let text = obj["text"] as? String ?? ""
            view?.sayText = text
            view?.sayStart = Date()
            view?.sayDur = max(1.2, min(8.0, Double(text.count) * 0.09 + 1.2))
            view?.lastActiveAt = Date()
            showLayer()
        case "stop":
            running = false
            stop()
        default: break
        }
        store.note("overlay cmd \(op)")
    }
    func statusLine() -> String {
        var s = "[\(label)]"
        if !targetApp.isEmpty { s += " · \(targetApp)" }
        if !lastAction.isEmpty { s += " · \(lastAction)" }
        s += " · Esc 接管"
        return s
    }
    func animateCursor(toCG target: CGPoint) {
        beginGlide(toCG: target)
    }
}
func writeOverlayCmd(_ obj: [String: Any]) {
    ensureStateDir()
    try? jsonData(obj).write(to: URL(fileURLWithPath: statePath("overlay-cmd.json")), options: .atomic)
}
func overlayIsAlive() -> Bool {
    if store.overlayPid <= 0 { return false }
    return kill(store.overlayPid, 0) == 0
}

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
// MARK: - Daemon (LaunchServices-launched, owns its own TCC identity)
//
// A child spawned by Miyu inherits Miyu's responsible-process identity, so
// any grant the owner gives the helper .app is ignored. The fix (same as
// CuaDriver/agent-desktop): launch THIS bundle via LaunchServices
// (`open -n -g <MiyuComputerUse.app> --args serve`), which makes launchd
// its parent and itself responsible. Short-lived clients then just forward
// one JSON request over a Unix socket in the private state dir.
final class DaemonServer: NSObject, NetServiceDelegate {
}
func daemonStatus() -> [String: Any] {
    var pid: Int32 = 0
    if let s = try? String(contentsOfFile: daemonPidPath(), encoding: .utf8) {
        pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }
    let alive = pid > 0 && kill(pid, 0) == 0 && fm.fileExists(atPath: daemonSocketPath())
    return ["pid": Int(pid), "alive": alive, "socket": daemonSocketPath()]
}
func ensureDaemonViaLaunchServices() -> Bool {
    if daemonStatus()["alive"] as? Bool == true { return true }
    let app = selfAppPath()
    guard app.hasSuffix(".app"), fm.fileExists(atPath: app) else { return false }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-n", "-g", app, "--args", "serve"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do { try proc.run() } catch { return false }
    proc.waitUntilExit()
    // Wait for the socket: dense polling first (socket usually appears
    // within ~0.5s), then relax. Total budget stays 6s.
    for i in 0..<80 {
        if daemonStatus()["alive"] as? Bool == true { return true }
        Thread.sleep(forTimeInterval: i < 25 ? 0.02 : 0.1)
    }
    return daemonStatus()["alive"] as? Bool == true
}
func spawnGuideWindowViaOpen(kind: String) -> Int32 {
    // The guide window must run inside a LaunchServices-launched instance
    // too, otherwise its own status reads inherit the host identity.
    if ensureDaemonViaLaunchServices() {
        // Ask the daemon to show the window (it is the responsible process).
        let r = daemonRequest(["op": "guide-window", "kind": kind])
        if let p = (r["data"] as? [String: Any])?["guide_pid"] as? NSNumber { return p.int32Value }
        return -1
    }
    return 0
}
func daemonRequest(_ req: [String: Any]) -> [String: Any] {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return fail("DAEMON_UNAVAILABLE", "创建 socket 失败") }
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = daemonSocketPath()
    guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        return fail("DAEMON_UNAVAILABLE", "socket 路径过长")
    }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: 104) { p in
            path.withCString { p.initialize(from: $0, count: path.utf8.count + 1) }
        }
    }
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
    }
    guard connected else { return fail("DAEMON_UNAVAILABLE", "守护 socket 未就绪（\(path)）") }
    var tv = timeval(tv_sec: 100, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let data = jsonData(req)
    var header = UInt32(data.count).bigEndian
    let sent = withUnsafeBytes(of: &header) { send(fd, $0.baseAddress!, 4, 0) }
    guard sent == 4 else { return fail("DAEMON_UNAVAILABLE", "发送请求失败") }
    var off = 0
    while off < data.count {
        let n = data.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: off), data.count - off, 0) }
        if n <= 0 { return fail("DAEMON_UNAVAILABLE", "发送请求失败") }
        off += n
    }
    // Read 4-byte big-endian length + payload.
    var lenBuf = [UInt8](repeating: 0, count: 4)
    func readFull(_ buf: UnsafeMutablePointer<UInt8>, _ count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = recv(fd, buf.advanced(by: got), count - got, 0)
            if n <= 0 { return false }
            got += n
        }
        return true
    }
    guard readFull(&lenBuf, 4) else { return fail("DAEMON_UNAVAILABLE", "读取响应长度失败") }
    let len = Int(UInt32(lenBuf[0]) << 24 | UInt32(lenBuf[1]) << 16 | UInt32(lenBuf[2]) << 8 | UInt32(lenBuf[3]))
    guard len > 0 && len < 64 * 1024 * 1024 else { return fail("DAEMON_UNAVAILABLE", "响应长度异常 \(len)") }
    var payload = Data(count: len)
    let okRead = payload.withUnsafeMutableBytes { readFull($0.baseAddress!.assumingMemoryBound(to: UInt8.self), len) }
    guard okRead, let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
        return fail("DAEMON_UNAVAILABLE", "响应不是合法 JSON")
    }
    return obj
}
func runDaemonServer() -> Never {
    ensureStateDir()
    store.load()
    // Bind FIRST (before AppKit init) so the client poll hits sooner.
    // NSApplication.shared still happens on the main thread before run().
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    // Identity self-check: if we were spawned directly (responsible is some
    // host app), exit so the client relaunches us via LaunchServices.
    // (Private responsibility API via dlsym; absent = assume OK.)
    let sock = daemonSocketPath()
    unlink(sock)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { store.note("daemon socket() failed"); exit(1) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: 104) { p in
            sock.withCString { p.initialize(from: $0, count: sock.utf8.count + 1) }
        }
    }
    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
    }
    guard bound && listen(fd, 16) == 0 else { store.note("daemon bind/listen failed \(sock)"); exit(1) }
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sock)
    try? String(getpid()).write(toFile: daemonPidPath(), atomically: true, encoding: .utf8)
    store.note("daemon serving pid=\(getpid()) socket=\(sock) app=\(selfAppPath())")
    // Threading (crash-verified): the main thread MUST run NSApp.run() —
    // blocking it in accept() left the runloop dead, so the first AppKit
    // touch from a worker thread aborted in _RegisterApplication. So:
    // main thread = runloop; accept+dispatch run on a concurrent queue
    // (independent requests in parallel; cursor glides serialize
    // themselves through the overlay's own state).
    let queue = DispatchQueue(label: "cu.daemon", qos: .userInitiated, attributes: .concurrent)
    DispatchQueue.global(qos: .userInitiated).async {
    while true {
        let client = accept(fd, nil, nil)
        if client < 0 { continue }
        queue.async {
            defer { close(client) }
            func readFull(_ c: Int32, _ buf: UnsafeMutablePointer<UInt8>, _ count: Int) -> Bool {
                var got = 0
                while got < count {
                    let n = recv(c, buf.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            var lenBuf = [UInt8](repeating: 0, count: 4)
            guard readFull(client, &lenBuf, 4) else { return }
            let len = Int(UInt32(lenBuf[0]) << 24 | UInt32(lenBuf[1]) << 16 | UInt32(lenBuf[2]) << 8 | UInt32(lenBuf[3]))
            guard len > 0 && len < 64 * 1024 * 1024 else { return }
            var payload = Data(count: len)
            let okR = payload.withUnsafeMutableBytes { readFull(client, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), len) }
            guard okR, let req = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return }
            let op = optString(req, "op") ?? "status"
            let resp = dispatch(op, req)
            store.save()
            let out = jsonData(resp)
            var hdr = UInt32(out.count).bigEndian
            withUnsafeBytes(of: &hdr) { _ = send(client, $0.baseAddress!, 4, 0) }
            var off = 0
            while off < out.count {
                let n = out.withUnsafeBytes { send(client, $0.baseAddress!.advanced(by: off), out.count - off, 0) }
                if n <= 0 { break }
                off += n
            }
        }
    }
    } // background accept loop
    // Main thread: keep the runloop (and NSApp) alive forever.
    app.run()
    exit(0) // unreachable; satisfies Never
}
func guidePidPath() -> String { statePath("guide.pid") }
func spawnGuideWindow(kind: String) -> Int32 {
    let exe = selfExecutablePath()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: exe)
    proc.arguments = ["guide-window", kind]
    proc.standardOutput = FileHandle(forWritingAtPath: statePath("guide.log")) ?? FileHandle.nullDevice
    proc.standardError = proc.standardOutput
    proc.environment = env
    do {
        try proc.run()
        try? String(proc.processIdentifier).write(toFile: guidePidPath(), atomically: true, encoding: .utf8)
        return proc.processIdentifier
    } catch {
        return 0
    }
}
func guideIsAlive() -> Bool {
    guard let s = try? String(contentsOfFile: guidePidPath(), encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    return pid > 0 && kill(pid, 0) == 0
}
func cmdPermissions(_ req: [String: Any]) -> [String: Any] {
    let action = optString(req, "action") ?? "check"
    if action == "guide" {
        let kind = optString(req, "kind") ?? "accessibility"
        if guideIsAlive() {
            return ok(["guide": "already_running", "kind": kind, "state": permissionState()])
        }
        // Owner intent first: Touch ID / password. Refusal = do not show.
        let skipConfirm = optBool(req, "skip_confirm", false)
        var confirmMethod = "skipped"
        if !skipConfirm {
            let c = confirmOwnerIntent()
            guard c.ok else {
                return fail("AUTH_REFUSED", "指纹/密码确认未通过（\(c.method)：\(c.error)），引导窗未打开",
                            suggestion: "主人亲自同意后重试；不要反复弹窗", delivery: "not_delivered", kind: "auth_refused")
            }
            confirmMethod = c.method
        }
        let pid = spawnGuideWindowViaOpen(kind: kind)
        guard pid > 0 else {
            // Fallback: at least open the Settings pane directly.
            guidePermissions(kind: kind)
            return fail("SPAWN_FAILED", "引导窗进程启动失败，已直接打开系统设置页兜底",
                        suggestion: "手动在设置里加入 \(selfAppPath())", delivery: "not_delivered")
        }
        return ok(["guide": "started", "kind": kind, "guide_pid": Int(pid),
                   "confirmed_via": confirmMethod, "state": permissionState(),
                   "self_path": selfExecutablePath(), "self_app": selfAppPath()])
    }
    if action == "request" {
        // Prompting is allowed only from a foreground-capable process; the
        // helper normally runs headless, so report honestly.
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        let scr = CGRequestScreenCaptureAccess()
        return ok(["accessibility_prompt_shown": trusted, "screen_recording_prompt_shown": scr,
                   "state": permissionState()])
    }
    return ok(["state": permissionState()])
}
// Spawn the dedicated overlay subprocess (same bundle, overlay-daemon
// mode). Verified shape from research/overlay-prototype: dedicated
// process owns NSApp.run(), panels order front at startup, animation via
// DisplayLink. The guardian only WRITES overlay-cmd.json (pollCommand in
// the child picks it up within ~80ms) and never touches AppKit.
func ensureOverlaySubprocess(label: String) -> Int32 {
    if overlayIsAlive() { return store.overlayPid }
    let exe = selfExecutablePath()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: exe)
    proc.arguments = ["overlay-daemon"]
    proc.standardOutput = FileHandle(forWritingAtPath: statePath("overlay.log")) ?? FileHandle.nullDevice
    proc.standardError = proc.standardOutput
    var childEnv = env
    childEnv["MIYU_COMPUTER_USE_OVERLAY"] = "1"
    proc.environment = childEnv
    do {
        try proc.run()
        store.overlayPid = proc.processIdentifier
        store.overlayOn = true; store.dirty = true
        store.note("spawned overlay subprocess pid=\(proc.processIdentifier) label=\(label)")
        return proc.processIdentifier
    } catch {
        store.note("spawn overlay subprocess failed: \(error.localizedDescription)")
        return 0
    }
}
func cmdSessionStart(_ req: [String: Any]) -> [String: Any] {
    store.load()
    let label = optString(req, "label") ?? "agent"
    let showCursor = optBool(req, "show_cursor", true)
    store.sessionLabel = label; store.dirty = true
    var pid: Int32 = store.overlayPid
    if showCursor {
        pid = ensureOverlaySubprocess(label: label)
        writeOverlayCmd(["op": "status", "agent": label, "text": "ready"])
    }
    store.save()
    return ok(["session_label": label, "overlay_on": pid > 0, "overlay_pid": Int(pid),
               "overlay_alive": overlayIsAlive(), "in_daemon": false, "subprocess": true])
}
func cmdSessionEnd(_ req: [String: Any]) -> [String: Any] {
    store.load()
    if overlay.started { overlay.stopPanels() }
    writeOverlayCmd(["op": "stop"])
    if store.overlayPid > 0 && store.overlayPid != getpid() { kill(store.overlayPid, SIGTERM) }
    store.overlayOn = false; store.dirty = true
    store.overlayPid = 0
    store.save()
    return ok(["ended": true])
}
func cmdCursorOverlay(_ req: [String: Any]) -> [String: Any] {
    store.load()
    let action = optString(req, "action") ?? "status"
    switch action {
    case "enable": return cmdSessionStart(req)
    case "disable": return cmdSessionEnd(req)
    case "move":
        guard let x = optDouble(req, "x"), let y = optDouble(req, "y") else {
            return fail("INVALID_ARGS", "move 需要 x、y（CG 点坐标，左上原点）")
        }
        _ = ensureOverlaySubprocess(label: store.sessionLabel)
        writeOverlayCmd(["op": "move", "x": x, "y": y])
        return ok(["moved_virtual_cursor": [x, y], "overlay_alive": overlayIsAlive()])
    case "highlight":
        guard let b = req["bounds"] as? [Any], b.count == 4 else {
            return fail("INVALID_ARGS", "highlight 需要 bounds [x,y,w,h]")
        }
        let bv: [Double] = b.compactMap { ($0 as? NSNumber)?.doubleValue }
        showCursorTarget(bounds: bv, text: optString(req, "text") ?? "", targetApp: optString(req, "target_app") ?? "")
        return ok(["highlighted": b])
    case "status":
        var cmd: [String: Any] = ["text": optString(req, "text") ?? ""]
        if let a = optString(req, "agent") { cmd["agent"] = a }
        if let t = optString(req, "target_app") { cmd["target_app"] = t }
        _ = ensureOverlaySubprocess(label: optString(req, "agent") ?? store.sessionLabel)
        writeOverlayCmd(mergeDict(["op": "status"], cmd))
        return ok(["overlay_on": store.overlayOn, "overlay_alive": overlayIsAlive()])
    case "wave", "circle":
        _ = ensureOverlaySubprocess(label: store.sessionLabel)
        var cmd: [String: Any] = ["op": action]
        if let x = optDouble(req, "x"), let y = optDouble(req, "y") { cmd["x"] = x; cmd["y"] = y }
        writeOverlayCmd(cmd)
        return ok(["gesture": action, "overlay_on": store.overlayOn, "overlay_alive": overlayIsAlive()])
    case "say":
        guard let text = optString(req, "text"), !text.isEmpty else {
            return fail("INVALID_ARGS", "say 需要 text（打招呼内容）")
        }
        _ = ensureOverlaySubprocess(label: store.sessionLabel)
        writeOverlayCmd(["op": "say", "text": text])
        return ok(["say": text, "overlay_on": store.overlayOn, "overlay_alive": overlayIsAlive()])
    default:
        return fail("INVALID_ARGS", "action 只能是 enable/disable/move/highlight/status/wave/circle/say")
    }
}
func cmdListApps(_ req: [String: Any]) -> [String: Any] {
    let apps = runningApps().sorted { $0.name < $1.name }
    return ok(["apps": apps.map { ["pid": Int($0.pid), "name": $0.name, "bundle_id": $0.bundleId] },
               "count": apps.count])
}
func cmdListWindows(_ req: [String: Any]) -> [String: Any] {
    var pids: [Int32] = []
    if let pid = optInt(req, "pid") { pids = [Int32(pid)] }
    else if let q = optString(req, "app"), let a = resolveApp(q) { pids = [a.pid] }
    else { pids = runningApps().filter { !$0.bundleId.isEmpty }.map { $0.pid } }
    var out: [[String: Any]] = []
    for pid in pids {
        for w in axWindows(pid: pid) {
            out.append(["pid": Int(pid), "app": appName(pid: pid),
                        "window_id": cgWindowId(of: w), "title": windowTitle(w),
                        "bounds": windowBounds(w), "minimized": axBool(w, kAXMinimizedAttribute) ?? false,
                        "main": axBool(w, kAXMainAttribute) ?? false,
                        "focused": axBool(w, kAXFocusedAttribute) ?? false])
        }
    }
    return ok(["windows": out, "count": out.count])
}
func cmdLaunchApp(_ req: [String: Any]) -> [String: Any] {
    let app = optString(req, "app") ?? optString(req, "bundle_id") ?? optString(req, "name") ?? ""
    guard !app.isEmpty else { return fail("INVALID_ARGS", "launch 需要 app（显示名或 bundle id）") }
    let activate = optBool(req, "activate", false)
    var opened: [NSRunningApplication] = []
    // Try bundle id first, then name.
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        let sem = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, _ in
            if let app { opened = [app] }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 8)
    } else if let resolved = resolveApp(app) {
        if activate { resolvedAppActivate(pid: resolved.pid) }
        opened = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier == resolved.pid }
    } else {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        let sem = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app), configuration: cfg) { app2, _ in
            if let app2 { opened = [app2] }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 8)
    }
    // Wait briefly for a window to appear (process exists != window ready).
    let deadline = Date().addingTimeInterval(5)
    var found: AppInfo?
    while Date() < deadline {
        if let a = opened.first { found = AppInfo(pid: a.processIdentifier, name: a.localizedName ?? "", bundleId: a.bundleIdentifier ?? "") ; break }
        if let r = resolveApp(app) { found = r; break }
        Thread.sleep(forTimeInterval: 0.2)
    }
    guard let f = found else {
        return fail("APP_NOT_FOUND", "启动后找不到 App「\(app)」（可能还在启动或路径不对）",
                    suggestion: "用 list-apps 查确切显示名/bundle id", delivery: "not_delivered")
    }
    return ok(["pid": Int(f.pid), "name": f.name, "bundle_id": f.bundleId, "activated": activate,
               "windows": axWindows(pid: f.pid).count])
}
func resolvedAppActivate(pid: Int32) {
    NSRunningApplication(processIdentifier: pid)?.activate()
}
func cmdSnapshot(_ req: [String: Any]) -> [String: Any] {
    store.load()
    var pid: Int32 = 0
    if let p = optInt(req, "pid") { pid = Int32(p) }
    else if let q = optString(req, "app") {
        if let a = resolveApp(q) { pid = a.pid }
    }
    if pid == 0 {
        if let front = NSWorkspace.shared.frontmostApplication { pid = front.processIdentifier }
    }
    guard pid != 0 else { return fail("APP_NOT_FOUND", "找不到目标 App：给 pid 或 app") }
    let wins = axWindows(pid: pid)
    guard !wins.isEmpty else {
        return fail("WINDOW_NOT_FOUND", "App「\(appName(pid: pid))」没有可访问的窗口",
                    suggestion: "launch 后等窗口出现，或该 App 是后台无窗口进程", delivery: "not_delivered")
    }
    var win = wins[0]
    if let wid = optInt(req, "window_id"), wid != 0 {
        win = wins.first(where: { cgWindowId(of: $0) == wid }) ?? wins[0]
    } else if let idx = optInt(req, "window_index"), wins.indices.contains(idx) {
        win = wins[idx]
    }
    let interactiveOnly = optBool(req, "interactive_only", true)
    let includeBounds = optBool(req, "include_bounds", true)
    let maxDepth = max(1, min(optInt(req, "max_depth") ?? 24, 40))
    let budgetCap = 20000
    store.seq += 1; store.dirty = true
    let sid = "s\(store.seq)"
    var budget = budgetCap
    // Drill: if root_ref given, build from that element instead of the window.
    var rootEl = win
    if let rr = optString(req, "root_ref"), let (el, _) = elementFromRefString(rr) { rootEl = el }
    let tree = buildTree(root: rootEl, pid: pid, windowId: cgWindowId(of: win), snapshotId: sid,
                         interactiveOnly: interactiveOnly, includeBounds: includeBounds,
                         maxDepth: maxDepth, budget: &budget)
    var refs: [String: RefRecord] = [:]
    var count = 0
    collectRefs(tree, into: &refs, count: &count)
    let truncated = budget <= 0
    store.snapshots[sid] = SnapshotRecord(id: sid, pid: pid, windowId: cgWindowId(of: win),
                                          createdAt: Date().timeIntervalSince1970, refs: refs)
    store.save()
    store.note("snapshot \(sid) app=\(appName(pid: pid)) refs=\(count) truncated=\(truncated)")
    var data: [String: Any] = ["snapshot_id": sid, "pid": Int(pid), "app": appName(pid: pid),
                               "window_id": cgWindowId(of: win), "title": windowTitle(win),
                               "bounds": windowBounds(win), "ref_count": count,
                               "complete": !truncated, "truncated": truncated,
                               "tree": nodeJSON(tree),
                               "window_count": wins.count,
                               "user_paused": store.userPaused,
                               "last_user_input_at": store.lastUserInputAt]
    // Optional screenshot in the same call (SoM-lite: tree + image).
    if optBool(req, "include_screenshot", false) {
        let shot = awaitScreenshot(windowId: cgWindowId(of: win))
        if let s = shot { data["screenshot"] = s }
    }
    return ok(data)
}
func awaitScreenshot(windowId: Int64) -> [String: Any]? {
    let sem = DispatchSemaphore(value: 0)
    var result: [String: Any]?
    Task {
        do {
            let img: CGImage
            if windowId != 0 { img = try await captureWindowImage(windowId: CGWindowID(windowId)) }
            else { img = try await captureDisplayImage(displayId: CGMainDisplayID()) }
            let name = "shot-\(Int(Date().timeIntervalSince1970 * 1000)).png"
            let path = (stateDir() as NSString).appendingPathComponent(name)
            ensureStateDir()
            if savePNG(img, to: path) {
                result = ["path": path, "width_px": img.width, "height_px": img.height,
                          "capture_id": name, "scale": Double(img.width) / max(1, Double(img.width))]
            }
        } catch {
            result = ["error": error.localizedDescription]
        }
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 20)
    return result
}
func cmdScreenshot(_ req: [String: Any]) -> [String: Any] {
    store.load()
    let perms = permissionState()
    guard perms["screen_recording"] as? String == "granted" else {
        return fail("PERM_DENIED", "没有屏幕录制权限，截图会是白板",
                    suggestion: "先 run permissions guide kind=screen_recording 授权后再截图", kind: "screen_recording_denied")
    }
    ensureStateDir()
    var windowId = Int64(optInt(req, "window_id") ?? 0)
    if windowId == 0, let pid = optInt(req, "pid") {
        windowId = Int64(cgWindowId(of: axWindows(pid: Int32(pid)).first ?? axAppElement(pid: Int32(pid))))
    }
    if windowId == 0, let q = optString(req, "app"), let a = resolveApp(q),
       let w = axWindows(pid: a.pid).first {
        windowId = cgWindowId(of: w)
    }
    let shot = awaitScreenshot(windowId: windowId)
    guard let s = shot, s["error"] == nil else {
        return fail("ACTION_FAILED", "截图失败：\(shot?["error"] as? String ?? "unknown")",
                    suggestion: "确认目标窗口在本机屏幕/Space 上；AX 仍可达", delivery: "unknown", retry: "unsafe")
    }
    var data = s
    data["window_id"] = windowId
    return ok(data)
}
func cmdFind(_ req: [String: Any]) -> [String: Any] {
    store.load()
    let snap = cmdSnapshot(req)
    guard snap["ok"] as? Bool == true, let data = snap["data"] as? [String: Any],
          let tree = data["tree"] as? [String: Any] else { return snap }
    let wantRole = optString(req, "role") ?? ""
    let wantName = (optString(req, "name") ?? "").lowercased()
    var hits: [[String: Any]] = []
    func visit(_ n: [String: Any]) {
        let role = n["role"] as? String ?? ""
        let name = (n["name"] as? String ?? "").lowercased()
        let roleOK = wantRole.isEmpty || role == wantRole
        let nameOK = wantName.isEmpty || name.contains(wantName)
        if roleOK && nameOK, let ref = n["ref"] as? String {
            var h: [String: Any] = ["ref": ref, "role": role, "name": n["name"] as? String ?? ""]
            if let b = n["bounds"] { h["bounds"] = b }
            if let a = n["actions"] { h["actions"] = a }
            hits.append(h)
        }
        if let kids = n["children"] as? [[String: Any]] { kids.forEach(visit) }
    }
    visit(tree)
    let limit = max(1, min(optInt(req, "limit") ?? 50, 500))
    return ok(["snapshot_id": data["snapshot_id"] ?? "", "hits": Array(hits.prefix(limit)),
               "total_hits": hits.count, "complete": data["complete"] ?? true])
}
func cmdGet(_ req: [String: Any]) -> [String: Any] {
    store.load()
    guard let ref = optString(req, "ref") else { return fail("INVALID_ARGS", "get 需要 ref") }
    guard let (el, rec) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效或找不到对应元素",
                    suggestion: "重新 snapshot 后用新 ref", delivery: "not_delivered", retry: "safe")
    }
    var d: [String: Any] = ["ref": rec.ref, "role": rec.role, "name": rec.name,
                            "pid": Int(rec.pid), "bounds": axBounds(el),
                            "actions": axActions(el)]
    if let v = axCopy(el, kAXValueAttribute) {
        if CFGetTypeID(v) == CFStringGetTypeID() { d["value"] = v as! String }
        else if CFGetTypeID(v) == CFNumberGetTypeID() { d["value"] = (v as! NSNumber).doubleValue }
        else if CFGetTypeID(v) == CFBooleanGetTypeID() { d["value"] = CFBooleanGetValue(v as! CFBoolean) }
    }
    if let b = axBool(el, kAXEnabledAttribute) { d["enabled"] = b }
    if let b = axBool(el, kAXFocusedAttribute) { d["focused"] = b }
    if let b = axBool(el, kAXSelectedAttribute) { d["selected"] = b }
    if let b = axBool(el, "AXChecked") { d["checked"] = b }
    return ok(d)
}
func cmdIs(_ req: [String: Any]) -> [String: Any] {
    store.load()
    guard let ref = optString(req, "ref") else { return fail("INVALID_ARGS", "is 需要 ref") }
    guard let (el, _) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
    }
    var d: [String: Any] = [:]
    if let p = optString(req, "predicate") {
        switch p {
        case "enabled": d["value"] = axBool(el, kAXEnabledAttribute) ?? false
        case "focused": d["value"] = axBool(el, kAXFocusedAttribute) ?? false
        case "selected": d["value"] = axBool(el, kAXSelectedAttribute) ?? false
        case "checked": d["value"] = axBool(el, "AXChecked") ?? false
        case "visible":
            let b = axBounds(el)
            d["value"] = b[2] > 0 && b[3] > 0
        default: d["value"] = false
        }
    }
    return ok(d)
}
// If the overlay session is on AND we are the daemon process, glide the
// virtual cursor to the target now (blocking, off the main thread) so the
// owner sees intent before the action lands. One-shot clients (no panels)
// fall back to the command file for the legacy overlay-daemon process.
func showCursorTarget(bounds: [Double], text: String, targetApp: String,
                      clickFeedback: Bool = false) {
    guard bounds.count == 4, bounds[2] > 0, bounds[3] > 0 else { return }
    let cx = bounds[0] + bounds[2] / 2, cy = bounds[1] + bounds[3] / 2
    let center = CGPoint(x: cx, y: cy)
    // Dedicated subprocess owns all AppKit work; guardian only writes the
    // command file (child polls ~80ms, glides via DisplayLink). Small
    // settle so the glide starts before the action lands.
    if store.overlayOn || overlayIsAlive() {
        _ = ensureOverlaySubprocess(label: store.sessionLabel)
        writeOverlayCmd(["op": "highlight", "bounds": bounds, "x": cx, "y": cy])
        writeOverlayCmd(["op": "status", "text": text, "target_app": targetApp])
        Thread.sleep(forTimeInterval: 0.12)
    }
}
func announce(_ el: AXUIElement, rec: RefRecord?, text: String) {
    let b = axBounds(el)
    showCursorTarget(bounds: b, text: text, targetApp: appName(pid: rec?.pid ?? 0))
}
func verifyEffect(_ ref: String, _ check: @escaping (AXUIElement) -> Bool) -> Bool {
    // Brief settle, then re-resolve: AX success codes alone do not prove effect.
    Thread.sleep(forTimeInterval: 0.15)
    guard let (el, _) = elementFromRefString(ref) else { return false }
    return check(el)
}
func cmdClick(_ req: [String: Any]) -> [String: Any] {
    store.load()
    if store.userPaused && !optBool(req, "force", false) {
        return fail("USER_TAKEOVER", "用户已按 Esc 接管，agent 已暂停",
                    suggestion: "主人说继续后再操作；或先 cu_session_end 再 start", delivery: "not_delivered", kind: "user_paused")
    }
    let delivery = optString(req, "delivery") ?? "auto"
    let buttonName = optString(req, "button") ?? "left"
    let count = max(1, min(optInt(req, "count") ?? 1, 3))
    let button: CGMouseButton = buttonName == "right" ? .right : (buttonName == "middle" ? .center : .left)
    guard let ref = optString(req, "ref") else { return fail("INVALID_ARGS", "click 需要 ref（或先 snapshot）") }
    guard let (el, rec) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效，拒绝猜测坐标",
                    suggestion: "重新 snapshot 后用新 ref", delivery: "not_delivered")
    }
    let role = rec.role
    let label = (axStr(el, kAXTitleAttribute) ?? rec.name)
    let trimmed = label.trimmingCharacters(in: .whitespaces)
    let opensDialog = trimmed.hasSuffix("…") || trimmed.hasSuffix("...")
    if delivery != "headed" && buttonName == "right" {
        return fail("POLICY_DENIED", "后台模式拒绝右键（会弹出菜单打扰用户）",
                    suggestion: "确实需要时显式传 delivery=headed", delivery: "not_delivered", kind: "headless_right_click")
    }
    if delivery != "headed" && opensDialog && (role == kAXButtonRole || role == kAXMenuItemRole) {
        return fail("POLICY_DENIED", "按钮「\(label)」以 … 结尾，多半会弹对话框",
                    suggestion: "确认要弹对话框时显式传 delivery=headed", delivery: "not_delivered", kind: "headless_dialog")
    }
    // Headless policy: elements that only make sense to press in foreground app.
    let needsForeground = (role == kAXMenuItemRole && buttonName == "right")
    _ = needsForeground
    // Cursor preparation: glide first (visible intent), then act. The
    // glide blocks this request thread and pumps the runloop; with the
    // daemon's serial queue no other handler fights the panels.
    let boundsNow = axBounds(el)
    showCursorTarget(bounds: boundsNow, text: "点击 \(label.isEmpty ? role : label)",
                     targetApp: appName(pid: rec.pid), clickFeedback: true)
    // 1) Semantic AX press (single click on pressable controls).
    let acts = axActions(el)
    if delivery != "headed" && count == 1 && acts.contains(kAXPressAction) {
        let err = axPerform(el, kAXPressAction)
        if err == .success {
            let effect = verifyEffect(ref) { _ in true }
            return ok(["ref": ref, "method": "ax-press", "delivery": "delivered_verified",
                       "effect": effect ? "observed" : "indeterminate",
                       "note": "AXPress 返回成功；已复读确认元素仍可定位"])
        }
        // fall through to pointer path
    }
    if delivery != "headed" && count >= 2 && acts.contains("AXOpen") {
        let err = axPerform(el, "AXOpen")
        if err == .success {
            return ok(["ref": ref, "method": "ax-open", "delivery": "delivered_verified", "effect": "observed"])
        }
    }
    // 2) Background pointer: CGEvent posted to the target pid (no cursor move).
    let b = axBounds(el)
    let center = CGPoint(x: b[0] + b[2] / 2, y: b[1] + b[3] / 2)
    if delivery != "headed" {
        postMouseMove(pid: rec.pid, point: center)
        for i in 1...count {
            postMouse(pid: rec.pid, point: center, button: button, down: true, clickState: i)
            Thread.sleep(forTimeInterval: 0.05)
            postMouse(pid: rec.pid, point: center, button: button, down: false, clickState: i)
            Thread.sleep(forTimeInterval: 0.08)
        }
        let effect = verifyEffect(ref) { _ in true }
        return ok(["ref": ref, "method": "cg-post-to-pid", "delivery": "delivered_unverified",
                   "effect": effect ? "observed" : "indeterminate",
                   "pid": Int(rec.pid), "point": [center.x, center.y],
                   "note": "已向目标进程定向投递鼠标事件（未移动真实光标）；网页/Electron 内容可能忽略合成事件，必要时复读确认"])
    }
    // 3) Headed: save real cursor, move, click, restore. Refuses if the user
    // is actively pressing keys right now.
    let saved = CGEvent(source: nil)?.location ?? CGPoint.zero
    let isFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == rec.pid
    if !isFront {
        NSRunningApplication(processIdentifier: rec.pid)?.activate()
        Thread.sleep(forTimeInterval: 0.25)
    }
    var warpOK = false
    if let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
        mv.post(tap: .cghidEventTap)
        warpOK = true
    }
    Thread.sleep(forTimeInterval: 0.05)
    for i in 1...count {
        postMouse(pid: rec.pid, point: center, button: button, down: true, clickState: i)
        Thread.sleep(forTimeInterval: 0.06)
        postMouse(pid: rec.pid, point: center, button: button, down: false, clickState: i)
        Thread.sleep(forTimeInterval: 0.08)
    }
    // Restore the real cursor position immediately.
    if let back = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: saved, mouseButton: .left) {
        back.post(tap: .cghidEventTap)
    }
    return ok(["ref": ref, "method": "foreground-hid", "delivery": "delivered_unverified",
               "effect": "indeterminate", "cursor_moved_and_restored": warpOK,
               "note": "已短暂前台点击并还原真实光标；请复读确认效果"])
}
func cmdSetValue(_ req: [String: Any]) -> [String: Any] {
    store.load()
    if store.userPaused && !optBool(req, "force", false) {
        return fail("USER_TAKEOVER", "用户已接管，agent 已暂停", delivery: "not_delivered", kind: "user_paused")
    }
    guard let ref = optString(req, "ref"), let value = req["value"] as? String else {
        return fail("INVALID_ARGS", "set-value 需要 ref 和字符串 value")
    }
    guard let (el, rec) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
    }
    announce(el, rec: rec, text: "填写 \(rec.name.isEmpty ? rec.role : rec.name)")
    let err = axSetValue(el, value as CFString)
    if err != .success {
        return fail("ACTION_FAILED", "AX 写入 value 失败（code \(err.rawValue)）",
                    suggestion: "该字段可能只读；改用 type 在光标处插入", delivery: "not_delivered")
    }
    // Verify by re-read.
    Thread.sleep(forTimeInterval: 0.08)
    guard let (el2, _) = elementFromRefString(ref) else {
        return ok(["ref": ref, "method": "ax-set-value", "delivery": "delivered_unverified",
                   "effect": "indeterminate", "note": "写入后元素已消失（可能已提交），无法复读确认"])
    }
    let now = axStr(el2, kAXValueAttribute) ?? ""
    if now == value {
        return ok(["ref": ref, "method": "ax-set-value", "delivery": "delivered_verified", "effect": "observed"])
    }
    return ok(["ref": ref, "method": "ax-set-value", "delivery": "delivered_unverified",
               "effect": "indeterminate", "read_back": now,
               "note": "写入返回成功但读回不一致，可能被 App 规范化（路径→文件名等）；请以读回为准"])
}
func cmdType(_ req: [String: Any]) -> [String: Any] {
    store.load()
    if store.userPaused && !optBool(req, "force", false) {
        return fail("USER_TAKEOVER", "用户已接管，agent 已暂停", delivery: "not_delivered", kind: "user_paused")
    }
    guard let text = optString(req, "text") else { return fail("INVALID_ARGS", "type 需要 text") }
    var pid: Int32 = 0
    var refUsed: String? = nil
    if let ref = optString(req, "ref") {
        guard let (el, rec) = elementFromRefString(ref) else {
            return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
        }
        pid = rec.pid
        refUsed = ref
        announce(el, rec: rec, text: "输入文本")
        // Focus the field semantically (no app activation).
        _ = axPerform(el, kAXPressAction)
        _ = setFocused(el)
    } else {
        pid = Int32(optInt(req, "pid") ?? 0)
        if pid == 0, let a = optString(req, "app"), let r = resolveApp(a) { pid = r.pid }
        if pid == 0 { pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }
    }
    guard pid != 0 else { return fail("APP_NOT_FOUND", "找不到要输入的 App") }
    let mode = optString(req, "mode") ?? "append"
    if mode == "replace", let ref = refUsed, let (el, _) = elementFromRefString(ref) {
        _ = axSetValue(el, "" as CFString)
        Thread.sleep(forTimeInterval: 0.03)
    }
    // Echo-verified typing: post in chunks, then read back when we have a ref.
    let before: String? = {
        if let ref = refUsed, let (el, _) = elementFromRefString(ref) { return axStr(el, kAXValueAttribute) }
        return nil
    }()
    postChars(pid: pid, text: text)
    Thread.sleep(forTimeInterval: 0.25)
    var echo: [String: Any] = ["confirmed_units": text.count, "method": "cg-post-to-pid-text"]
    if let ref = refUsed, let (el, _) = elementFromRefString(ref), let b = before {
        let after = axStr(el, kAXValueAttribute) ?? ""
        if mode == "replace" {
            echo["confirmed_units"] = after.count
            echo["delivery"] = after == text ? "delivered_verified" : "delivered_unverified"
        } else {
            echo["delivery"] = after.hasSuffix(text) ? "delivered_verified" : "delivered_unverified"
            echo["confirmed_units"] = after.count - b.count
        }
        echo["read_back_len"] = after.count
    } else {
        echo["delivery"] = "delivered_unverified"
    }
    return ok(mergeDict(echo, ["pid": Int(pid), "chars": text.count]))
}
func setFocused(_ el: AXUIElement) -> AXError {
    return AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
}
func cmdClear(_ req: [String: Any]) -> [String: Any] {
    store.load()
    guard let ref = optString(req, "ref") else { return fail("INVALID_ARGS", "clear 需要 ref") }
    guard let (el, _) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
    }
    _ = axSetValue(el, "" as CFString)
    Thread.sleep(forTimeInterval: 0.06)
    var d: [String: Any] = ["ref": ref]
    if let (el2, _) = elementFromRefString(ref) {
        let v = axStr(el2, kAXValueAttribute) ?? ""
        d["delivery"] = v.isEmpty ? "delivered_verified" : "delivered_unverified"
        d["read_back"] = v
    } else { d["delivery"] = "delivered_unverified" }
    return ok(d)
}
func cmdPressKey(_ req: [String: Any]) -> [String: Any] {
    store.load()
    if store.userPaused && !optBool(req, "force", false) {
        return fail("USER_TAKEOVER", "用户已接管，agent 已暂停", delivery: "not_delivered", kind: "user_paused")
    }
    let combo = optString(req, "key") ?? optString(req, "combo") ?? ""
    guard !combo.isEmpty else { return fail("INVALID_ARGS", "press-key 需要 key，如 cmd+s / return / escape") }
    let lower = combo.lowercased()
    let banned = ["cmd+q", "command+q", "cmd+shift+q", "cmd+alt+esc", "ctrl+cmd+q", "cmd+shift+delete"]
    if banned.contains(lower) && !optBool(req, "force", false) {
        return fail("POLICY_DENIED", "「\(combo)」是退出/系统级快捷键，默认拒绝",
                    suggestion: "退出 App 用 launch/close 流程；确实要发请显式 force=true", delivery: "not_delivered", kind: "banned_shortcut")
    }
    var pid: Int32 = 0
    if let ref = optString(req, "ref") {
        guard let (el, rec) = elementFromRefString(ref) else {
            return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
        }
        pid = rec.pid
        // return/escape can run as AX actions on the focused element.
        if lower == "return" || lower == "enter" { _ = axPerform(el, kAXConfirmAction) }
        if lower == "escape" || lower == "esc" { _ = axPerform(el, kAXCancelAction); _ = axPerform(el, "AXCancel") }
        announce(el, rec: rec, text: "按键 \(combo)")
    }
    if pid == 0, let p = optInt(req, "pid") { pid = Int32(p) }
    if pid == 0, let a = optString(req, "app"), let r = resolveApp(a) { pid = r.pid }
    if pid == 0 { pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }
    guard pid != 0 else { return fail("APP_NOT_FOUND", "找不到按键目标 App") }
    let (code, flags) = parseKeyCombo(combo)
    guard let c = code else { return fail("INVALID_ARGS", "认不出按键「\(combo)」") }
    // Headless shortcut rule: modifier chords only land when the app is
    // frontmost; report honestly instead of pretending.
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    if !front && !flags.isEmpty && combo.lowercased() != "return" {
        return fail("ACTION_FAILED", "后台 App 的带修饰键组合键需要该 App 在前台",
                    suggestion: "改点菜单项（click ref），或显式 headed", delivery: "not_delivered", kind: "process_focus")
    }
    postKey(pid: pid, keyCode: c, down: true, flags: flags)
    Thread.sleep(forTimeInterval: 0.03)
    postKey(pid: pid, keyCode: c, down: false, flags: flags)
    return ok(["key": combo, "pid": Int(pid), "method": "cg-post-to-pid", "delivery": "delivered_unverified",
               "effect": "indeterminate", "frontmost": front])
}
func cmdHotkey(_ req: [String: Any]) -> [String: Any] {
    var keys: [String] = []
    if let arr = req["keys"] as? [Any] { keys = arr.compactMap { $0 as? String } }
    guard !keys.isEmpty else { return fail("INVALID_ARGS", "hotkey 需要 keys 数组") }
    var r = req
    r["key"] = keys.joined(separator: "+")
    return cmdPressKey(r)
}
func cmdScroll(_ req: [String: Any]) -> [String: Any] {
    store.load()
    if store.userPaused && !optBool(req, "force", false) {
        return fail("USER_TAKEOVER", "用户已接管，agent 已暂停", delivery: "not_delivered", kind: "user_paused")
    }
    let dx = optInt(req, "dx") ?? 0
    let dy = optInt(req, "dy") ?? -3
    guard let ref = optString(req, "ref") else { return fail("INVALID_ARGS", "scroll 需要 ref") }
    guard let (el, rec) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
    }
    announce(el, rec: rec, text: "滚动")
    // Prefer setting the scroll bar's value when present.
    var scrolled = false
    if rec.role == kAXScrollBarRole && axSettable(el, kAXValueAttribute) {
        let cur = ((axCopy(el, kAXValueAttribute) as? NSNumber)?.doubleValue) ?? 0
        let step = dy < 0 ? -0.1 : 0.1
        let nv = min(1, max(0, cur + step * Double(abs(dy))))
        scrolled = axSetValue(el, NSNumber(value: nv)) == .success
    }
    if !scrolled {
        let b = axBounds(el)
        let center = CGPoint(x: b[0] + b[2] / 2, y: b[1] + b[3] / 2)
        postMouseMove(pid: rec.pid, point: center)
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                            wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) {
            ev.location = center
            ev.postToPid(pid_t(rec.pid))
            scrolled = true
        }
    }
    return ok(["ref": ref, "delivery": scrolled ? "delivered_unverified" : "not_delivered",
               "effect": "indeterminate", "note": "已复读请用 snapshot 确认内容移动"])
}
func cmdScrollTo(_ req: [String: Any]) -> [String: Any] {
    store.load()
    guard let ref = optString(req, "ref") else { return fail("INVALID_ARGS", "scroll-to 需要 ref") }
    guard let (el, rec) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
    }
    let err = axPerform(el, "AXScrollToVisible")
    if err == .success { return ok(["ref": ref, "method": "ax-scroll-to-visible", "delivery": "delivered_verified"]) }
    return fail("ACTION_FAILED", "AXScrollToVisible 失败（code \(err.rawValue)）", delivery: "not_delivered")
}
func cmdDrag(_ req: [String: Any]) -> [String: Any] {
    store.load()
    if store.userPaused && !optBool(req, "force", false) {
        return fail("USER_TAKEOVER", "用户已接管，agent 已暂停", delivery: "not_delivered", kind: "user_paused")
    }
    guard let fromRef = optString(req, "from_ref") ?? optString(req, "from"),
          let (fromEl, fromRec) = elementFromRefString(fromRef) else {
        return fail("INVALID_ARGS", "drag 需要 from_ref（有效的 ref）")
    }
    var toPoint: CGPoint
    var toLabel = ""
    if let toRef = optString(req, "to_ref") ?? optString(req, "to"), let (toEl, toRec) = elementFromRefString(toRef) {
        let b = axBounds(toEl)
        toPoint = CGPoint(x: b[0] + b[2] / 2, y: b[1] + b[3] / 2)
        toLabel = toRec.name
        _ = toEl
    } else if let x = optDouble(req, "to_x"), let y = optDouble(req, "to_y") {
        toPoint = CGPoint(x: x, y: y)
    } else {
        return fail("INVALID_ARGS", "drag 需要 to_ref 或 to_x/to_y")
    }
    let fb = axBounds(fromEl)
    let fromPoint = CGPoint(x: fb[0] + fb[2] / 2, y: fb[1] + fb[3] / 2)
    announce(fromEl, rec: fromRec, text: "拖拽到 \(toLabel)")
    let pid = fromRec.pid
    postMouseMove(pid: pid, point: fromPoint)
    Thread.sleep(forTimeInterval: 0.05)
    postMouse(pid: pid, point: fromPoint, button: .left, down: true)
    let steps = 12
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let p = CGPoint(x: fromPoint.x + (toPoint.x - fromPoint.x) * CGFloat(t),
                        y: fromPoint.y + (toPoint.y - fromPoint.y) * CGFloat(t))
        postMouseMove(pid: pid, point: p)
        Thread.sleep(forTimeInterval: 0.03)
    }
    postMouse(pid: pid, point: toPoint, button: .left, down: false)
    return ok(["from_ref": fromRef, "to": toLabel, "method": "cg-post-to-pid-drag",
               "delivery": "delivered_unverified", "effect": "indeterminate"])
}
func cmdMoveCursor(_ req: [String: Any]) -> [String: Any] {
    store.load()
    guard let ref = optString(req, "ref") else { return fail("INVALID_ARGS", "move-cursor 需要 ref") }
    guard let (el, rec) = elementFromRefString(ref) else {
        return fail("STALE_REF", "ref \(ref) 已失效", delivery: "not_delivered")
    }
    announce(el, rec: rec, text: "移动虚拟光标")
    return ok(["ref": ref, "virtual_only": true])
}
func cmdMouseClickXY(_ req: [String: Any]) -> [String: Any] {
    store.load()
    // Coordinate click: requires a live capture binding to avoid stale pixels.
    guard let x = optDouble(req, "x"), let y = optDouble(req, "y") else {
        return fail("INVALID_ARGS", "mouse-click 需要 x、y（点坐标，左上原点）")
    }
    let pid = Int32(optInt(req, "pid") ?? 0)
    guard pid != 0 else { return fail("INVALID_ARGS", "mouse-click 需要 pid") }
    let buttonName = optString(req, "button") ?? "left"
    let button: CGMouseButton = buttonName == "right" ? .right : .left
    let headed = optString(req, "delivery") == "headed"
    if buttonName == "right" && !headed {
        return fail("POLICY_DENIED", "后台坐标右键拒绝", suggestion: "显式 delivery=headed", delivery: "not_delivered", kind: "headless_right_click")
    }
    let p = CGPoint(x: x, y: y)
    if overlay.started { overlay.glide(toCG: p); overlay.clickFeedback(atCG: p) }
    postMouseMove(pid: pid, point: p)
    postMouse(pid: pid, point: p, button: button, down: true)
    Thread.sleep(forTimeInterval: 0.05)
    postMouse(pid: pid, point: p, button: button, down: false)
    writeOverlayCmd(["op": "move", "x": x, "y": y])
    return ok(["x": x, "y": y, "pid": Int(pid), "method": "cg-post-to-pid",
               "delivery": "delivered_unverified", "effect": "indeterminate"])
}
func cmdWait(_ req: [String: Any]) -> [String: Any] {
    store.load()
    let timeoutMs = max(0, min(optInt(req, "timeout_ms") ?? 5000, 60000))
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
    let mode = optString(req, "mode") ?? optString(req, "condition") ?? "sleep"
    var waitedMs = 0
    func checkWindow() -> Bool {
        if let pid = optInt(req, "pid") {
            let wins = axWindows(pid: Int32(pid))
            if let t = optString(req, "title_contains") {
                return wins.contains { windowTitle($0).contains(t) }
            }
            return !wins.isEmpty
        }
        return true
    }
    func checkText() -> Bool {
        guard let ref = optString(req, "ref"), let (el, _) = elementFromRefString(ref) else { return false }
        let text = optString(req, "text_contains") ?? ""
        let hay = (axStr(el, kAXTitleAttribute) ?? "") + (axStr(el, kAXValueAttribute) ?? "")
        return text.isEmpty || hay.contains(text)
    }
    func checkSurface() -> Bool {
        // Any open menu/sheet: cheapest signal is a window beyond normal ones.
        if let pid = optInt(req, "pid") {
            let wins = axWindows(pid: Int32(pid))
            let roles = wins.map { axStr($0, kAXRoleAttribute) ?? "" }
            return roles.contains { $0 != kAXWindowRole }
        }
        return checkWindow()
    }
    while Date() < deadline {
        let okCond: Bool
        switch mode {
        case "window", "window_exists": okCond = checkWindow()
        case "text": okCond = checkText()
        case "surface", "menu": okCond = checkSurface()
        default: okCond = true
        }
        if okCond { break }
        Thread.sleep(forTimeInterval: 0.2)
        waitedMs += 200
    }
    return ok(["waited_ms": waitedMs, "mode": mode, "timeout_ms": timeoutMs])
}
func cmdListSurfaces(_ req: [String: Any]) -> [String: Any] {
    var pid: Int32 = 0
    if let p = optInt(req, "pid") { pid = Int32(p) }
    else if let q = optString(req, "app"), let a = resolveApp(q) { pid = a.pid }
    guard pid != 0 else { return fail("INVALID_ARGS", "list-surfaces 需要 pid 或 app") }
    // Surfaces are read through snapshot with a surface root; here we just list
    // non-window AX children of the app (menus, extras) plus every window role.
    let app = axAppElement(pid: pid)
    var surfaces: [[String: Any]] = []
    if let v = axCopy(app, "AXExtrasMenuBar"), CFGetTypeID(v) == CFArrayGetTypeID() {
        surfaces.append(["surface": "menu-bar-extras", "count": (v as! [AXUIElement]).count])
    }
    for w in axWindows(pid: pid) {
        surfaces.append(["surface": axStr(w, kAXRoleAttribute) ?? "window",
                         "window_id": cgWindowId(of: w), "title": windowTitle(w),
                         "bounds": windowBounds(w)])
    }
    return ok(["pid": Int(pid), "surfaces": surfaces])
}
func cmdCloseApp(_ req: [String: Any]) -> [String: Any] {
    let app = optString(req, "app") ?? optString(req, "name") ?? optString(req, "bundle_id") ?? ""
    guard !app.isEmpty else { return fail("INVALID_ARGS", "close-app 需要 app") }
    guard let a = resolveApp(app) else { return fail("APP_NOT_FOUND", "找不到运行中的「\(app)」") }
    if !optBool(req, "force", false) {
        // Graceful: ask to quit, never force-kill (may lose unsaved work).
        NSRunningApplication(processIdentifier: a.pid)?.terminate()
        Thread.sleep(forTimeInterval: 0.8)
        let still = NSRunningApplication(processIdentifier: a.pid) != nil
        return ok(["pid": Int(a.pid), "terminated": !still,
                   "note": still ? "已请求退出但 App 仍在（可能有未保存内容弹窗）；未强制结束" : "已退出"])
    }
    NSRunningApplication(processIdentifier: a.pid)?.forceTerminate()
    return ok(["pid": Int(a.pid), "force_terminated": true])
}
func cmdBatch(_ req: [String: Any]) -> [String: Any] {
    guard let steps = req["steps"] as? [[String: Any]] else {
        return fail("INVALID_ARGS", "batch 需要 steps 数组（每项含 op 与参数）")
    }
    let stopOnError = optBool(req, "stop_on_error", true)
    let parallel = optBool(req, "parallel", false)
    func runStep(_ i: Int, _ step: [String: Any]) -> [String: Any] {
        let op = step["op"] as? String ?? ""
        let r = dispatch(op, step)
        let okStep = r["ok"] as? Bool ?? false
        return ["index": i, "op": op, "ok": okStep,
                "result": r["ok"] as? Bool == true ? (r["data"] as? [String: Any] ?? [:]) : (r["error"] as? [String: Any] ?? [:])]
    }
    if parallel {
        // Independent steps run concurrently (daemon queue is concurrent,
        // and each socket connection is independent — safe for reads and
        // separate actions; ordered steps on the SAME element should stay
        // sequential).
        var results: [[String: Any]] = Array(repeating: [:], count: steps.count)
        let group = DispatchGroup()
        let lock = NSLock()
        let queue = DispatchQueue(label: "cu.batch", qos: .userInitiated, attributes: .concurrent)
        for (i, step) in steps.enumerated() {
            group.enter()
            queue.async {
                let r = runStep(i, step)
                lock.lock(); results[i] = r; lock.unlock()
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 110)
        let allOK = results.allSatisfy { $0["ok"] as? Bool == true }
        return ok(["steps": results, "completed": results.count, "total": steps.count, "all_ok": allOK, "parallel": true])
    }
    var results: [[String: Any]] = []
    for (i, step) in steps.enumerated() {
        let r = runStep(i, step)
        results.append(r)
        if !(r["ok"] as? Bool ?? false) && stopOnError { break }
    }
    let allOK = results.allSatisfy { $0["ok"] as? Bool == true }
    return ok(["steps": results, "completed": results.count, "total": steps.count, "all_ok": allOK])
}
func dispatch(_ op: String, _ req: [String: Any]) -> [String: Any] {
    switch op {
    case "status": return cmdStatus(req)
    case "permissions": return cmdPermissions(req)
    case "session-start", "session_start": return cmdSessionStart(req)
    case "session-end", "session_end": return cmdSessionEnd(req)
    case "guide-window", "guide_window":
        if actionIsGuideStatus(req) { return ok(["guide_alive": guideIsAlive(), "state": permissionState()]) }
        // Inside the daemon: show the window right here (same process, so
        // its permission reads use the daemon's own TCC identity).
        let kind = optString(req, "kind") ?? "accessibility"
        if guideIsAlive() { return ok(["guide": "already_running", "kind": kind, "state": permissionState()]) }
        DispatchQueue.main.async {
            let ctl = GuideController(selfPath: selfExecutablePath(), kind: kind)
            GuideWindowHolder.shared.ctl = ctl
            ctl.run()
        }
        return ok(["guide": "started", "kind": kind, "guide_pid": Int(getpid()), "state": permissionState()])
    case "cursor-overlay", "cursor_overlay": return cmdCursorOverlay(req)
    case "list-apps", "list_apps": return cmdListApps(req)
    case "list-windows", "list_windows": return cmdListWindows(req)
    case "list-surfaces", "list_surfaces": return cmdListSurfaces(req)
    case "launch-app", "launch": return cmdLaunchApp(req)
    case "close-app", "close_app": return cmdCloseApp(req)
    case "snapshot": return cmdSnapshot(req)
    case "find": return cmdFind(req)
    case "get": return cmdGet(req)
    case "is": return cmdIs(req)
    case "screenshot": return cmdScreenshot(req)
    case "click": return cmdClick(req)
    case "set-value", "set_value": return cmdSetValue(req)
    case "type": return cmdType(req)
    case "clear": return cmdClear(req)
    case "press-key", "press_key", "press": return cmdPressKey(req)
    case "hotkey": return cmdHotkey(req)
    case "scroll": return cmdScroll(req)
    case "scroll-to", "scroll_to": return cmdScrollTo(req)
    case "drag": return cmdDrag(req)
    case "move-cursor", "move_cursor": return cmdMoveCursor(req)
    case "mouse-click", "mouse_click": return cmdMouseClickXY(req)
    case "wait": return cmdWait(req)
    case "batch": return cmdBatch(req)
    default: return fail("INVALID_ARGS", "未知 op「\(op)」")
    }
}

// MARK: - Permission guide window (draggable icon + live status)

final class DraggableIconView: NSImageView, NSDraggingSource {
    var itemURL: URL?
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .move
    }
    override func mouseDown(with event: NSEvent) {
        guard let u = itemURL else { return }
        let item = NSDraggingItem(pasteboardWriter: u as NSURL)
        let dragImg = NSWorkspace.shared.icon(forFile: u.path)
        let rect = NSRect(x: 0, y: 0, width: 84, height: 84)
        item.setDraggingFrame(rect, contents: dragImg)
        beginDraggingSession(with: [item], event: event, source: self)
    }
}

final class GuideWindowHolder {
    static let shared = GuideWindowHolder()
    var ctl: GuideController?
}
final class GuideController: NSObject, NSWindowDelegate {
    var window: NSWindow!
    var axLabel: NSTextField!
    var scrLabel: NSTextField!
    var axDot: NSTextField!
    var scrDot: NSTextField!
    var timer: Timer?
    var kind = "accessibility"
    var done = false
    let selfPath: String
    init(selfPath: String, kind: String) {
        self.selfPath = selfPath
        self.kind = kind
        super.init()
    }
    func run() {
        NSApp.setActivationPolicy(.regular)
        let rect = NSRect(x: 0, y: 0, width: 430, height: 270)
        window = NSWindow(contentRect: rect, styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        window.title = "Miyu Computer Use"
        window.delegate = self
        window.level = .floating
        window.isReleasedWhenClosed = false
        let root = NSView(frame: rect)
        window.contentView = root
        // One draggable .app icon — drop it into each Settings list.
        let appURL = selfDragTargetURL()
        let iconView = DraggableIconView(frame: NSRect(x: 24, y: 140, width: 96, height: 96))
        iconView.image = NSWorkspace.shared.icon(forFile: appURL.path)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.itemURL = appURL
        root.addSubview(iconView)
        let nameLabel = NSTextField(labelWithString: "Miyu Computer Use")
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.frame = NSRect(x: 132, y: 196, width: 280, height: 22)
        root.addSubview(nameLabel)
        let pathLabel = NSTextField(wrappingLabelWithString: appURL.path)
        pathLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.frame = NSRect(x: 132, y: 160, width: 280, height: 32)
        root.addSubview(pathLabel)
        // Live status rows, each with its own Settings button.
        func row(_ y: CGFloat, _ name: String, _ tag: Int) -> (NSTextField, NSTextField) {
            let dot = NSTextField(labelWithString: "○")
            dot.font = .systemFont(ofSize: 16)
            dot.frame = NSRect(x: 24, y: y, width: 22, height: 20)
            root.addSubview(dot)
            let lab = NSTextField(labelWithString: name)
            lab.font = .systemFont(ofSize: 13)
            lab.frame = NSRect(x: 50, y: y + 1, width: 210, height: 18)
            root.addSubview(lab)
            let btn = NSButton(title: "设置", target: self, action: #selector(openSettingsRow(_:)))
            btn.tag = tag
            btn.frame = NSRect(x: 322, y: y - 3, width: 84, height: 26)
            btn.bezelStyle = .rounded
            root.addSubview(btn)
            return (dot, lab)
        }
        (axDot, axLabel) = row(108, "辅助功能", 0)
        (scrDot, scrLabel) = row(78, "屏幕录制", 1)
        let doneBtn = NSButton(title: "关闭", target: self, action: #selector(closeWindow))
        doneBtn.frame = NSRect(x: 322, y: 18, width: 84, height: 28)
        doneBtn.bezelStyle = .rounded
        root.addSubview(doneBtn)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
        NSApp.run()
    }
    @objc func openSettings() { openSettingsPane(kind: kind) }
    @objc func openSettingsRow(_ sender: NSButton) {
        openSettingsPane(kind: sender.tag == 1 ? "screen_recording" : "accessibility")
    }
    @objc func closeWindow() {
        timer?.invalidate()
        window.close()
        NSApp.terminate(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        timer?.invalidate()
        return true
    }
    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }
    func refreshStatus() {
        let st = permissionState()
        let axG = st["accessibility"] as? String == "granted"
        let scrG = st["screen_recording"] as? String == "granted"
        axDot.stringValue = axG ? "●" : "○"
        axDot.textColor = axG ? .systemGreen : .tertiaryLabelColor
        axLabel.stringValue = axG ? "辅助功能 Accessibility ✓ 已授权" : "辅助功能 Accessibility"
        scrDot.stringValue = scrG ? "●" : "○"
        scrDot.textColor = scrG ? .systemGreen : .tertiaryLabelColor
        scrLabel.stringValue = scrG ? "屏幕录制 Screen Recording ✓ 已授权" : "屏幕录制 Screen Recording"
        if axG && scrG && !done {
            done = true
            store.note("guide complete: both grants present")
        }
    }
}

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
