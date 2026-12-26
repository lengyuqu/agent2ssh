import AppKit
import ApplicationServices
import Foundation

/// M03 real-window palette driver. Talks only to the isolated fixture PID
/// passed on argv[1] through macOS Accessibility; never touches daily hosts.
let arguments = CommandLine.arguments
guard arguments.count == 4, let pid = Int32(arguments[1]) else {
    fputs("usage: m03-palette-ui.swift <pid> <evidence-dir> <tools-json>\n", stderr)
    exit(2)
}
let evidence = URL(fileURLWithPath: arguments[2], isDirectory: true)
let toolsData = try Data(contentsOf: URL(fileURLWithPath: arguments[3]))
let tools = try JSONDecoder().decode([String].self, from: toolsData)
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

func roots() -> [AXUIElement] {
    var result: [AXUIElement] = []
    if let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] { result += windows }
    if let menuBar = attribute(app, kAXMenuBarAttribute) { result.append(menuBar as! AXUIElement) }
    return result
}

func walk(_ element: AXUIElement, depth: Int = 0, visited: inout Set<Int>,
          _ visit: (AXUIElement, Int) -> Bool) -> Bool {
    let key = Int(CFHash(element))
    guard visited.insert(key).inserted else { return false }
    if visit(element, depth) { return true }
    guard depth < 30 else { return false }
    for child in children(element) {
        if walk(child, depth: depth + 1, visited: &visited, visit) { return true }
    }
    return false
}

func walkAll(_ visit: (AXUIElement, Int) -> Bool) {
    var visited: Set<Int> = []
    for root in roots() {
        if walk(root, depth: 0, visited: &visited, visit) { return }
    }
}

func find(_ test: (AXUIElement) -> Bool) -> AXUIElement? {
    var found: AXUIElement?
    walkAll { element, _ in
        if test(element) { found = element; return true }
        return false
    }
    return found
}

func waitFor(_ label: String, seconds: Double = 8, _ test: (AXUIElement) -> Bool) -> AXUIElement {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if let element = find(test) { return element }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fputs("Missing accessibility element: \(label)\n", stderr)
    exit(1)
}

func byID(_ id: String, seconds: Double = 8) -> AXUIElement {
    waitFor(id, seconds: seconds) { string($0, kAXIdentifierAttribute) == id }
}

func exists(_ id: String) -> Bool {
    find { string($0, kAXIdentifierAttribute) == id } != nil
}

func labelContains(_ needle: String) -> Bool {
    var hit = false
    walkAll { element, _ in
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if string(element, key).contains(needle) { hit = true; return true }
        }
        return false
    }
    return hit
}

func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { exit(1) }
    down.flags = flags
    up.flags = flags
    down.postToPid(pid)
    usleep(25_000)
    up.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.12)
}

func typeText(_ value: String) {
    var units = Array(value.utf16)
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { exit(1) }
    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    down.postToPid(pid)
    usleep(20_000)
    up.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.15)
}

func appendJSON(_ object: [String: Any], _ filename: String) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let line = String(data: data, encoding: .utf8)! + "\n"
    let url = evidence.appendingPathComponent(filename)
    if FileManager.default.fileExists(atPath: url.path) {
        let handle = try! FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8)!)
        try! handle.close()
    } else {
        try! line.write(to: url, atomically: true, encoding: .utf8)
    }
}

func screenshot(_ name: String) {
    let window = (attribute(app, kAXFocusedWindowAttribute) as! AXUIElement?) ??
        ((attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first ?? app)
    guard let location = attribute(window, kAXPositionAttribute),
          let dimensions = attribute(window, kAXSizeAttribute),
          CFGetTypeID(location) == AXValueGetTypeID(),
          CFGetTypeID(dimensions) == AXValueGetTypeID() else { return }
    var point = CGPoint.zero
    var size = CGSize.zero
    AXValueGetValue(location as! AXValue, .cgPoint, &point)
    AXValueGetValue(dimensions as! AXValue, .cgSize, &size)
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
        fputs("Fixture window not found for capture: \(name)\n", stderr)
        return
    }
    let path = evidence.appendingPathComponent(name + ".png")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(number), path.path]
    try! process.run()
    process.waitUntilExit()
}

func dumpAX(_ name: String) {
    var lines: [String] = []
    walkAll { element, depth in
        if lines.count < 600 {
            let id = string(element, kAXIdentifierAttribute)
            let role = string(element, kAXRoleAttribute)
            let title = string(element, kAXTitleAttribute)
            let desc = string(element, kAXDescriptionAttribute)
            lines.append("\(String(repeating: " ", count: depth))\(role) id=\(id) title=\(title) desc=\(desc)")
        }
        return false
    }
    try! lines.joined(separator: "\n").write(to: evidence.appendingPathComponent(name), atomically: true, encoding: .utf8)
}

func pressMenu(_ title: String) -> Bool {
    var hit: AXUIElement?
    walkAll { element, _ in
        if string(element, kAXRoleAttribute) == kAXMenuItemRole &&
           (string(element, kAXTitleAttribute) == title || string(element, kAXDescriptionAttribute) == title) {
            hit = element
            return true
        }
        return false
    }
    guard let hit else { return false }
    return AXUIElementPerformAction(hit, kAXPressAction as CFString) == .success
}

guard AXIsProcessTrusted() else {
    fputs("Accessibility authorization is required for the M03 UI driver.\n", stderr)
    exit(1)
}
_ = nsApp?.activate(options: [.activateAllWindows])
Thread.sleep(forTimeInterval: 1.0)
dumpAX("ax-startup.txt")
let deadline = Date().addingTimeInterval(20)
while Date() < deadline {
    if let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty { break }
    Thread.sleep(forTimeInterval: 0.2)
}
if (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.isEmpty ?? true {
    fputs("Missing main window in kAXWindowsAttribute\n", stderr)
    exit(1)
}
Thread.sleep(forTimeInterval: 0.8)
dumpAX("ax-initial.txt")

func openPalette() {
    if exists("command-palette") { return }
    for attempt in 0..<5 {
        _ = nsApp?.activate(options: [.activateAllWindows])
        postKey(35, flags: [.maskCommand, .maskShift])
        let deadline = Date().addingTimeInterval(1.2)
        while Date() < deadline {
            if exists("command-palette") { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if pressMenu("全局命令面板…") {
            Thread.sleep(forTimeInterval: 0.4)
            if exists("command-palette") { return }
        }
        fputs("Palette open attempt \(attempt + 1) failed\n", stderr)
        if attempt == 0 { dumpAX("ax-after-shortcut.txt") }
    }
    dumpAX("ax-palette-failed.txt")
    fputs("Missing accessibility element: palette-search\n", stderr)
    exit(1)
}

func setQuery(_ value: String) {
    openPalette()
    // Changing first responder can clear input during presentation. Retry
    // only the text edit, never the selection or any action.
    for _ in 0..<3 {
        let field = byID("palette-search")
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.12)
        postKey(0, flags: .maskCommand)
        typeText(value)
        Thread.sleep(forTimeInterval: 0.15)
        if string(field, kAXValueAttribute) == value { return }
    }
    fputs("Palette failed to accept query: \(value)\n", stderr)
    exit(1)
}

func rowInfo(_ tool: String) -> [String: Any] {
    let row = byID("palette-row-mcp:\(tool)")
    return [
        "tool": tool,
        "label": [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].map { string(row, $0) }.filter { !$0.isEmpty }.joined(separator: "，"),
        "enabled": attribute(row, kAXEnabledAttribute) as? Bool ?? false,
        "count": string(byID("palette-count"), kAXValueAttribute)
    ]
}

// 1. Search the covered MCP names in the real palette.
var allRows: [[String: Any]] = []
for tool in tools {
    setQuery(">" + tool)
    let info = rowInfo(tool)
    allRows.append(info)
    appendJSON(info, "rows.jsonl")
    print("ROW \(tool): enabled=\(info["enabled"] ?? false) label=\(info["label"] ?? "")")
}
try! JSONSerialization.data(withJSONObject: allRows, options: [.prettyPrinted])
    .write(to: evidence.appendingPathComponent("rows.json"))

// 2. Disabled reason: pressing Enter must keep the palette open with the notice.
setQuery(">ssh_sftp_upload")
let disabledRow = byID("palette-row-mcp:ssh_sftp_upload")
postKey(36)
Thread.sleep(forTimeInterval: 0.25)
let notice = byID("palette-notice")
let reason = string(notice, kAXValueAttribute)
appendJSON([
    "tool": "ssh_sftp_upload",
    "row_label": [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].map { string(disabledRow, $0) }.filter { !$0.isEmpty }.joined(separator: "，"),
    "notice": reason,
    "palette_still_open": exists("palette-search")
], "disabled-notice.json")
guard reason.contains("终端窗格"), exists("palette-search") else { exit(1) }
screenshot("disabled-ssh-sftp-upload")

// 3. Open one real destination per category.
struct Opening {
    let tool: String
    let category: String
    let expectedID: String
    let expectedLabel: String?
}
let openings: [Opening] = [
    Opening(tool: "ssh_task_poll", category: "tasks", expectedID: "shared-jobs-section", expectedLabel: "后台执行"),
    Opening(tool: "ssh_transfer", category: "transfers", expectedID: "shared-jobs-section", expectedLabel: "文件传输"),
    Opening(tool: "ssh_forward_control", category: "forwards", expectedID: "activity-section", expectedLabel: "隧道"),
    Opening(tool: "ssh_session_usage", category: "sessions", expectedID: "session-kind", expectedLabel: "占用"),
    Opening(tool: "ssh_playbook_save", category: "playbooks", expectedID: "playbooks-window", expectedLabel: nil),
    Opening(tool: "ssh_snippet_run", category: "snippets", expectedID: "settings-nav-snippets", expectedLabel: "命令片段"),
    Opening(tool: "ssh_load_tools", category: "mcp_session", expectedID: "settings-nav-integrations", expectedLabel: "Agent 集成"),
    Opening(tool: "containers_start_service", category: "containers", expectedID: "activity-section", expectedLabel: "容器"),
    Opening(tool: "ssh_daemons_view", category: "remote_services", expectedID: "remote-daemon-panel", expectedLabel: "点击「刷新服务」"),
]

for opening in openings {
    setQuery(">" + opening.tool)
    let row = byID("palette-row-mcp:\(opening.tool)")
    guard (attribute(row, kAXEnabledAttribute) as? Bool) == true else {
        fputs("Expected enabled row for \(opening.tool)\n", stderr)
        exit(1)
    }
    postKey(36)
    _ = waitFor(opening.expectedID, seconds: 10) { string($0, kAXIdentifierAttribute) == opening.expectedID }
    let target = byID(opening.expectedID)
    var value = string(target, kAXValueAttribute)
    if value.isEmpty { value = string(target, kAXTitleAttribute) }
    let extra = opening.expectedLabel.map { labelContains($0) } ?? true
    let record: [String: Any] = [
        "tool": opening.tool,
        "category": opening.category,
        "expected_id": opening.expectedID,
        "expected_label": opening.expectedLabel ?? "",
        "destination_value": value,
        "expected_label_visible": extra,
        "palette_closed": !exists("palette-search")
    ]
    appendJSON(record, "opens.jsonl")
    print("OPEN \(opening.tool) -> \(opening.expectedID) value=\(value) labelVisible=\(extra)")
    screenshot("open-\(opening.category)-\(opening.tool)")
    // Close the secondary window/sheet opened by this destination before the next one.
    guard extra, !exists("palette-search") else { exit(1) }
    if opening.category == "remote_services" {
        // SwiftUI can expose the label as AXDescription instead of AXTitle.
        let close = waitFor("remote services close button") { button in
            guard string(button, kAXRoleAttribute) == kAXButtonRole as String else { return false }
            return [kAXTitleAttribute, kAXDescriptionAttribute].contains {
                ["关闭", "Close"].contains(string(button, $0))
            }
        }
        guard AXUIElementPerformAction(close, kAXPressAction as CFString) == .success else { exit(1) }
        Thread.sleep(forTimeInterval: 0.3)
        guard !exists("remote-daemon-panel") else { exit(1) }
    }
    if ["playbooks", "snippets", "mcp_session", "remote_services"].contains(opening.category) {
        postKey(13, flags: [.maskCommand])
        Thread.sleep(forTimeInterval: 0.3)
    }
}

// 4. Enter the MCP directory from the visible top-chrome control. Type
// an ordinary name, since the directory mode does not need a query prefix.
guard AXUIElementPerformAction(byID("mcp-operations-open"), kAXPressAction as CFString) == .success else { exit(1) }
setQuery("ssh_sftp_write")
let writeRow = byID("palette-row-mcp:ssh_sftp_write")
guard attribute(writeRow, kAXEnabledAttribute) as? Bool == true else { exit(1) }
postKey(36)
_ = byID("binary-file-window")
_ = byID("binary-file-input")
guard !exists("palette-search") else { exit(1) }
appendJSON(["tool": "ssh_sftp_write", "category": "files", "destination_id": "binary-file-window",
            "palette_closed": true], "opens.jsonl")
screenshot("open-binary-file-write")
postKey(13, flags: [.maskCommand])

setQuery(">ssh_sftp_read")
_ = byID("palette-row-mcp:ssh_sftp_read")
postKey(36)
_ = byID("binary-file-window")
_ = byID("binary-file-read")
appendJSON(["tool": "ssh_sftp_read", "category": "files", "destination_id": "binary-file-window",
            "palette_closed": !exists("palette-search")], "opens.jsonl")
screenshot("open-binary-file-read")
postKey(13, flags: [.maskCommand])

// File listing remains in the existing connected terminal file panel.
setQuery("打开主机终端：alpha")
_ = byID("palette-row-host-connect:alpha")
postKey(36)
Thread.sleep(forTimeInterval: 2.0)
setQuery(">ssh_sftp_ls")
_ = byID("palette-row-mcp:ssh_sftp_ls")
postKey(36)
_ = byID("file-remote-list", seconds: 10)
_ = byID("file-remote-entry-palette-readonly.txt")
appendJSON(["tool": "ssh_sftp_ls", "category": "files", "destination_id": "file-remote-list",
            "palette_closed": !exists("palette-search")], "opens.jsonl")
screenshot("open-terminal-file-list")

// 5. Keyboard regression: Esc clears query then closes, and focus returns.
openPalette()
setQuery(">ssh_task_")
postKey(53)
Thread.sleep(forTimeInterval: 0.2)
let cleared = string(byID("palette-search"), kAXValueAttribute).isEmpty
postKey(53)
Thread.sleep(forTimeInterval: 0.2)
appendJSON(["esc_cleared_query": cleared, "esc_closed_palette": !exists("palette-search")], "keyboard.json")
print("KEYBOARD cleared=\(cleared) closed=\(!exists("palette-search"))")

guard cleared, !exists("palette-search") else { exit(1) }
