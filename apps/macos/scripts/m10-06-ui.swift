import AppKit
import ApplicationServices
import CoreGraphics

guard CommandLine.arguments.count == 4,
      Int32(CommandLine.arguments[1]) != nil, AXIsProcessTrusted() else {
    print("Usage: m10-06-ui PID STAGE RECORD-ID (requires macOS Accessibility access)")
    exit(2)
}
let appPID = Int32(CommandLine.arguments[1])!
let stage = CommandLine.arguments[2]
let recordID = CommandLine.arguments[3]
let app = AXUIElementCreateApplication(appPID)
AXUIElementSetMessagingTimeout(app, 2)

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &result)
    return result
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func walk(_ element: AXUIElement, depth: Int = 0, _ check: (AXUIElement) -> Bool) -> AXUIElement? {
    if check(element) { return element }
    guard depth < 28 else { return nil }
    let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    for child in children {
        if let result = walk(child, depth: depth + 1, check) { return result }
    }
    return nil
}

func find(_ id: String, in root: AXUIElement? = nil, role: String? = nil) -> AXUIElement? {
    let roots = root.map { [$0] } ?? (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
    return roots.lazy.compactMap { window in
        walk(window) { element in
            string(element, kAXIdentifierAttribute) == id &&
                (role == nil || string(element, kAXRoleAttribute) == role)
        }
    }.first
}

func fail(_ message: String) -> Never {
    print("FAIL \(stage): \(message)")
    for window in attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
        _ = walk(window) { element in
            let id = string(element, kAXIdentifierAttribute)
            let role = string(element, kAXRoleAttribute)
            if ["quick-terminal", "audit", "approval", "remote-workflow", "terminal", "close-terminal", "page-"]
                .contains(where: id.hasPrefix) || role == kAXWindowRole || role == kAXButtonRole {
                print(role, id, string(element, kAXTitleAttribute), string(element, kAXValueAttribute).prefix(140))
            }
            return false
        }
    }
    exit(1)
}

func awaitValue<T>(_ label: String, timeout: TimeInterval = 12, _ value: () -> T?) -> T {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if let result = value() { return result }
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
    } while Date() < deadline
    fail("Timed out waiting for \(label)")
}

func known(_ id: String, in root: AXUIElement? = nil, role: String? = nil) -> AXUIElement {
    awaitValue(id) { find(id, in: root, role: role) }
}

func expect(_ label: String, _ check: () -> Bool) {
    let _: Bool = awaitValue(label) { check() ? true : nil }
}

func frontmost() {
    expect("candidate frontmost") {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == appPID { return true }
        _ = NSRunningApplication(processIdentifier: appPID)?.activate(options: [])
        return false
    }
}

func click(_ element: AXUIElement) {
    guard let axPosition = attribute(element, kAXPositionAttribute),
          let axSize = attribute(element, kAXSizeAttribute),
          CFGetTypeID(axPosition) == AXValueGetTypeID(), CFGetTypeID(axSize) == AXValueGetTypeID() else {
        fail("Missing bounds for \(string(element, kAXIdentifierAttribute))")
    }
    var position = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(axPosition as! AXValue, .cgPoint, &position),
          AXValueGetValue(axSize as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else {
        fail("Invalid bounds for \(string(element, kAXIdentifierAttribute))")
    }
    let point = CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
    for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }
    Thread.sleep(forTimeInterval: 0.2)
}

func button(_ id: String) {
    let element: AXUIElement = awaitValue(id + " enabled") {
        guard let candidate = find(id),
              [kAXButtonRole, "AXLink"].contains(string(candidate, kAXRoleAttribute)),
              (attribute(candidate, kAXEnabledAttribute) as? Bool) != false else { return nil }
        return candidate
    }
    if id.hasPrefix("audit-quick-terminal-") || id.hasPrefix("remote-workflow-") {
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if result == .success || result == .cannotComplete { return }
    }
    click(element)
}

func alertButton(_ titles: [String]) {
    let item = awaitValue(titles.joined(separator: " / ")) {
        (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).lazy.compactMap { window in
            walk(window) { element in
                string(element, kAXRoleAttribute) == kAXButtonRole
                    && titles.contains(string(element, kAXTitleAttribute))
            }
        }.first
    }
    // A freshly displayed modal can expose AX coordinates before its window
    // has finished moving. Use the native action for AppKit alert buttons.
    Thread.sleep(forTimeInterval: 0.35)
    let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
    if result != .success && result != .cannotComplete { click(item) }
}

func key(_ code: CGKeyCode) {
    for down in [true, false] {
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.postToPid(appPID)
    }
}

func type(_ text: String) {
    var units = Array(text.utf16)
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
    event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    event?.postToPid(appPID)
    CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)?.postToPid(appPID)
    Thread.sleep(forTimeInterval: 0.2)
}

func quickWindow() -> AXUIElement? {
    (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).first { window in
        string(window, kAXIdentifierAttribute) == "quick-terminal-window" ||
            find("quick-terminal-content", in: window) != nil
    }
}

func terminal(quick: Bool) -> AXUIElement {
    awaitValue(quick ? "quick shell" : "main shell") {
        if quick { return quickWindow().flatMap { find("terminal", in: $0, role: kAXTextAreaRole) } }
        return find("terminal", role: kAXTextAreaRole)
    }
}

func seen(_ marker: String, in element: AXUIElement) {
    expect(marker) { string(element, kAXValueAttribute).contains(marker) }
}

func selectAudit() {
    if find("close-approval-overlay") != nil { button("close-approval-overlay") }
    if find("audit-list") == nil { button("page-audit") }
    let table = known("audit-list")
    let row = awaitValue("audit record " + recordID) {
        (attribute(table, kAXRowsAttribute) as? [AXUIElement] ?? []).first { candidate in
            find("audit-entry-" + recordID, in: candidate) != nil
        }
    }
    let selection = AXUIElementSetAttributeValue(table, kAXSelectedRowsAttribute as CFString, [row] as CFArray)
    if selection != .success { click(row) }
    button("audit-quick-terminal")
    _ = known("audit-quick-terminal-confirm-panel")
    if quickWindow() != nil { fail("Quick Terminal opened before audit confirmation") }
}

func switchService(confirm: Bool) {
    button("remote-workflow-picker")
    button("remote-workflow-select-m10-peer")
    if confirm {
        alertButton(["切换服务", "Switch service"])
        _ = known("remote-workflow-local")
        expect("quick terminal closed on service switch") { quickWindow() == nil }
    } else {
        alertButton(["取消", "Cancel"])
        expect("quick terminal retained after cancel") { quickWindow() != nil }
        // A cancelled selection can dismiss the picker. Leave it closed before
        // the next independently launched stage.
        if find("remote-workflow-select-m10-peer") != nil { key(53) }
    }
}

expect("candidate window") {
    !(attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).isEmpty
}
frontmost()

switch stage {
case "approval-open":
    if find("approval-quick-terminal-" + recordID) == nil, find("approval-count") == nil {
        button("toggle-approvals")
    }
    button("approval-quick-terminal-" + recordID)
    let pane = terminal(quick: true)
    seen("poc>", in: pane)
    if find("quick-terminal-prefilled-command") != nil { fail("Approval text was prefilled") }
    click(pane)
    type("cd m10-state; echo $$ > ../pid-before; printf 'BEFORE_%s\\n' MOVE")
    key(36)
    seen("BEFORE_MOVE", in: pane)
    type("echo $$ > ../pid-after; pwd > ../cwd-after; printf 'AFTER_%s\\n' MOVE")
case "move":
    button("quick-terminal-move")
    expect("window gone after move") { quickWindow() == nil }
    let pane = terminal(quick: false)
    seen("BEFORE_MOVE", in: pane)
    click(pane)
    key(36)
    seen("AFTER_MOVE", in: pane)
case "close-main":
    button("close-terminal")
    alertButton(["关闭标签页", "Close Tab"])
    expect("main tab removed") { find("close-terminal") == nil }
case "audit-cancel":
    selectAudit()
    button("audit-quick-terminal-cancel")
    expect("audit confirmation closed") { find("audit-quick-terminal-confirm-panel") == nil && quickWindow() == nil }
case "audit-open":
    selectAudit()
    button("audit-quick-terminal-confirm")
    let pane = terminal(quick: true)
    seen("poc>", in: pane)
    _ = known("quick-terminal-prefilled-command")
    if string(pane, kAXValueAttribute).contains("A2S_M10_AUDIT") {
        fail("Audit draft went to the terminal before insertion")
    }
case "audit-insert":
    button("quick-terminal-insert-prefill")
    seen("A2S_M10_AUDIT", in: terminal(quick: true))
    expect("accepted draft removed") { find("quick-terminal-prefilled-command") == nil }
case "close-quick":
    button("quick-terminal-close")
    alertButton(["结束快捷终端", "End Quick Terminal"])
    expect("quick window closed") { quickWindow() == nil }
case "switch-cancel":
    switchService(confirm: false)
case "switch-confirm":
    switchService(confirm: true)
default:
    fail("Unknown stage")
}
print("PASS \(stage)")
