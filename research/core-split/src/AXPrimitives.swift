import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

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

