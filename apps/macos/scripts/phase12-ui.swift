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
        if let value = attribute(node, kAXIdentifierAttribute) as? String,
           ["approval", "host-", "selected-", "independent-", "exec-", "remote-", "playbook", "topology", "related-", "page-", "activity-", "settings-"].contains(where: value.hasPrefix) {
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
        (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first { byID("toggle-hosts", root: $0) != nil }
    }
    _ = AXUIElementPerformAction(main, kAXRaiseAction as CFString)
    settleUI()
}

func exerciseYAML() {
    tap("host-row-poc-b")
    key(35, [.maskCommand, .maskAlternate])
    tap("playbooks-new")
    labeled("YAML", in: wait("playbook-editor-mode"))
    let invalid = "name: phase12\nsteps: [*missing]"
    setText("playbook-yaml", invalid)
    tap("playbook-yaml-apply")
    _ = wait("playbook-yaml-error")
    text("playbook-yaml", is: invalid)
    let yaml = "name: phase12\n# keep this comment\nx_phase: &stamp preserved\ndescription: *stamp\nsteps:\n  - &cmd echo ALIAS >> events\n  - *cmd"
    setText("playbook-yaml", yaml)
    tap("playbook-yaml-apply")
    _ = wait("playbook-step-1")
    labeled("YAML", in: wait("playbook-editor-mode"))
    text("playbook-yaml", is: yaml)
    tap("playbook-save")
    _ = wait("playbook-row-phase12")
    text("playbook-yaml", is: yaml)
    tap("playbook-dry-run")
    _ = wait("playbook-dry-run-step-1")
    tap("playbook-run")
    _ = wait("playbook-run-confirm")
    tap("playbook-run-confirm")
    _ = wait("playbook-run-outcome")
    print("PASS alias expansion, source retention, invalid alias refusal, save and preview")
}

setbuf(stdout, nil)
AXUIElementSetMessagingTimeout(app, 1.5)
_ = wait("host-row-poc")
settleUI(0.7)
switch phase {
case "files":
    tap("host-row-poc-b")
    tap("open-independent-files")
    fileTarget("poc-b", "beta")
    bringMainForward()
    tap("host-more-poc")
    labeled("打开文件管理")
    fileTarget("poc", "local")
    bringMainForward()
    tap("host-row-poc-b")
    tap("open-independent-files")
    fileTarget("poc", "local")
    bringMainForward()
    tap("selected-host-open-files-poc-b")
    fileTarget("poc-b", "beta")
case "peer-files":
    usePeer()
    tap("remote-host-open-files-poc-b")
    fileTarget("poc-b", "remote-beta")
case "yaml":
    exerciseYAML()
case "ping", "peer-ping":
    if phase == "peer-ping" {
        usePeer()
        tap("remote-workflow-execution")
    } else {
        setText("host-search", "poc-manual")
        key(14, [.maskCommand, .maskShift])
    }
    labeled("连通性", in: wait("exec-mode"))
    tap("exec-ping-all")
    _ = wait("exec-ping-latency-poc-b")
    tap("m12-ping-locate-poc-b")
    if phase == "ping" { _ = wait("selected-host-open-files-poc-b") }
    else { _ = wait("remote-workflow-host-poc-b") }
    ensureAbsent("terminal")
    tap("m12-ping-terminal-poc-b")
    _ = wait("terminal")
    settleUI(1.4)
case "navigation":
    for (code, expected) in [(18, "approval-count"), (19, "overview"), (20, "new-terminal-tab"),
                             (21, "execution-window"), (23, "host-search"), (22, "independent-files"),
                             (26, "tunnel-new"), (28, "audit-columns-menu"), (25, "activity-list")] {
        key(CGKeyCode(code), [.maskCommand, .maskControl])
        _ = wait(expected)
        print("PASS navigation", expected)
        if expected == "execution-window" || expected == "independent-files" {
            key(13, .maskCommand)
            gone(expected)
        }
    }
    tap("related-navigation-audit")
    _ = wait("audit-columns-menu")
    tap("related-navigation-hosts")
    _ = wait("host-search")
    tap("host-row-poc-b")
    tap("related-navigation-files-sessions")
    fileTarget("poc-b", "beta")
case "probe", "topology":
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", "topology")
    tap("palette-row-tool:topology")
    _ = wait("topology-list-daemon")
default:
    fail("Unexpected phase")
}
print("PASS", phase)
