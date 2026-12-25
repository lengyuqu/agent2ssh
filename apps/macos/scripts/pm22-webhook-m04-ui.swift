import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// M04 / F57 real-window AX driver. Operates only on the isolated app instance
// passed by PID and writes redacted AX snapshots (never raw targets, secrets,
// request bodies or commands).
//
// Usage:
//   swift pm22-webhook-m04-ui.swift <pid> <step> <evidence-dir> <receiver-url> <secret>

let args = CommandLine.arguments
guard args.count == 6, let pid = Int32(args[1]) else {
    fputs("usage: pm22-webhook-m04-ui.swift <pid> <step> <evidence-dir> <receiver-url> <secret>\n", stderr)
    exit(2)
}
let step = args[2]
let evidenceDir = URL(fileURLWithPath: args[3], isDirectory: true)
let receiverURL = args[4]
let secret = args[5]
try? FileManager.default.createDirectory(at: evidenceDir, withIntermediateDirectories: true)

let app = AXUIElementCreateApplication(pid)
let nsApp = NSRunningApplication(processIdentifier: pid)

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func walk(_ element: AXUIElement, depth: Int = 0, _ visit: (AXUIElement) -> Void) {
    visit(element)
    guard depth < 40 else { return }
    for child in children(element) { walk(child, depth: depth + 1, visit) }
}

func find(_ condition: (AXUIElement) -> Bool, timeout: TimeInterval = 15) -> AXUIElement? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        var found: AXUIElement?
        walk(app) { if found == nil && condition($0) { found = $0 } }
        if let found { return found }
        Thread.sleep(forTimeInterval: 0.15)
    }
    return nil
}

func byID(_ id: String, timeout: TimeInterval = 15) -> AXUIElement {
    guard let element = find({ string($0, kAXIdentifierAttribute) == id }, timeout: timeout) else {
        dumpSnapshot("missing-\(step)")
        fputs("Missing AX element: \(id)\n", stderr)
        exit(1)
    }
    return element
}

func redact(_ text: String) -> String {
    var value = text
    if !secret.isEmpty { value = value.replacingOccurrences(of: secret, with: "<REDACTED_SECRET>") }
    if !receiverURL.isEmpty { value = value.replacingOccurrences(of: receiverURL, with: "<REDACTED_TARGET>") }
    value = value.replacingOccurrences(of: #"https?://127\.0\.0\.1:[0-9]+/[^\s，。；）)]+"#,
                                       with: "<REDACTED_TARGET>", options: .regularExpression)
    return value
}

func snapshot() -> [[String: Any]] {
    var rows: [[String: Any]] = []
    walk(app) { element in
        let id = string(element, kAXIdentifierAttribute)
        guard id.hasPrefix("webhook-") || id.hasPrefix("settings-nav-") else { return }
        let value = string(element, kAXValueAttribute)
        let title = string(element, kAXTitleAttribute)
        let desc = string(element, kAXDescriptionAttribute)
        let enabled = attribute(element, kAXEnabledAttribute) as? Bool
        rows.append([
            "id": id,
            "role": string(element, kAXRoleAttribute),
            "value": redact(value),
            "title": redact(title),
            "description": redact(desc),
            "enabled": enabled ?? true,
        ])
    }
    return rows
}

func dumpSnapshot(_ name: String) {
    let data = try! JSONSerialization.data(withJSONObject: [
        "step": name,
        "pid": pid,
        "elements": snapshot(),
    ], options: [.prettyPrinted, .sortedKeys])
    let path = evidenceDir.appendingPathComponent("ax-\(name).json")
    try! data.write(to: path)
    print("AX_SNAPSHOT \(path.path) (\(snapshot().count) elements)")
}

func fail(_ message: String) -> Never {
    dumpSnapshot("failed-\(step)")
    fputs("FAIL \(step): \(redact(message))\n", stderr)
    exit(1)
}

func press(_ element: AXUIElement) {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard result == .success else { fail("AXPress failed \(result.rawValue)") }
    Thread.sleep(forTimeInterval: 0.35)
}

func setValue(_ element: AXUIElement, _ value: String) {
    guard AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        fail("Unable to focus field")
    }
    let selectDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
    selectDown?.flags = .maskCommand
    selectDown?.postToPid(pid)
    let selectUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
    selectUp?.flags = .maskCommand
    selectUp?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.08)
    var units = Array(value.utf16)
    let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
    down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    down?.postToPid(pid)
    CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.15)
}

func pressCommandComma() {
    let down = CGEvent(keyboardEventSource: nil, virtualKey: 43, keyDown: true)
    down?.flags = .maskCommand
    down?.postToPid(pid)
    let up = CGEvent(keyboardEventSource: nil, virtualKey: 43, keyDown: false)
    up?.flags = .maskCommand
    up?.postToPid(pid)
}

func textOf(_ id: String) -> String {
    let element = byID(id)
    let value = string(element, kAXValueAttribute)
    let title = string(element, kAXTitleAttribute)
    return redact(value.isEmpty ? title : value)
}

func waitText(_ id: String, contains needle: String, timeout: TimeInterval = 20) -> String {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let current = textOf(id)
        if current.contains(needle) { return current }
        Thread.sleep(forTimeInterval: 0.15)
    }
    fail("\(id) did not contain \(needle); last=\(textOf(id))")
}

guard AXIsProcessTrusted() else {
    fputs("Accessibility authorization is required for the M04 UI driver.\n", stderr)
    exit(3)
}
_ = nsApp?.activate(options: [.activateAllWindows])

switch step {
case "open-settings":
    pressCommandComma()
    var row = byID("settings-nav-notifications")
    for _ in 0..<6 {
        if string(row, kAXRoleAttribute) == kAXRowRole { break }
        guard let parent = attribute(row, kAXParentAttribute) else { break }
        row = parent as! AXUIElement
    }
    _ = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    Thread.sleep(forTimeInterval: 0.6)
    _ = byID("webhook-url")
    dumpSnapshot("open-settings")

case "empty-state":
    _ = byID("webhook-url")
    dumpSnapshot("empty-state")

case "fill-and-save":
    setValue(byID("webhook-url"), receiverURL)
    setValue(byID("webhook-secret"), secret)
    for id in ["approval_required", "exec_completed", "exec_blocked", "anomaly_detected", "diagnostic_error"] {
        let toggle = byID("webhook-event-\(id)")
        if (attribute(toggle, kAXValueAttribute) as? Bool) != true {
            press(toggle)
        }
    }
    _ = waitText("webhook-dirty", contains: "草稿")
    press(byID("webhook-save"))
    _ = waitText("webhook-notice", contains: "已保存并已回读")
    dumpSnapshot("fill-and-save")

case "test-cancel":
    press(byID("webhook-test"))
    press(byID("webhook-test-cancel"))
    dumpSnapshot("test-cancel")

case "test-confirm":
    press(byID("webhook-test"))
    let confirm = byID("webhook-test-confirm", timeout: 8)
    dumpSnapshot("test-dialog")
    press(confirm)
    _ = waitText("webhook-test-result", contains: "本次测试结果：")
    dumpSnapshot("test-confirm")

case "wait-test-success":
    _ = waitText("webhook-test-result", contains: "成功：接收端返回 HTTP 200")
    dumpSnapshot("wait-test-success")

case "wait-business-success":
    _ = waitText("webhook-business-result", contains: "成功：接收端返回 HTTP 200")
    dumpSnapshot("wait-business-success")

case "dirty-test":
    setValue(byID("webhook-url"), receiverURL + "-draft")
    _ = waitText("webhook-dirty", contains: "草稿")
    press(byID("webhook-test"))
    _ = waitText("webhook-test-result", contains: "草稿已修改但尚未保存")
    dumpSnapshot("dirty-test")

case "discard-draft":
    press(byID("webhook-refresh"))
    Thread.sleep(forTimeInterval: 1.0)
    dumpSnapshot("discard-draft")

case "wait-config-changed":
    _ = waitText("webhook-test-result", contains: "配置已被他端更改")
    dumpSnapshot("wait-config-changed")

case "wait-reject":
    _ = waitText("webhook-test-result", contains: "失败：接收端返回 HTTP 503")
    dumpSnapshot("wait-reject")

case "wait-drop":
    _ = waitText("webhook-test-result", contains: "结果未知")
    dumpSnapshot("wait-drop")

case "old-capability":
    _ = byID("webhook-capability", timeout: 10)
    dumpSnapshot("old-capability")

case "snapshot":
    dumpSnapshot(step)

default:
    fail("unknown step \(step)")
}
print("PASS \(step)")
