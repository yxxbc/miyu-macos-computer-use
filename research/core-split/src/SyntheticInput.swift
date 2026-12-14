import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Synthetic input (post-to-pid, no real cursor move)

func postMouse(pid: Int32, point: CGPoint, button: CGMouseButton, down: Bool, clickState: Int = 1) {
    let type: CGEventType = down ? (button == .right ? .rightMouseDown : (button == .center ? .otherMouseDown : .leftMouseDown))
                                 : (button == .right ? .rightMouseUp : (button == .center ? .otherMouseUp : .leftMouseUp))
    guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
    ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
    ev.postToPid(pid_t(pid))
}
func postMouseMove(pid: Int32, point: CGPoint) {
    guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
    ev.postToPid(pid_t(pid))
}
func postKey(pid: Int32, keyCode: CGKeyCode, down: Bool, flags: CGEventFlags = []) {
    guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down) else { return }
    ev.flags = flags
    ev.postToPid(pid_t(pid))
}
func postChars(pid: Int32, text: String, flags: CGEventFlags = []) {
    for ch in text.unicodeScalars {
        var u = [UniChar(ch.value)]
        guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { continue }
        ev.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
        ev.flags = flags
        ev.postToPid(pid_t(pid))
        guard let ev2 = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { continue }
        ev2.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
        ev2.flags = flags
        ev2.postToPid(pid_t(pid))
    }
}
let keyMap: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "escape": 53, "esc": 53, "tab": 48, "space": 49,
    "delete": 51, "backspace": 51, "forwarddelete": 117,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
    "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34, "j": 38,
    "k": 40, "l": 37, "m": 46, "n": 45, "o": 31, "p": 35, "q": 12, "r": 15, "s": 1,
    "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
    "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    ",": 43, ".": 47, "/": 44, "\\": 42, ";": 41, "'": 39, "[": 33, "]": 30, "-": 27, "=": 24, "`": 50,
]
func parseKeyCombo(_ s: String) -> (CGKeyCode?, CGEventFlags) {
    var flags: CGEventFlags = []
    var keyName = ""
    for raw in s.lowercased().split(separator: "+") {
        let p = String(raw).trimmingCharacters(in: .whitespaces)
        switch p {
        case "cmd", "command", "⌘": flags.insert(.maskCommand)
        case "ctrl", "control", "⌃": flags.insert(.maskControl)
        case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
        case "shift", "⇧": flags.insert(.maskShift)
        default: keyName = p
        }
    }
    if keyName.isEmpty { return (nil, flags) }
    if let code = keyMap[keyName] { return (code, flags) }
    // Single character fallback.
    if keyName.count == 1, let first = keyName.first {
        let c = String(first)
        if let code = keyMap[c] { return (code, flags) }
    }
    return (nil, flags)
}
func flagsFor(_ mods: [String]) -> CGEventFlags {
    var f: CGEventFlags = []
    for m in mods {
        switch m.lowercased() {
        case "cmd", "command": f.insert(.maskCommand)
        case "ctrl", "control": f.insert(.maskControl)
        case "alt", "option": f.insert(.maskAlternate)
        case "shift": f.insert(.maskShift)
        default: break
        }
    }
    return f
}

