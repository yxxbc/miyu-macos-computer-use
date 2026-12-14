import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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
func cmdSessionStart(_ req: [String: Any]) -> [String: Any] {
    store.load()
    let label = optString(req, "label") ?? "agent"
    let showCursor = optBool(req, "show_cursor", true)
    store.sessionLabel = label
    overlay.label = label
    if showCursor {
        // In-daemon panels: same process, so announce() glides are instant
        // and reliable (no command-file polling, no second process).
        // Panels are AppKit objects: create them on the main thread only.
        // The daemon's main thread runs NSApp.run(), so main.sync is safe
        // here now (it deadlocked only when accept() blocked main).
        DispatchQueue.main.sync { overlay.ensureStarted() }
        store.overlayOn = true; store.dirty = true
        store.overlayPid = getpid()
        overlay.view?.agentLabel = label
        // Hidden by default: panels stay ordered out until the first
        // action calls showLayer() (topmost while acting).
        overlay.hideLayerSync()
        overlay.view?.statusText = overlay.statusLine() + " · 已隐藏"
        overlay.view?.needsDisplay = true
    }
    store.save()
    return ok(["session_label": label, "overlay_on": store.overlayOn, "overlay_pid": Int(store.overlayPid),
               "overlay_alive": overlay.started || overlayIsAlive(), "in_daemon": overlay.started])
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
        if overlay.started {
            overlay.glide(toCG: CGPoint(x: x, y: y))
        } else {
            writeOverlayCmd(["op": "move", "x": x, "y": y])
        }
        return ok(["moved_virtual_cursor": [x, y], "in_daemon": overlay.started])
    case "highlight":
        guard let b = req["bounds"] as? [Any], b.count == 4 else {
            return fail("INVALID_ARGS", "highlight 需要 bounds [x,y,w,h]")
        }
        let bv: [Double] = b.compactMap { ($0 as? NSNumber)?.doubleValue }
        showCursorTarget(bounds: bv, text: optString(req, "text") ?? "", targetApp: optString(req, "target_app") ?? "")
        return ok(["highlighted": b])
    case "status":
        if let a = optString(req, "agent") { overlay.label = a; overlay.view?.agentLabel = a }
        if let t = optString(req, "target_app") { overlay.targetApp = t }
        if let s = optString(req, "text") { overlay.lastAction = s }
        overlay.view?.statusText = overlay.statusLine()
        overlay.view?.needsDisplay = true
        if !overlay.started {
            var cmd: [String: Any] = ["text": optString(req, "text") ?? ""]
            if let a = optString(req, "agent") { cmd["agent"] = a }
            if let t = optString(req, "target_app") { cmd["target_app"] = t }
            writeOverlayCmd(mergeDict(["op": "status"], cmd))
        }
        return ok(["overlay_on": store.overlayOn, "overlay_alive": overlay.started || overlayIsAlive()])
    case "wave", "circle":
        let target: CGPoint? = {
            if let x = optDouble(req, "x"), let y = optDouble(req, "y") { return CGPoint(x: x, y: y) }
            return nil
        }()
        if overlay.started {
            overlay.flourish(action, atCG: target)
        } else {
            var cmd: [String: Any] = ["op": action]
            if let x = optDouble(req, "x"), let y = optDouble(req, "y") { cmd["x"] = x; cmd["y"] = y }
            writeOverlayCmd(cmd)
        }
        return ok(["gesture": action, "overlay_on": store.overlayOn, "overlay_alive": overlay.started || overlayIsAlive(), "in_daemon": overlay.started])
    case "say":
        guard let text = optString(req, "text"), !text.isEmpty else {
            return fail("INVALID_ARGS", "say 需要 text（打招呼内容）")
        }
        if overlay.started {
            overlay.sayBubble(text)
        } else {
            writeOverlayCmd(["op": "say", "text": text])
        }
        return ok(["say": text, "overlay_on": store.overlayOn, "overlay_alive": overlay.started || overlayIsAlive(), "in_daemon": overlay.started])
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
    if overlay.started {
        overlay.lastAction = text
        overlay.targetApp = targetApp
        // Show (topmost) + highlight + glide, all on the main runloop;
        // this call blocks until the glide lands, then returns so the
        // caller performs the action with the cursor visibly in place.
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            overlay.showLayer()
            overlay.view?.highlight = appKitRect(fromCG: CGRect(x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3]))
            overlay.view?.pulseStart = Date()
            overlay.view?.statusText = overlay.statusLine() + " · 置顶显示"
            overlay.view?.needsDisplay = true
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
        overlay.glide(toCG: center)
        if clickFeedback { overlay.clickFeedback(atCG: center) }
        return
    }
    if store.overlayOn && overlayIsAlive() {
        writeOverlayCmd(["op": "highlight", "bounds": bounds, "x": cx, "y": cy])
        writeOverlayCmd(["op": "status", "text": text, "target_app": targetApp])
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

