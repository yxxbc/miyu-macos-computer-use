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

