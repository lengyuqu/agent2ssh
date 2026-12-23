import AppKit
import ApplicationServices
import Foundation

let arguments = CommandLine.arguments
guard (arguments.count == 3 || arguments.count == 5), let pid = Int32(arguments[1]) else { exit(2) }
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

func setValue(_ id: String, _ value: String) {
    let field = byID(id)
    guard AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        fputs("Unable to focus fixture field \(id)\n", stderr)
        exit(1)
    }
    let selectDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
    selectDown?.flags = .maskCommand
    selectDown?.postToPid(pid)
    let selectUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
    selectUp?.flags = .maskCommand
    selectUp?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.1)
    var units = Array(value.utf16)
    let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
    down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    down?.postToPid(pid)
    CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.2)
}

func enabledID(_ id: String) -> AXUIElement {
    wait("enabled " + id) { string($0, kAXIdentifierAttribute) == id &&
        (attribute($0, kAXEnabledAttribute) as? Bool == true) }
}

func selectFile(_ id: String) {
    let entry = byID(id)
    var row = entry
    for _ in 0..<6 {
        if string(row, kAXRoleAttribute) == kAXRowRole { break }
        guard let parent = attribute(row, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
        row = parent as! AXUIElement
    }
    if let parent = attribute(row, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() {
        let table = parent as! AXUIElement
        if AXUIElementSetAttributeValue(table, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success {
            Thread.sleep(forTimeInterval: 0.2)
            return
        }
    }
    if AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
        Thread.sleep(forTimeInterval: 0.2)
        return
    }
    // Some SwiftUI lists expose a row press action; otherwise click the
    // fixture row by its accessibility frame, targeted to its own process.
    if AXUIElementPerformAction(row, kAXPressAction as CFString) == .success {
        Thread.sleep(forTimeInterval: 0.2)
        return
    }
    guard let position = attribute(row, kAXPositionAttribute), let dimensions = attribute(row, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID() else { exit(1) }
    var point = CGPoint.zero
    var size = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(dimensions as! AXValue, .cgSize, &size)
    let center = CGPoint(x: point.x + size.width / 2, y: point.y + size.height / 2)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: center, mouseButton: .left)?.postToPid(pid)
    }
    Thread.sleep(forTimeInterval: 0.35)
}

func waitForFiles(_ urls: [URL]) {
    let deadline = Date().addingTimeInterval(25)
    while Date() < deadline {
        if urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) { return }
        Thread.sleep(forTimeInterval: 0.2)
    }
    fputs("Expected fixture files were not published.\n", stderr)
    exit(1)
}

if arguments.count == 5 {
    let root = URL(fileURLWithPath: arguments[3])
    let peer = URL(fileURLWithPath: arguments[4])
    // All navigation and input are targeted at the isolated fixture process.
    press(byID("page-terminal"))
    press(byID("host-more-poc"))
    press(byLabel(["打开终端", "Open Terminal", "Open Terminal…"], roles: [kAXMenuItemRole, kAXButtonRole]))
    if first(app, matching: { string($0, kAXIdentifierAttribute) == "file-local-path" }) == nil {
        press(enabledID("toggle-terminal-files"))
    }
    setValue("file-local-path", root.appendingPathComponent("ui-source").path)
    press(enabledID("file-local-go"))
    setValue("file-remote-path", root.appendingPathComponent("ui-target").path)
    press(enabledID("file-remote-go"))
    Thread.sleep(forTimeInterval: 0.7)
    screenshot("app-file-panel-source")
    selectFile("file-local-entry-ui-parallel")
    press(byID("file-shared-operations"))
    press(byLabel(["并行传输", "Parallel Transfers"], roles: [kAXMenuItemRole, kAXCheckBoxRole, kAXButtonRole]))
    press(enabledID("file-local-transfer"))
    press(enabledID("managed-batch-start"))
    Thread.sleep(forTimeInterval: 0.7)
    screenshot("app-parallel-transfer")
    waitForFiles(["a.bin", "b.bin"].map { root.appendingPathComponent("ui-target/ui-parallel/" + $0) })
    let transferWindow = wait("transfer window") { string($0, kAXRoleAttribute) == kAXWindowRole &&
        ["文件传输", "File Transfers"].contains(string($0, kAXTitleAttribute)) }
    if let close = attribute(transferWindow, kAXCloseButtonAttribute), CFGetTypeID(close) == AXUIElementGetTypeID() {
        press(close as! AXUIElement)
    } else { exit(1) }
    selectFile("file-remote-entry-ui-parallel")
    press(byID("file-shared-operations"))
    press(byLabel(["复制到其他主机…", "Copy to Another Host…"], roles: [kAXMenuItemRole, kAXButtonRole]))
    press(byID("exchange-destination-host"))
    let target = wait("peer host picker") { element in
        [kAXMenuItemRole, kAXButtonRole].contains(string(element, kAXRoleAttribute)) &&
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
            string(element, $0).hasPrefix("poc-b ·")
        }
    }
    press(target)
    _ = enabledID("exchange-destination-load")
    setValue("exchange-destination-path", peer.appendingPathComponent("ui-exchange").path)
    press(enabledID("exchange-destination-load"))
    press(enabledID("exchange-preview"))
    press(enabledID("managed-batch-start"))
    Thread.sleep(forTimeInterval: 0.7)
    screenshot("app-cross-host-copy")
    waitForFiles(["a.bin", "b.bin"].map { peer.appendingPathComponent("ui-exchange/ui-parallel/" + $0) })
    print("PASS packaged native file panel parallel transfer and cross-host copy")
    exit(0)
}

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
