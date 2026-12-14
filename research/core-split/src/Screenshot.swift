import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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

