import AppKit
import ApplicationServices
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4, let pid = Int32(arguments[1]), let id = UUID(uuidString: arguments[2]) else { exit(2) }
guard AXIsProcessTrusted() else {
    fputs("Accessibility permission is required for the M7-02 fixture driver.\n", stderr)
    exit(1)
}

let app = AXUIElementCreateApplication(pid)
_ = NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func find(_ element: AXUIElement, id: String, depth: Int = 0) -> AXUIElement? {
    if attribute(element, kAXIdentifierAttribute) as? String == id { return element }
    guard depth < 30 else { return nil }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let result = find(child, id: id, depth: depth + 1) { return result }
    }
    return nil
}

func wait(_ id: String, enabled: Bool = false) -> AXUIElement {
    let deadline = Date.now.addingTimeInterval(15)
    while Date.now < deadline {
        if let element = find(app, id: id),
           !enabled || attribute(element, kAXEnabledAttribute) as? Bool == true { return element }
        Thread.sleep(forTimeInterval: 0.2)
    }
    fputs("Missing M7-02 accessibility element: \(id)\n", stderr)
    exit(1)
}

func press(_ id: String) {
    let element = wait(id, enabled: true)
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard result == .success else {
        fputs("AXPress failed for \(id): \(result.rawValue)\n", stderr)
        exit(1)
    }
}

press("remote-workflow-picker")
press("remote-workflow-select-qa-peer")
press("remote-workflow-managed-transfers")
_ = wait("managed-transfer-service")
let action = "managed-transfer-resume-" + id.uuidString
_ = wait(action, enabled: true)
if arguments[3] == "resume" { press(action) }
print("PASS packaged GUI pid \(pid) sees paused transfer \(id.uuidString) (\(arguments[3]))")
