import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Status pill (top-left of this screen): agent, current action,
        // and the pinned/hidden state — so the owner always knows what
        // the agent is doing and whether the layer is showing.
        if !statusText.isEmpty {
            let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                                       .foregroundColor: NSColor.white]
            let sz = (statusText as NSString).size(withAttributes: attr)
            let br = CGRect(x: 14, y: 14, width: sz.width + 22, height: sz.height + 14)
            let bp = NSBezierPath(roundedRect: br, xRadius: 9, yRadius: 9)
            NSColor(calibratedRed: 0.10, green: 0.10, blue: 0.13, alpha: 0.88).setFill()
            bp.fill()
            (statusText as NSString).draw(at: CGPoint(x: br.minX + 11, y: br.minY + 7), withAttributes: attr)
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
        // Virtual cursor: standard macOS arrow (tip at top-left, tail down-
        // right), accent fill with a white halo so it reads over any UI.
        let p = cursorPos
        let arrow: [CGPoint] = [CGPoint(x: p.x, y: p.y),
                                CGPoint(x: p.x, y: p.y - 24),
                                CGPoint(x: p.x + 6, y: p.y - 18),
                                CGPoint(x: p.x + 11, y: p.y - 11),
                                CGPoint(x: p.x + 7, y: p.y - 11),
                                CGPoint(x: p.x + 10, y: p.y - 4),
                                CGPoint(x: p.x + 3, y: p.y - 6),
                                CGPoint(x: p.x, y: p.y)]
        ctx.beginPath()
        ctx.move(to: arrow[0])
        for pt in arrow.dropFirst() { ctx.addLine(to: pt) }
        ctx.closePath()
        ctx.setFillColor(CGColor.white)
        ctx.fillPath()
        ctx.setStrokeColor(CGColor(red: 0.16, green: 0.52, blue: 1.0, alpha: 1))
        ctx.setLineWidth(2.8)
        ctx.strokePath()
        ctx.setFillColor(CGColor(red: 0.16, green: 0.52, blue: 1.0, alpha: 1))
        ctx.fillPath()
        // Greeting flourish: wave (side-to-side wiggle) / circle (loop
        // around the target). Drawn as a trail so it reads as a wave.
        if !gesture.isEmpty {
            let gt = Date().timeIntervalSince(gestureStart)
            let dur = gesture == "wave" ? 1.6 : 1.4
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
    init(screenFrame: CGRect) {
        // The view MUST fill the panel frame (it was created zero-sized
        // before, clipping every drawing to a point at the origin).
        view = OverlayView(frame: NSRect(origin: .zero, size: screenFrame.size))
        super.init(contentRect: screenFrame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        contentView = view
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = false
    }
}
func cgTopLeftToAppKit(_ p: CGPoint, screen: NSScreen) -> CGPoint {
    let mainH = NSScreen.main?.frame.height ?? 0
    return CGPoint(x: p.x - screen.frame.origin.x + screen.frame.origin.x,
                   y: mainH - p.y - screen.frame.origin.y)
}
func appKitPoint(fromCG p: CGPoint) -> CGPoint {
    let mainH = NSScreen.main?.frame.height ?? 0
    // Screen frames in AppKit already use bottom-left global coords; CG uses top-left.
    return CGPoint(x: p.x, y: mainH - p.y)
}
func appKitRect(fromCG r: CGRect) -> CGRect {
    let mainH = NSScreen.main?.frame.height ?? 0
    return CGRect(x: r.origin.x, y: mainH - r.origin.y - r.height, width: r.width, height: r.height)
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

    func start() {
        NSApplication.shared.setActivationPolicy(.accessory)
        for screen in NSScreen.screens {
            let panel = OverlayPanel(screenFrame: screen.frame)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        // Ease the virtual cursor toward the real cursor? No: it moves only to
        // announced targets, so the user always sees *agent* intent.
        let v = view
        v?.statusText = "ready"
        // Global Esc / user-input watch -> mark paused in state file.
        let escMon = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            self?.handleGlobalKey(ev)
        }
        if let m = escMon { monitors.append(m) }
        let mouseMon = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] _ in
            self?.noteUserInput()
        }
        if let m = mouseMon { monitors.append(m) }
        // Poll command file for cursor/status updates (written by one-shot CLIs).
        Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            self?.pollCommand()
        }
        store.note("overlay daemon started pid=\(getpid()) screens=\(panels.count)")
        NSApp.run()
        running = false
    }
    func stop() {
        for p in panels { p.orderOut(nil); p.close() }
        panels.removeAll()
        NSApp.terminate(nil)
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
                animateCursor(toCG: CGPoint(x: x, y: y))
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
                animateCursor(toCG: CGPoint(x: x, y: y))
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
                animateCursor(toCG: CGPoint(x: x, y: y))
            }
            view?.gesture = op
            view?.gestureStart = Date()
            view?.gestureCenter = view?.cursorPos ?? .zero
            // Redraw a few times per second while the flourish plays.
            for step in 0..<28 {
                view?.needsDisplay = true
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.06))
                _ = step
            }
            view?.gesture = ""
            view?.needsDisplay = true
        case "say":
            let text = obj["text"] as? String ?? ""
            view?.sayText = text
            view?.sayStart = Date()
            view?.sayDur = max(1.2, min(8.0, Double(text.count) * 0.09 + 1.2))
            for _ in 0..<50 {
                view?.needsDisplay = true
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.06))
            }
            view?.sayText = ""
            view?.needsDisplay = true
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
        guard let v = view else { return }
        let dest = appKitPoint(fromCG: target)
        let start = v.cursorPos
        let steps = 14
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = 1 - pow(1 - t, 3)   // easeOutCubic
            v.cursorPos = CGPoint(x: start.x + (dest.x - start.x) * CGFloat(e),
                                  y: start.y + (dest.y - start.y) * CGFloat(e))
            v.needsDisplay = true
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(1.0 / 60.0))
        }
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

