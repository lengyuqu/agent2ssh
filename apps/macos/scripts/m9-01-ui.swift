import AppKit
import ApplicationServices
import Foundation

func fail(_ message: String) -> Never {
    fputs("FAIL \(message)\n", stderr)
    exit(1)
}

guard CommandLine.arguments.count == 4,
      let pid = pid_t(CommandLine.arguments[1]), AXIsProcessTrusted()
else { fail("Requires the isolated candidate PID and existing Accessibility authorization") }

let bundle = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
let root = URL(fileURLWithPath: CommandLine.arguments[3]).resolvingSymlinksInPath()
guard root.lastPathComponent.hasPrefix("a9-01-"), root.deletingLastPathComponent().path == URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath().path
else { fail("Missing isolated M9-01 fixture directory") }

func until<T>(_ operation: () -> T?, seconds: TimeInterval = 10) -> T? {
    let deadline = Date().addingTimeInterval(seconds)
    repeat {
        if let result = operation() { return result }
        Thread.sleep(forTimeInterval: 0.06)
    } while Date() < deadline
    return nil
}

guard let target = until({
    NSRunningApplication(processIdentifier: pid).flatMap { app in
        app.bundleURL?.resolvingSymlinksInPath().path == bundle.path ? app : nil
    }
}) else { fail("Could not match the candidate process to the requested bundle") }

func requireForeground() {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
        fail("The isolated candidate lost the foreground")
    }
}

let app = AXUIElementCreateApplication(pid)
_ = target.activate()
guard until({
    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid ? true : nil
}) != nil else { fail("Could not activate the candidate window") }

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func find(_ identifier: String) -> AXUIElement? {
    var queue = [app]
    var seen = Set<AXUIElement>()
    while let element = queue.popLast() {
        guard seen.insert(element).inserted else { continue }
        if attribute(element, kAXIdentifierAttribute) as? String == identifier { return element }
        queue.append(contentsOf: attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
    }
    return nil
}

func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil) {
    requireForeground()
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        else { fail("Could not create a keyboard event") }
        event.flags = flags
        if down, let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        event.postToPid(pid)
    }
}

func press(_ identifier: String) {
    requireForeground()
    guard let element = until({ find(identifier) }),
          AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    else { fail("Could not press \(identifier)") }
}

func terminalText() -> String {
    find("terminal").flatMap { attribute($0, kAXValueAttribute) as? String } ?? ""
}

key(35, flags: [.maskCommand, .maskShift])
guard until({ find("palette-search") }) != nil else { fail("Candidate palette did not open") }
key(0, text: "poc")
press("palette-row-host-connect:poc")
guard until({ terminalText().contains("M9_PTY_READY") ? true : nil }) != nil
else { fail("The candidate terminal did not display the loopback PTY") }

func send(_ frames: [String]) {
    do {
        let panes = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("pty-") }
        guard panes.count == 1, let pane = panes.first else { fail("Expected one fixture PTY") }
        let hex = frames.map { Data($0.utf8).map { String(format: "%02x", $0) }.joined() }
        try hex.joined(separator: "\n").write(to: pane.appending(path: "commands"), atomically: true, encoding: .utf8)
    } catch {
        fail("Could not send fixture PTY frames: \(error)")
    }
}

send(["\u{1B}", "]52;c;TTY5X0NMSV", "BCT0FSRA==\u{1B}", "\\", "M9_PROMPTED\r\n"])
guard until({ find("terminal-osc52-allow") }) != nil else { fail("A split OSC 52 request did not produce confirmation") }
guard find("terminal-osc52-request") != nil else { fail("The request should have an accessible container") }
press("terminal-osc52-deny")
guard until({ find("terminal-osc52-allow") == nil && terminalText().contains("M9_PROMPTED") ? true : nil }) != nil
else { fail("Declining did not close the confirmation or PTY output stopped") }
print("PASS packaged window shows and denies split OSC 52 from a real loopback SSH PTY")

send(["\u{1B}]52;c;?\u{07}", "\u{1B}]52;pc;YQ==\u{07}", "M9_QUERY_IGNORED\r\n"])
guard until({ terminalText().contains("M9_QUERY_IGNORED") ? true : nil }) != nil,
      find("terminal-osc52-allow") == nil
else { fail("Invalid request produced confirmation or PTY output stopped") }
print("PASS packaged window ignores a clipboard query and mixed selector")
