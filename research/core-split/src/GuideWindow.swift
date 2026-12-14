import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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

