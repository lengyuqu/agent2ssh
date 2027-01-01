import AppKit
import ApplicationServices

// NSRunningApplication can appear before LaunchServices has attached
// the new isolated bundle identifier. Never drive an unrelated process.
func readyFixture(_ pid: pid_t) -> NSRunningApplication? {
    for _ in 0..<80 {
        if let app = NSRunningApplication(processIdentifier: pid),
           app.bundleIdentifier?.hasPrefix("org.agent2ssh.native.m904-") == true,
           app.isFinishedLaunching { return app }
        Thread.sleep(forTimeInterval: 0.15)
    }
    return nil
}

guard CommandLine.arguments.count == 3, let pid = Int32(CommandLine.arguments[1]),
      let running = readyFixture(pid),
      running.bundleIdentifier?.hasPrefix("org.agent2ssh.native.m904-") == true,
      AXIsProcessTrusted() else {
    fputs("Requires the isolated M9-04 fixture PID and existing Accessibility authorization.\n", stderr)
    exit(2)
}

let app = AXUIElementCreateApplication(pid)
let recording = CommandLine.arguments[2]

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func window() -> AXUIElement? {
    (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first
}

func find(_ root: AXUIElement, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
    var seen = Set<AXUIElement>()
    func walk(_ element: AXUIElement) -> AXUIElement? {
        guard seen.insert(element).inserted else { return nil }
        if match(element) { return element }
        for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let result = walk(child) { return result }
        }
        return nil
    }
    return walk(root)
}

func byID(_ id: String, in root: AXUIElement? = nil) -> AXUIElement? {
    guard let root = root ?? window() else { return nil }
    return find(root) { string($0, kAXIdentifierAttribute) == id }
}

@discardableResult
func until(_ label: String, _ condition: () -> Bool, seconds: TimeInterval = 10) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.12)
    } while Date() < deadline
    print("FAIL waiting for \(label)")
    if let win = window() {
        _ = find(win) { element in
            let id = string(element, kAXIdentifierAttribute)
            if !id.isEmpty {
                print(id, string(element, kAXRoleAttribute), string(element, kAXTitleAttribute))
            }
            return false
        }
    }
    return false
}

func assert(_ success: @autoclosure () -> Bool, _ label: String) {
    guard success() else {
        fputs("FAIL \(label)\n", stderr)
        exit(1)
    }
    print("PASS \(label)")
}

func press(_ element: AXUIElement?) -> Bool {
    guard let element, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
    if AXUIElementPerformAction(element, kAXPressAction as CFString) == .success { return true }
    guard let rawPoint = attribute(element, kAXPositionAttribute),
          let rawSize = attribute(element, kAXSizeAttribute) else { return false }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(rawPoint as! AXValue, .cgPoint, &origin),
          AXValueGetValue(rawSize as! AXValue, .cgSize, &size) else { return false }
    let center = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
    var hit: AXUIElement?
    var owner: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(center.x), Float(center.y), &hit) == .success,
          let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid else { return false }
    for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: center, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }
    return true
}

func pressID(_ id: String) {
    assert(until(id, { byID(id) != nil }) && press(byID(id)), "clicked \(id)")
}

func picker(_ id: String, _ label: String) {
    func item() -> AXUIElement? {
        guard let group = byID(id) else { return nil }
        return find(group) { element in
            let role = string(element, kAXRoleAttribute)
            let matches = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
                string(element, $0) == label
            }
            return matches && [kAXRadioButtonRole, kAXButtonRole].contains(role)
        }
    }
    assert(until(label, { item() != nil }) && press(item()), "selected \(label)")
}

func targetIs(_ alias: String) -> Bool {
    guard let element = byID("remote-service-settings-target") else { return false }
    return [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
        string(element, $0).contains(alias)
    }
}

func openSettings(_ alias: String) {
    pressID("remote-workflow-picker")
    pressID("remote-workflow-select-\(alias)")
    pressID("remote-workflow-management")
    picker("remote-management-section", "Settings")
    assert(until(alias, { targetIs(alias) }), "visible service target \(alias)")
}

func input(_ id: String, _ value: String) {
    var field: AXUIElement?
    assert(until(id, { field = byID(id); return field != nil }), "located \(id)")
    guard let field else { exit(1) }
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    assert(AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success,
           "entered \(id)")
}

_ = running.activate()
_ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
assert(until("foreground window", {
    if let first = window() { _ = AXUIElementPerformAction(first, kAXRaiseAction as CFString) }
    return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && window() != nil
}, seconds: 15), "isolated window is frontmost")

openSettings("qa-first")
input("config-snapshot-label", "m904-ui-snapshot")
pressID("config-snapshot-create")
assert(until("snapshot receipt", { byID("config-snapshot-notice") != nil }), "snapshot confirmed")

for (section, control) in [
    ("WebDAV", "webdav-v2-remote-target"),
    ("Webhook", "webhook-url"),
    ("Redact", "security-redact-add"),
    ("Highlighting", "highlight-add"),
    ("SSH Algorithms", "algo-field-kex"),
] {
    picker("remote-service-settings-section", section)
    assert(until(control, { byID(control) != nil }), "\(section) loads selected service settings")
}

picker("remote-service-settings-section", "Recording")
pressID("recording-enabled-toggle")
let rowID = "recording-\(recording)"
assert(until(rowID, { byID(rowID) != nil }), "selected service recording is listed")
assert(press(byID("recording-play", in: byID(rowID))), "opened selected service recording")
assert(until("replay console", { byID("recording-replay-terminal") != nil }), "recording output opened in the native player")
assert(byID("recording-player-service") != nil, "playback identifies the remote service")
if let close = window().flatMap({ attribute($0, kAXCloseButtonAttribute) }) {
    assert(press((close as! AXUIElement)), "closed playback")
}

openSettings("qa-second")
picker("remote-service-settings-section", "Recording")
assert(until("recording config for second service", { byID("recording-enabled-toggle") != nil }),
       "second service recording config loaded")
assert(byID(rowID) == nil, "first service recording absent after switch")

openSettings("qa-legacy")
assert(until("legacy fallback", { byID("remote-service-settings-unsupported") != nil }), "legacy service shows upgrade guidance")
assert(byID("remote-service-settings-section") == nil, "legacy service has no enabled settings operations")
