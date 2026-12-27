import AppKit
import ApplicationServices
import Foundation

func fail(_ message: String) -> Never {
    fputs("FAIL \(message)\n", stderr)
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 5, let pid = pid_t(arguments[1]), AXIsProcessTrusted() else {
    fail("Requires the isolated candidate PID and Accessibility access")
}
let bundle = URL(fileURLWithPath: arguments[2]).resolvingSymlinksInPath()
let root = URL(fileURLWithPath: arguments[3]).resolvingSymlinksInPath()
let phase = arguments[4]
func readyFixture() -> NSRunningApplication? {
    for _ in 0..<100 {
        if let app = NSRunningApplication(processIdentifier: pid),
           app.bundleIdentifier?.hasPrefix("org.agent2ssh.fixture.m1005-") == true,
           app.isFinishedLaunching { return app }
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
    }
    return nil
}
guard root.deletingLastPathComponent().resolvingSymlinksInPath().path == URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath().path,
      root.lastPathComponent.hasPrefix("a2s-m10-05-"),
      bundle.deletingLastPathComponent().path == root.path,
      let application = readyFixture(),
      let manifest = try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "queues.json"))) as? [String: Any],
      let managedID = manifest["managed"] as? String, let terminalID = manifest["terminal"] as? String else {
    fail("Missing isolated fixture identity")
}
let app = AXUIElementCreateApplication(pid)

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
}

func find(_ matches: (AXUIElement) -> Bool) -> AXUIElement? {
    var queue = [app]
    var seen = Set<AXUIElement>()
    while let element = queue.popLast() {
        guard seen.insert(element).inserted else { continue }
        if matches(element) { return element }
        queue.append(contentsOf: attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
    }
    return nil
}

func wait(_ description: String, _ matches: (AXUIElement) -> Bool) -> AXUIElement {
    let deadline = Date().addingTimeInterval(20)
    repeat {
        if let element = find(matches) { return element }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    } while Date() < deadline
    _ = find { element in
        if let key = attribute(element, kAXIdentifierAttribute) as? String,
           ["file-", "terminal", "work-", "host-", "queue", "managed-", "toggle-", "page-"].contains(where: key.hasPrefix) {
            print("AX", key)
        }
        return false
    }
    fail("Missing \(description)")
}

func id(_ identifier: String, enabled: Bool = false) -> AXUIElement {
    wait(identifier) { element in
        (attribute(element, kAXIdentifierAttribute) as? String) == identifier &&
            (!enabled || attribute(element, kAXEnabledAttribute) as? Bool == true)
    }
}

func press(_ element: AXUIElement) {
    let end = Date().addingTimeInterval(6)
    while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid && Date() < end {
        _ = application.activate()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
        fail("Could not press \(attribute(element, kAXIdentifierAttribute) ?? "control" as CFString)")
    }
}

func pressLabel(_ text: String) {
    press(wait(text) { element in
        [kAXRadioButtonRole, kAXButtonRole, kAXMenuItemRole].contains(attribute(element, kAXRoleAttribute) as? String ?? "") &&
            [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
                attribute(element, $0) as? String == text
            }
    })
}

let deadline = Date().addingTimeInterval(10)
while Date() < deadline && application.bundleURL?.resolvingSymlinksInPath().path != bundle.path {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
guard application.bundleURL?.resolvingSymlinksInPath().path == bundle.path else {
    fail("The candidate process does not match the isolated bundle")
}
_ = application.activate()
while Date() < deadline && NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
_ = id("host-more-poc")
RunLoop.current.run(until: Date().addingTimeInterval(0.7))
press(id("page-activity", enabled: true))
pressLabel("Jobs")
pressLabel("File Transfers")
_ = id("managed-directory-recovery-" + managedID)
let continueManaged = "managed-directory-recovery-continue-" + managedID
guard attribute(id(continueManaged), kAXEnabledAttribute) as? Bool == false else {
    fail("Managed recovery was actionable before read-only verification")
}
if phase == "quit" {
    guard application.terminate() else { fail("Could not request normal quit") }
} else if phase == "continue" {
    press(id("managed-directory-recovery-check-" + managedID, enabled: true))
    press(id(continueManaged, enabled: true))
    press(id("page-terminal"))
    press(id("host-more-poc"))
    pressLabel("Open Terminal")
    // A new pane may already have the file region expanded. Wait until
    // the SSH attachment is ready before deciding whether to toggle it.
    _ = id("terminal")
    _ = id("toggle-terminal-files", enabled: true)
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    let queueID = "terminal-directory-recovery-" + terminalID
    if find({ attribute($0, kAXIdentifierAttribute) as? String == "file-local-path" }) == nil {
        press(id("toggle-terminal-files", enabled: true))
    }
    _ = id(queueID)
    let continueTerminal = "terminal-directory-recovery-continue-" + terminalID
    guard attribute(id(continueTerminal), kAXEnabledAttribute) as? Bool == false else {
        fail("Terminal recovery was actionable before read-only verification")
    }
    press(id("terminal-directory-recovery-check-" + terminalID, enabled: true))
    press(id(continueTerminal, enabled: true))
}
print("PASS packaged recovery \(phase)")
