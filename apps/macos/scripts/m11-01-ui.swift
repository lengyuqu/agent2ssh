import AppKit
import ApplicationServices
import Foundation

func fail(_ message: String) -> Never {
    fputs("FAIL \(message)\n", stderr)
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 5, let pid = pid_t(args[1]), AXIsProcessTrusted() else {
    fail("Requires an isolated candidate PID, bundle, phase and existing Accessibility permission.")
}
let bundle = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
let phase = args[3]
let id = args[4]
let original = args.count > 5 ? args[5] : ""
let app = AXUIElementCreateApplication(pid)

func until<T>(_ label: String, timeout: Double = 8, _ read: () -> T?) -> T {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let result = read() { return result }
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
    }
    _ = find { node in
        if let value = attribute(node, kAXIdentifierAttribute) as? String,
           ["approval", "exec-", "remote-workflow", "toggle-approvals"].contains(where: value.hasPrefix) {
            print("AX", value, attribute(node, kAXRoleAttribute) as? String ?? "")
        }
        return false
    }
    fail("Timed out waiting for \(label)")
}

let target = until("verified fixture app") {
    NSRunningApplication(processIdentifier: pid).flatMap {
        $0.bundleURL?.resolvingSymlinksInPath().path == bundle.path ? $0 : nil
    }
}
guard target.bundleIdentifier?.hasPrefix("org.agent2ssh.native.m1101-") == true else {
    fail("Refusing to drive a non-fixture application")
}
_ = target.activate()
_ = until("fixture foreground") { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid ? true : nil }

func foreground() {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
        fail("Fixture lost the foreground")
    }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func find(root: AXUIElement = app, _ matching: (AXUIElement) -> Bool) -> AXUIElement? {
    var stack = [root]
    var seen = Set<AXUIElement>()
    while let item = stack.popLast() {
        guard seen.insert(item).inserted else { continue }
        if matching(item) { return item }
        stack.append(contentsOf: (attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed())
    }
    return nil
}

func byID(_ identifier: String, root: AXUIElement = app) -> AXUIElement? {
    find(root: root) { attribute($0, kAXIdentifierAttribute) as? String == identifier }
}

func wait(_ identifier: String) -> AXUIElement {
    until(identifier) { byID(identifier) }
}

func gone(_ identifier: String) {
    _ = until("dismiss \(identifier)") { byID(identifier) == nil ? true : nil }
}

func ensureAbsent(_ identifier: String) {
    Thread.sleep(forTimeInterval: 0.35)
    guard byID(identifier) == nil else { fail("Unexpected \(identifier)") }
}

func click(_ element: AXUIElement) {
    foreground()
    guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else {
        fail("Could not read control bounds")
    }
    var point = CGPoint.zero
    var bounds = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
          AXValueGetValue(size as! AXValue, .cgSize, &bounds),
          bounds.width > 0, bounds.height > 0 else { fail("Control has no clickable bounds") }
    point.x += bounds.width / 2
    point.y += bounds.height / 2
    // SwiftUI can expose an off-screen control in a scroll area. Never send
    // fallback clicks through the fixture window into another application.
    var hit: AXUIElement?
    var hitPID: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let hit, AXUIElementGetPid(hit, &hitPID) == .success, hitPID == pid else {
        fail("The control is outside the active fixture window")
    }
    for edge in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: edge, mouseCursorPosition: point,
                mouseButton: .left)?.post(tap: .cghidEventTap)
    }
}

func press(_ element: AXUIElement) {
    foreground()
    if AXUIElementPerformAction(element, kAXPressAction as CFString) != .success { click(element) }
}

func tap(_ identifier: String) { press(wait(identifier)) }

func key(_ code: CGKeyCode, _ flags: CGEventFlags = [], text: String? = nil) {
    foreground()
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
            fail("Could not create keyboard event")
        }
        event.flags = flags
        if down, let text {
            let chars = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
        }
        event.postToPid(pid)
    }
}

func readText(_ element: AXUIElement) -> String {
    for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
        if let text = attribute(element, name) as? String, !text.isEmpty || name == kAXValueAttribute { return text }
    }
    return ""
}

func text(_ identifier: String, is expected: String) {
    _ = until("\(identifier) = \(expected)") {
        byID(identifier).map(readText) == expected ? true : nil
    }
}

func enter(_ value: String, into identifier: String) {
    let field = wait(identifier)
    click(field)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    if AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success {
        text(identifier, is: value)
        key(124, .maskCommand)
        return
    }
    key(0, .maskCommand) // A
    if value.isEmpty {
        key(51)
    } else {
        key(0, text: value)
    }
    text(identifier, is: value)
}

func card(_ control: String, on requestID: String = id) -> AXUIElement {
    let row = wait("approval-card-" + requestID)
    return until("\(control) on request \(requestID)") { byID(control, root: row) }
}

func closeExecution() {
    foreground()
    let window = until("execution window") {
        find {
            attribute($0, kAXRoleAttribute) as? String == kAXWindowRole &&
                byID("exec-command", root: $0) != nil
        }
    }
    let button = until("execution close") { attribute(window, kAXCloseButtonAttribute) }
    press(button as! AXUIElement)
    gone("exec-command")
}

func chooseDraft(_ identifier: String, label: String) {
    let button = until(identifier) {
        byID(identifier) ?? find {
            attribute($0, kAXRoleAttribute) as? String == kAXButtonRole && readText($0) == label
        }
    }
    press(button)
}

func decision(_ code: CGKeyCode, _ flags: CGEventFlags, confirm: Bool) {
    tap("approval-select-" + id)
    _ = wait("approval-keyboard-selected-" + id)
    key(code, flags)
    text("approval-notification-command", is: original)
    tap(confirm ? "approval-notification-confirm" : "approval-notification-cancel")
    gone("approval-notification-review")
}

if phase == "navigation" || phase == "baseline" {
    // Width and the saved layout determine whether approvals open inline.
    _ = wait("host-row-poc")
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    if byID("approval-count") == nil { tap("toggle-approvals") }
    _ = wait("approval-count")
}

switch phase {
case "baseline":
    _ = card("approval-prefill-execution")
    ensureAbsent("approval-keyboard-list")
    ensureAbsent("approval-copy-command")
case "navigation":
    guard args.count == 8 else { fail("Navigation needs another request ID and command") }
    let first = until("first visible approval") {
        find { (attribute($0, kAXIdentifierAttribute) as? String)?.hasPrefix("approval-card-") == true }
    }
    let fixedFirst = attribute(first, kAXIdentifierAttribute) as? String == "approval-card-" + args[6]
    let primary = fixedFirst ? args[6] : id
    let other = fixedFirst ? id : args[6]
    let otherCommand = fixedFirst ? original : args[7]
    tap("approval-select-" + primary)
    _ = wait("approval-keyboard-selected-" + primary)
    key(125) // Down
    _ = wait("approval-keyboard-selected-" + other)
    key(36)
    text("approval-keyboard-review-command", is: otherCommand)
    ensureAbsent("approval-notification-confirm")
    key(126) // An open review sheet owns this key.
    tap("approval-keyboard-review-close")
    gone("approval-keyboard-review")
    _ = wait("approval-keyboard-selected-" + other)
    tap("approval-select-" + other)
    key(126)
    _ = wait("approval-keyboard-selected-" + primary)
    tap("approval-filter-toggle")
    let search = wait("approval-search")
    click(search)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    guard AXUIElementSetAttributeValue(search, kAXValueAttribute as CFString, "M11" as CFString) == .success else {
        fail("Cannot focus search field")
    }
    text("approval-search", is: "M11")
    key(124, .maskCommand)
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    key(51)
    text("approval-search", is: "M1")
    key(36, .maskCommand)
    ensureAbsent("approval-notification-review")
    tap("approval-filter-clear")
    tap("approval-filter-toggle")
case "draft":
    guard args.count == 8 else { fail("Draft phase needs the fixed request ID and command") }
    let fixed = args[6]
    let existing = args[7]
    // Locate each card before using its actions. Short windows cannot show
    // the entire second card while the first card is selected.
    tap("approval-select-" + fixed)
    _ = wait("approval-keyboard-selected-" + fixed)
    _ = card("approval-copy-command", on: fixed)
    _ = card("approval-copy-and-prefill", on: fixed)
    press(card("approval-prefill-execution", on: fixed))
    text("exec-command", is: existing)
    closeExecution()

    tap("approval-select-" + id)
    _ = wait("approval-keyboard-selected-" + id)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    press(card("approval-rewrite-open"))
    let draft = "echo M11_MANUAL_DRAFT >> events"
    enter(draft, into: "approval-rewrite-command")
    key(36)
    key(51)
    text("approval-rewrite-command", is: draft)
    ensureAbsent("approval-notification-review")
    tap("approval-rewrite-prefill-execution")
    chooseDraft("exec-prefill-keep", label: "Keep Original Draft")
    text("exec-command", is: existing)
    closeExecution()
    text("approval-rewrite-command", is: draft)
    tap("approval-rewrite-prefill-execution")
    chooseDraft("exec-prefill-replace", label: "Replace Draft")
    text("exec-command", is: draft)
    closeExecution()

    enter("", into: "approval-rewrite-command")
    tap("approval-rewrite-prefill-execution")
    chooseDraft("exec-prefill-replace", label: "Replace Draft")
    text("exec-command", is: original)
    closeExecution()
    tap("approval-rewrite-cancel")
case "peer":
    tap("remote-workflow-picker")
    tap("remote-workflow-select-qa-peer")
    _ = wait("remote-workflow-local")
    tap("remote-workflow-approvals")
    press(card("approval-rewrite-open"))
    _ = wait("approval-rewrite-copy-command")
    let draft = "echo M11_PEER_DRAFT >> events"
    enter(draft, into: "approval-rewrite-command")
    tap("approval-rewrite-prefill-execution")
    text("exec-command", is: draft)
    _ = wait("remote-workflow-execution-source")
    closeExecution()
    tap("approval-rewrite-cancel")
case "cancel":
    decision(51, [], confirm: false)
case "reject":
    decision(51, [], confirm: true)
case "approve":
    decision(36, .maskCommand, confirm: true)
default:
    fail("Unknown test phase")
}
print("PASS packaged approval \(phase)")
