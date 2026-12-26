import AppKit
import ApplicationServices
import CoreGraphics

guard CommandLine.arguments.count == 3,
      let pid = Int32(CommandLine.arguments[1]),
      AXIsProcessTrusted() else {
    print("Usage: m7-06-approval-ui PID STAGE (requires macOS Accessibility access)")
    exit(2)
}
let stage = CommandLine.arguments[2]
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 3)

func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &result)
    return result
}

func string(_ element: AXUIElement, _ key: String) -> String { value(element, key) as? String ?? "" }

func walk(_ element: AXUIElement, depth: Int = 0, matches: (AXUIElement) -> Bool) -> AXUIElement? {
    if matches(element) { return element }
    guard depth < 35 else { return nil }
    let children = value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    let windows = depth == 0 ? value(element, kAXWindowsAttribute) as? [AXUIElement] ?? [] : []
    for child in children + windows {
        if let found = walk(child, depth: depth + 1, matches: matches) { return found }
    }
    return nil
}

func fail(_ message: String) -> Never {
    print("\(stage): \(message)")
    _ = walk(app) { element in
        let identifier = string(element, kAXIdentifierAttribute)
        if identifier.hasPrefix("approval-policy-") || identifier.hasPrefix("work-")
            || identifier.hasPrefix("settings-nav-") || identifier.hasPrefix("review-tab-") {
            print(string(element, kAXRoleAttribute), identifier, string(element, kAXTitleAttribute),
                  string(element, kAXValueAttribute))
        }
        return false
    }
    exit(1)
}

func eventually(_ label: String, timeout: TimeInterval = 15, _ predicate: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if predicate() { return }
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
    } while Date() < deadline
    fail("Timed out waiting for \(label)")
}

func find(_ id: String) -> AXUIElement? {
    walk(app) { string($0, kAXIdentifierAttribute) == id }
}

func required(_ id: String) -> AXUIElement {
    eventually(id) { find(id) != nil }
    guard let result = find(id) else { fail("Lost \(id)") }
    return result
}

func press(_ element: AXUIElement, mayQuit: Bool = false) {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard result == .success || (mayQuit && result == .cannotComplete) else {
        fail("Could not press \(string(element, kAXIdentifierAttribute)): \(result.rawValue)")
    }
}

func press(_ id: String) { press(required(id)) }

func select(_ id: String) {
    var row = required(id)
    for _ in 0..<8 {
        if string(row, kAXRoleAttribute) == kAXRowRole { break }
        guard let parent = value(row, kAXParentAttribute) else { break }
        row = parent as! AXUIElement
    }
    if AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
        return
    }
    press(row)
}

func key(_ code: CGKeyCode, flags: CGEventFlags = .maskCommand) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.postToPid(pid)
    }
}

func type(_ id: String, _ text: String) {
    let field = required(id)
    guard AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    else { fail("Could not focus \(id)") }
    key(0)
    Thread.sleep(forTimeInterval: 0.08)
    var units = Array(text.utf16)
    let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
    down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    down?.postToPid(pid)
    CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)?.postToPid(pid)
    eventually(id + " value") {
        find(id).map { string($0, kAXValueAttribute) == text } ?? false
    }
}

func containsText(_ element: AXUIElement, _ alternatives: [String]) -> Bool {
    walk(element) { candidate in
        let fields = [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
        return fields.contains { key in alternatives.contains { string(candidate, key).contains($0) } }
    } != nil
}

func checkOrder() {
    for (index, name) in ["M7 policy second", "M7 policy first"].enumerated() {
        let id = "approval-policy-row-\(index)"
        eventually("\(name) in \(id)") { find(id).map { containsText($0, [name]) } ?? false }
    }
}

func openPolicies() {
    if find("settings-nav-review") == nil { key(43) }
    select("settings-nav-review")
    press("review-tab-policies")
    _ = required("approval-policy-row-0")
}

func restore() {
    press("work-recovery-open")
    _ = required("work-recovery-row-approvalPolicy")
    press("work-recovery-restore")
    eventually("unapplied form name") {
        find("approval-policy-name").map { string($0, kAXValueAttribute) == "M7 unapplied synthetic edit" } ?? false
    }
    eventually("unapplied invalid TTL") {
        find("approval-policy-ttl").map { string($0, kAXValueAttribute) == "invalid lifetime" } ?? false
    }
}

func quit(button: String, labels: [String]) {
    // Wait for the recovered Settings sheet to finish its presentation animation.
    Thread.sleep(forTimeInterval: 1.0)
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { fail("lost fixture focus") }
    key(12)
    var confirm: AXUIElement?
    eventually("quit confirmation \(button)") {
        confirm = find(button) ?? walk(app) { element in
            string(element, kAXRoleAttribute) == kAXButtonRole && containsText(element, labels)
        }
        return confirm != nil
    }
    if let confirm { press(confirm, mayQuit: true) }
}

var application: NSRunningApplication?
eventually("application launch") {
    application = NSRunningApplication(processIdentifier: pid)
    return application?.isFinishedLaunching == true
}
_ = application?.activate(options: [.activateAllWindows])

switch stage {
case "checkpoint":
    openPolicies()
    select("approval-policy-row-0")
    press("approval-policy-down")
    checkOrder()
    press("approval-policy-add")
    type("approval-policy-name", "M7 unapplied synthetic edit")
    type("approval-policy-ttl", "invalid lifetime")
case "restore-keep":
    restore()
    quit(button: "work-quit-keep", labels: ["保留草稿和布局并退出", "Keep Drafts and Layout and Quit"])
case "restore-conflict-discard":
    restore()
    eventually("source conflict") { containsText(app, ["服务端策略已改变", "The server policies changed"]) }
    press("approval-policy-form-cancel")
    checkOrder()
    let save = required("approval-policy-save")
    guard (value(save, kAXEnabledAttribute) as? Bool) == false else {
        fail("Save enabled after the source changed")
    }
    key(13)
    eventually("Settings closes") { find("settings-nav-review") == nil }
    openPolicies()
    checkOrder()
    quit(button: "work-quit-discard", labels: ["放弃草稿和布局并退出", "Discard Drafts and Layout and Quit"])
case "empty":
    eventually("local main window") { (value(app, kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == false }
    openPolicies()
    let row = required("approval-policy-row-0")
    guard containsText(row, ["M7 external policy change"]), find("work-recovery-open") == nil else {
        fail("Discarded work was restored or the external policy was replaced")
    }
default:
    fail("Unknown mode")
}
print("PASS \(stage)")
