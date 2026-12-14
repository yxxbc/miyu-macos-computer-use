// Overlay prototype: minimal standalone NSPanel virtual cursor.
// Differences from package (native/main.swift OverlayDaemon):
//  1. Dedicated process, main thread runs NSApp.run() from the start.
//     Animation via CVDisplayLink + Timer (no nested RunLoop.main.run pumping
//     from request threads, no DispatchSemaphore waits on main).
//  2. Panel ordered front IMMEDIATELY after creation (no hidden-by-default
//     + showLayer state machine, no 2.5s auto-hide timer).
//  3. backingStoreType=.buffered, frame set explicitly, contentView sized
//     to panel; layer-backed view (wantsLayer) for compositing reliability.
//  4. sharingType=.readOnly explicitly (default is readOnly; spelled out so
//     ScreenCaptureKit / screencapture include it).
//  5. Level .statusBar same as package, but also tries .screenSaver if env
//     OVERLAY_LEVEL=screenSaver (test A/B).
//  6. Animation timeline is a single state machine driven by display link:
//     glide(0-1.2s) -> wave(1.2-2.8s) -> say「主人好」typewriter(2.8-5.5s) -> hold.
//     Auto-exits after OVERLAY_HOLD seconds (default 12) or on --hold.
//  7. Self-screenshot: at t=say midpoint, captures display via
//     SCScreenshotManager (same API as package) AND via CGWindowListCreateImage
//     fallback, saves PNGs next to the binary / in screenshots/ dir given by
//     env OVERLAY_SHOT_DIR. Also logs panel state (isVisible, windowNumber,
//     frame, level, alpha) at each phase.
import AppKit
import ApplicationServices
import ScreenCaptureKit
import QuartzCore

func log(_ s: String) {
    let line = "[overlay-proto \(ISO8601DateFormatter().string(from: Date())) pid=\(getpid())] \(s)"
    print(line)
    fflush(stdout)
    if let d = ProcessInfo.processInfo.environment["OVERLAY_LOG"] {
        if let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: d)) {
            _ = try? h.seekToEnd(); h.write(Data((line + "\n").utf8)); h.closeFile()
        } else {
            try? (line + "\n").write(toFile: d, atomically: false, encoding: .utf8)
        }
    }
}

let env = ProcessInfo.processInfo.environment
let holdSeconds: Double = (env["OVERLAY_HOLD"].flatMap(Double.init)) ?? 14.0
let shotDir = env["OVERLAY_SHOT_DIR"] ?? ""
let levelName = env["OVERLAY_LEVEL"] ?? "statusBar"

final class ProtoView: NSView {
    var cursorPos = CGPoint(x: 120, y: 120) // AppKit coords (bottom-left origin), in view space
    var statusText = "overlay-prototype"
    var sayText = ""
    var sayStart: Date? = nil
    var sayDur: Double = 0
    var gestureStart: Date? = nil
    var phase = "idle"

    override var isFlipped: Bool { false } // AppKit coords, matches package

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { log("draw: no cgContext"); return }
        // status pill top-left (AppKit y-up: top-left of screen = high y)
        let pillAttr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
        let pillText = "原型 · \(phase) · \(statusText)"
        let sz = (pillText as NSString).size(withAttributes: pillAttr)
        let h = bounds.height
        let br = CGRect(x: 14, y: h - sz.height - 28, width: sz.width + 22, height: sz.height + 14)
        NSColor(calibratedRed: 0.10, green: 0.10, blue: 0.13, alpha: 0.92).setFill()
        NSBezierPath(roundedRect: br, xRadius: 9, yRadius: 9).fill()
        (pillText as NSString).draw(at: CGPoint(x: br.minX + 11, y: br.minY + 7), withAttributes: pillAttr)

        // arrow cursor (same geometry as package, larger for visibility: 1.6x)
        let p = cursorPos
        let s: CGFloat = 1.6
        let pts: [(CGFloat, CGFloat)] = [(0,0),(0,-24),(6,-18),(11,-11),(7,-11),(10,-4),(3,-6),(0,0)]
        ctx.beginPath()
        for (i, q) in pts.enumerated() {
            let pt = CGPoint(x: p.x + q.0 * s, y: p.y + q.1 * s)
            if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
        }
        ctx.closePath()
        ctx.setFillColor(CGColor.white); ctx.fillPath()
        ctx.setStrokeColor(CGColor(red: 0.16, green: 0.52, blue: 1.0, alpha: 1)); ctx.setLineWidth(2.8 * s); ctx.strokePath()
        ctx.setFillColor(CGColor(red: 0.16, green: 0.52, blue: 1.0, alpha: 1)); ctx.fillPath()

        // wave trail
        if let gs = gestureStart {
            let gt = Date().timeIntervalSince(gs)
            if gt < 1.6 {
                let prog = CGFloat(gt / 1.6)
                let alpha = CGFloat(1.0 - Double(prog))
                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.62, blue: 0.15, alpha: alpha))
                ctx.setLineWidth(4); ctx.setLineCap(.round)
                let path = CGMutablePath()
                for i in 0...24 {
                    let t = CGFloat(i) / 24.0
                    let ph = t * .pi * 4 - prog * .pi * 4
                    let pt = CGPoint(x: p.x + 40 + t * 90, y: p.y - 20 + 12 * sin(ph))
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                ctx.addPath(path); ctx.strokePath()
            }
        }
        // say bubble typewriter
        if !sayText.isEmpty, let ss = sayStart, sayDur > 0 {
            let st = Date().timeIntervalSince(ss)
            if st < sayDur {
                let chars = max(1, Int(Double(sayText.count) * min(1.0, st / 0.6)))
                let shown = String(sayText.prefix(chars))
                let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white]
                let bsz = (shown as NSString).size(withAttributes: attr)
                let rect = CGRect(x: p.x + 20, y: p.y + 16, width: bsz.width + 20, height: bsz.height + 12)
                NSColor(calibratedRed: 0.13, green: 0.13, blue: 0.16, alpha: 0.94).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()
                (shown as NSString).draw(at: CGPoint(x: rect.minX + 10, y: rect.minY + 6), withAttributes: attr)
            }
        }
    }
}

final class ProtoPanel: NSPanel {
    let view: ProtoView
    init(screenFrame: CGRect) {
        view = ProtoView(frame: NSRect(origin: .zero, size: screenFrame.size))
        view.wantsLayer = true
        super.init(contentRect: screenFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = view
        view.frame = NSRect(origin: .zero, size: screenFrame.size)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = (levelName == "screenSaver") ? .screenSaver : .statusBar
        sharingType = .readOnly
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = false
        alphaValue = 1.0
    }
}

final class Controller: NSObject {
    var panel: ProtoPanel!
    var view: ProtoView!
    var startTime = Date()
    var target = CGPoint.zero
    var glideFrom = CGPoint.zero
    var displayLink: CVDisplayLink?
    var shotDone = false
    var phase = "init"

    func setPhase(_ p: String) {
        if phase != p {
            phase = p; view.phase = p
            log("phase=\(p) cursor=\(view.cursorPos) panelVisible=\(panel.isVisible) winNum=\(panel.windowNumber) frame=\(panel.frame) level=\(panel.level.rawValue) alpha=\(panel.alphaValue)")
        }
    }
    @objc func tickObj() { tick() }
    func tick() {
        let t = Date().timeIntervalSince(startTime)
        if t < 1.2 {
            setPhase("glide→center")
            let prog = min(1.0, t / 1.2)
            let e = 1 - pow(1 - prog, 3)
            view.cursorPos = CGPoint(x: glideFrom.x + (target.x - glideFrom.x) * CGFloat(e),
                                     y: glideFrom.y + (target.y - glideFrom.y) * CGFloat(e))
        } else if t < 2.8 {
            if phase != "wave" {
                setPhase("wave挥手"); view.gestureStart = Date()
                view.cursorPos = target
            }
        } else if t < 10.0 {
            if phase != "say" {
                setPhase("say「主人好」")
                view.sayText = "主人好"
                view.sayStart = Date()
                view.sayDur = 6.0
                view.gestureStart = nil
            }
            if !shotDone && t > 4.4 {
                shotDone = true
                captureShots()
            }
        } else {
            if phase != "hold" { setPhase("hold停留") }
            if !shotDone { shotDone = true; captureShots() }
        }
        view.needsDisplay = true
        if t > holdSeconds {
            log("hold elapsed \(holdSeconds)s, exiting")
            NSApp.terminate(nil)
        }
    }
    func captureShots() {
        log("captureShots: panelVisible=\(panel.isVisible) winNum=\(panel.windowNumber)")
        guard !shotDir.isEmpty else { log("OVERLAY_SHOT_DIR empty, skip"); return }
        try? FileManager.default.createDirectory(atPath: shotDir, withIntermediateDirectories: true)
        // 1) SCScreenshotManager (same as package captureDisplayImage)
        let sem1 = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                log("SC displays=\(content.displays.map{$0.displayID}) windowsTotal=\(content.windows.count) sample=\(content.windows.prefix(5).map{"id=\($0.windowID) app=\($0.owningApplication?.bundleIdentifier ?? "?") title=\($0.title ?? "") frame=\($0.frame)"})")
                let ours = content.windows.filter { $0.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier }
                log("SC ourWindows=\(ours.map{"id=\($0.windowID) frame=\($0.frame) level=\($0.windowLayer)"})")
                guard let disp = content.displays.first else { log("SC no display"); sem1.signal(); return }
                let filter = SCContentFilter(display: disp, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                let scale = NSScreen.main?.backingScaleFactor ?? 2
                cfg.width = Int(CGDisplayBounds(disp.displayID).width * scale)
                cfg.height = Int(CGDisplayBounds(disp.displayID).height * scale)
                cfg.showsCursor = false
                cfg.captureResolution = .best
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                let rep = NSBitmapImageRep(cgImage: img)
                if let data = rep.representation(using: .png, properties: [:]) {
                    let p = (shotDir as NSString).appendingPathComponent("sc-display.png")
                    try? data.write(to: URL(fileURLWithPath: p))
                    log("SC saved \(p) \(img.width)x\(img.height)")
                }
            } catch {
                log("SC error: \(error)")
            }
            sem1.signal()
        }
        _ = sem1.wait(timeout: .now() + 15)
        // 2) CGWindowListCreateImage unavailable on macOS 27 SDK; external
        // `screencapture` CLI is used by test harness instead (see run-test.sh).
        // 3) Window list dump
        if let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            for w in wins.prefix(30) {
                let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
                if owner.contains("OverlayProto") || owner.contains("Miyu") || (w[kCGWindowOwnerPID as String] as? Int) == Int(getpid()) {
                    log("CGwin ours: \(w)")
                }
            }
            log("CGwin totalOnScreen=\(wins.count)")
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
guard let screen = NSScreen.main else { fputs("no main screen\n", stderr); exit(1) }
log("screens=\(NSScreen.screens.map{$0.frame}) main=\(screen.frame) scale=\(screen.backingScaleFactor) bundle=\(Bundle.main.bundleIdentifier ?? "?") exe=\(Bundle.main.executablePath ?? "?")")

let panel = ProtoPanel(screenFrame: screen.frame)
let view = panel.view
let ctl = Controller()
ctl.panel = panel; ctl.view = view
// center in AppKit coords (view space == panel space for main screen at origin 0,0 typically)
let center = CGPoint(x: screen.frame.width / 2, y: screen.frame.height / 2)
ctl.target = center
ctl.glideFrom = view.cursorPos
view.cursorPos = ctl.glideFrom
view.statusText = "原型验证中 · level=\(levelName)"
panel.orderFrontRegardless()
log("orderedFront isVisible=\(panel.isVisible) winNum=\(panel.windowNumber) frame=\(panel.frame) content=\(String(describing: panel.contentView?.frame)) viewFrame=\(view.frame) bounds=\(view.bounds)")

// NSScreen.displayLink (macOS 14+) drives animation on main runloop
// (no nested RunLoop pumping). Target/selector keeps ctl alive via app delegate pattern below.
let link = screen.displayLink(target: ctl, selector: #selector(Controller.tickObj))
link.add(to: RunLoop.main, forMode: .common)
log("displayLink started \(link)")
// Safety timer in case displaylink throttled (background app)
Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in ctl.tick() }

let stayAlive = true
_ = stayAlive
ctl.startTime = Date()
app.run()
log("app.run returned")
