import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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

