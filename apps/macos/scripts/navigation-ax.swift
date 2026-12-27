import AppKit
import ApplicationServices
import Foundation

func fail(_ message: String) -> Never {
    fputs("FAIL \(message)\n", stderr)
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 4, let pid = pid_t(args[1]), AXIsProcessTrusted() else {
    fail("Requires an isolated candidate PID, bundle, phase and existing Accessibility permission.")
}
let bundle = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
let phase = args[3]
let app = AXUIElementCreateApplication(pid)

func until<T>(_ label: String, timeout: Double = 8, _ read: () -> T?) -> T {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let result = read() { return result }
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
    }
    _ = find { node in
        if attribute(node, kAXRoleAttribute) as? String == kAXButtonRole,
           let title = attribute(node, kAXTitleAttribute) as? String, !title.isEmpty { print("Button", title.prefix(40)) }
        if let value = attribute(node, kAXIdentifierAttribute) as? String,
           ["registered-", "trust-", "ssh-sync-", "credential-", "cache-", "config-", "editor-", "tab-", "activity-", "file-", "overview-", "m15-", "webdav-", "approval", "host-", "selected-", "independent-", "exec-", "remote-", "playbook", "topology", "related-", "page-", "settings-", "proxy-", "key-", "tunnel", "palette-", "snippet-"].contains(where: value.hasPrefix) {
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
guard target.bundleIdentifier?.hasPrefix("org.agent2ssh.fixture.phase12-") == true else {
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
    find(root: root) {
        attribute($0, kAXIdentifierAttribute) as? String == identifier &&
            (identifier != "terminal" || attribute($0, kAXRoleAttribute) as? String == kAXTextAreaRole)
    }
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

func fixtureCenter(_ element: AXUIElement) -> CGPoint {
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
    var hit: AXUIElement?
    var hitPID: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let hit, AXUIElementGetPid(hit, &hitPID) == .success, hitPID == pid else {
        fail("Click outside the fixture window")
    }
    return point
}

func click(_ element: AXUIElement) {
    let point = fixtureCenter(element)
    for edge in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: edge, mouseCursorPosition: point,
                mouseButton: .left)?.post(tap: .cghidEventTap)
    }
}

func press(_ element: AXUIElement) {
    foreground()
    if AXUIElementPerformAction(element, kAXPressAction as CFString) != .success { click(element) }
}

func settleUI(_ seconds: Double = 0.25) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

func tap(_ identifier: String) {
    print("Tap", identifier)
    let control = until("enabled " + identifier) {
        byID(identifier).flatMap { (attribute($0, kAXEnabledAttribute) as? Bool) == false ? nil : $0 }
    }
    if attribute(control, kAXRoleAttribute) as? String == "AXMenuButton" { click(control) }
    else { press(control) }
    settleUI()
}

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
    settleUI()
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

func setText(_ id: String, _ value: String) {
    let field = wait(id)
    foreground()
    guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success else {
        fail("Cannot set " + id)
    }
    text(id, is: value)
    settleUI()
}

func labeled(_ title: String, in root: AXUIElement = app) {
    print("Choose", title)
    let item = until(title) {
        find(root: root) { node in
            let role = attribute(node, kAXRoleAttribute) as? String
            guard ["AXButton", "AXRadioButton", "AXMenuItem"].contains(role) else { return false }
            return [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
                attribute(node, $0) as? String == title
            }
        }
    }
    press(item)
    settleUI()
}

func fileTarget(_ name: String, _ marker: String) {
    text("independent-files-right-endpoint", is: name)
    let suffix = marker.utf8.map { String(format: "%02x", $0) }.joined()
    _ = wait("independent-files-right-row-" + suffix)
    print("PASS verified file listing", name, marker)
}

func usePeer() {
    tap("remote-workflow-picker")
    tap("remote-workflow-select-qa-peer")
    _ = wait("remote-workflow-host-poc-b")
    settleUI()
}

func bringMainForward() {
    let main = until("main window") {
        (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first { byID("remote-workflow-picker", root: $0) != nil }
    }
    _ = AXUIElementPerformAction(main, kAXRaiseAction as CFString)
    settleUI()
}

func checkpoint(_ name: String) {
    let root = bundle.deletingLastPathComponent()
    let path = root.appending(path: name)
    guard FileManager.default.createFile(atPath: path.path, contents: nil) else { fail("No fixture signal") }
    _ = until("verification: " + name, timeout: 16) {
        FileManager.default.fileExists(atPath: path.path + ".verified") ? true : nil
    }
}

func chooseTool(_ query: String, expecting id: String) {
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", query)
    _ = wait("palette-row-" + id)
    settleUI(0.4)
    print("Select", id)
    key(36)
    gone("palette-search")
}

func tool(_ query: String) {
    let name = String(query.prefix { !$0.isWhitespace })
    chooseTool(">" + query, expecting: "mcp:" + name)
}
