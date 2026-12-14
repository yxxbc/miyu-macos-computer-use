import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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

