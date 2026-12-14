import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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

