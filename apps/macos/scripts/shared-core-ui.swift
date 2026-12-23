import AppKit
import ApplicationServices
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 3, let pid = Int32(arguments[1]) else { exit(2) }
let evidence = URL(fileURLWithPath: arguments[2])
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

func first(_ element: AXUIElement, matching test: (AXUIElement) -> Bool, depth: Int = 0) -> AXUIElement? {
    if test(element) { return element }
    guard depth < 30 else { return nil }
    for child in children(element) {
        if let found = first(child, matching: test, depth: depth + 1) { return found }
    }
    return nil
}

func wait(_ label: String, _ test: (AXUIElement) -> Bool) -> AXUIElement {
    let deadline = Date().addingTimeInterval(12)
    while Date() < deadline {
        if let element = first(app, matching: test) { return element }
        Thread.sleep(forTimeInterval: 0.2)
    }
    fputs("Missing accessibility element: \(label)\n", stderr)
    exit(1)
}

func byID(_ id: String) -> AXUIElement {
    wait(id) { string($0, kAXIdentifierAttribute) == id }
}

func byLabel(_ labels: [String], roles: [String]) -> AXUIElement {
    wait(labels.joined(separator: ", ")) { element in
        roles.contains(string(element, kAXRoleAttribute)) &&
            [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
                labels.contains(string(element, $0))
            }
    }
}

func press(_ element: AXUIElement) {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard result == .success else {
        fputs("AXPress failed: \(result.rawValue) \(string(element, kAXIdentifierAttribute))\n", stderr)
        exit(1)
    }
    Thread.sleep(forTimeInterval: 0.35)
}

func screenshot(_ name: String) {
    let window = (attribute(app, kAXFocusedWindowAttribute) as! AXUIElement?) ??
        wait("window") { string($0, kAXRoleAttribute) == kAXWindowRole }
    guard let location = attribute(window, kAXPositionAttribute), let dimensions = attribute(window, kAXSizeAttribute),
          CFGetTypeID(location) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID() else { exit(1) }
    var point = CGPoint.zero
    var size = CGSize.zero
    AXValueGetValue(location as! AXValue, .cgPoint, &point)
    AXValueGetValue(dimensions as! AXValue, .cgSize, &size)
    // Capture only the fixture window, even when another app comes to
    // the foreground. Never capture a rectangular area of the user's screen.
    let windowRect = CGRect(origin: point, size: size)
    let candidates = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    let matching = candidates.compactMap { item -> (number: Int, rect: CGRect)? in
        guard item[kCGWindowOwnerPID as String] as? Int32 == pid,
              item[kCGWindowLayer as String] as? Int == 0,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              let number = item[kCGWindowNumber as String] as? Int else { return nil }
        return (number, rect)
    }.filter { $0.rect.insetBy(dx: -6, dy: -6).contains(windowRect) }
    guard let number = matching.min(by: { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height })?.number else {
        fputs("Fixture window not found for capture.\n", stderr)
        exit(1)
    }
    let path = evidence.appendingPathComponent(name + ".png")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(number), path.path]
    try! process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { exit(1) }
    print("PASS actual app screenshot: \(name)")
}

guard AXIsProcessTrusted() else {
    fputs("Accessibility authorization is required for the fixture UI driver.\n", stderr)
    exit(1)
}
_ = nsApp?.activate(options: [.activateAllWindows])
press(byID("page-activity"))
press(byLabel(["任务", "Jobs"], roles: [kAXRadioButtonRole, kAXButtonRole]))
_ = wait("daemon-owned task list") { string($0, kAXIdentifierAttribute).hasPrefix("shared-task-") }
screenshot("app-activity-tasks")
press(byLabel(["文件传输", "File Transfers"], roles: [kAXRadioButtonRole, kAXButtonRole]))
_ = wait("daemon-owned transfer list") { string($0, kAXIdentifierAttribute).hasPrefix("managed-transfer-") &&
    string($0, kAXIdentifierAttribute) != "managed-transfer-new" }
screenshot("app-activity-transfers")
press(byLabel(["会话", "Sessions"], roles: [kAXRadioButtonRole, kAXButtonRole]))
press(byLabel(["连接", "Connections"], roles: [kAXRadioButtonRole, kAXButtonRole]))
_ = byID("connection-diagnostics")
screenshot("app-activity-connections")
print("PASS packaged native app activity navigation")

let menu = Process()
menu.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
menu.arguments = ["-e", """
tell application "System Events"
    tell (first process whose unix id is \(pid))
        set frontmost to true
        delay 0.3
        click menu bar item "工具" of menu bar 1
        click menu item "执行命令…" of menu 1 of menu bar item "工具" of menu bar 1
    end tell
end tell
"""]
try! menu.run()
menu.waitUntilExit()
guard menu.terminationStatus == 0 else { exit(1) }
press(byID("exec-host-poc"))
let editor = byID("exec-command")
let value = "printf A2S_SHARED_UI_OK" as CFString
guard AXUIElementSetAttributeValue(editor, kAXValueAttribute as CFString, value) == .success else {
    fputs("Unable to set fixture command.\n", stderr)
    exit(1)
}
let background = wait("enabled background execution") {
    string($0, kAXIdentifierAttribute) == "exec-single-background" &&
    (attribute($0, kAXEnabledAttribute) as? Bool == true)
}
press(background)
press(byID("shared-task-start"))
Thread.sleep(forTimeInterval: 2)
screenshot("app-exec-background")
print("PASS submitted a remote task through the packaged native app")
