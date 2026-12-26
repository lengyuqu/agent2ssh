import AppKit
import ApplicationServices
import Foundation

// M13 real-UI driver. Runs against the isolated fixture app process created by
// m13-audit-fixture.py. Everything here operates the real window through
// Accessibility and the real system clipboard/save panel; no offscreen render.

let arguments = CommandLine.arguments
guard arguments.count >= 5, let pid = Int32(arguments[1]) else { exit(2) }
let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
let evidence = URL(fileURLWithPath: arguments[3], isDirectory: true)
let outdir = URL(fileURLWithPath: arguments[4], isDirectory: true)
let mode = arguments.count > 5 ? arguments[5] : "run"

try? FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(at: outdir, withIntermediateDirectories: true)

let app = AXUIElementCreateApplication(pid)
let nsApp = NSRunningApplication(processIdentifier: pid)
var report: [String: Any] = [:]
var stepFailures: [String] = []

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    let raw = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return raw.filter { !CFEqual($0, element) }
}

func windows() -> [AXUIElement] {
    attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
}

func appRoots() -> [AXUIElement] {
    var roots: [AXUIElement] = []
    roots.append(contentsOf: windows())
    if let menuBar = attribute(app, kAXMenuBarAttribute), CFGetTypeID(menuBar) == AXUIElementGetTypeID() {
        roots.append(menuBar as! AXUIElement)
    }
    for child in children(app) where !CFEqual(child, app) {
        roots.append(child)
    }
    return roots
}

func first(_ element: AXUIElement, depth: Int = 0, where test: (AXUIElement) -> Bool) -> AXUIElement? {
    if test(element) { return element }
    guard depth < 45 else { return nil }
    for child in children(element) {
        if let found = first(child, depth: depth + 1, where: test) { return found }
    }
    return nil
}

func firstInApp(where test: (AXUIElement) -> Bool) -> AXUIElement? {
    for root in appRoots() {
        if let found = first(root, where: test) { return found }
    }
    return nil
}

func writeReport() {
    let url = evidence.appendingPathComponent("driver-report.json")
    if var existing = (try? Data(contentsOf: url))
        .flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
        for (k, v) in report { existing[k] = v }
        report = existing
    }
    report["failures"] = stepFailures
    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: url, options: .atomic)
    }
}

func fail(_ message: String) -> Never {
    stepFailures.append(message)
    writeReport()
    fputs("FAIL: \(message)\n", stderr)
    let dump = evidence.appendingPathComponent("driver-failure-ax.txt")
    try? dumpAXText().write(to: dump, atomically: true, encoding: .utf8)
    exit(1)
}

func dumpAXText() -> String {
    var lines: [String] = []
    func walk(_ element: AXUIElement, _ depth: Int) {
        guard depth < 24 else { return }
        let role = string(element, kAXRoleAttribute)
        let sub = string(element, kAXSubroleAttribute)
        let ident = string(element, kAXIdentifierAttribute)
        let title = string(element, kAXTitleAttribute)
        let desc = string(element, kAXDescriptionAttribute)
        let val = string(element, kAXValueAttribute)
        let enabled = (attribute(element, kAXEnabledAttribute) as? Bool).map(String.init) ?? "?"
        lines.append("\(String(repeating: "  ", count: depth))\(role)/\(sub) id=[\(ident)] title=[\(title)] desc=[\(desc)] val=[\(val.prefix(120))] en=\(enabled)")
        for child in children(element) { walk(child, depth + 1) }
    }
    for root in windows() { walk(root, 0) }
    return lines.joined(separator: "\n") + "\n"
}

func ensureActive() {
    _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    _ = nsApp?.activate(options: [.activateAllWindows])
    if let window = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() {
        _ = AXUIElementPerformAction(window as! AXUIElement, kAXRaiseAction as CFString)
    }
    let deadline = Date().addingTimeInterval(5)
    while attribute(app, kAXFrontmostAttribute) as? Bool != true && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
}

func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
    ensureActive()
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.postToPid(pid)
    }
    Thread.sleep(forTimeInterval: 0.25)
}

func typeText(_ text: String) {
    ensureActive()
    for character in text {
        var units = Array(String(character).utf16)
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
        down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        down?.postToPid(pid)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
        up?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        up?.postToPid(pid)
        Thread.sleep(forTimeInterval: 0.004)
    }
    Thread.sleep(forTimeInterval: 0.2)
}

func wait(_ label: String, timeout: TimeInterval = 20, _ test: () -> AXUIElement?) -> AXUIElement {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let hit = test() { return hit }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fail("等待超时：\(label)")
}

func byID(_ id: String, timeout: TimeInterval = 20) -> AXUIElement {
    wait(id, timeout: timeout) {
        firstInApp(where: { string($0, kAXIdentifierAttribute) == id })
    }
}

func exists(_ id: String) -> Bool {
    firstInApp(where: { string($0, kAXIdentifierAttribute) == id }) != nil
}

func waitGone(_ id: String, timeout: TimeInterval = 20, _ label: String = "") {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if !exists(id) { return }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fail("等待消失超时：\(label.isEmpty ? id : label)")
}

func waitText(_ id: String, contains needle: String, timeout: TimeInterval = 25) -> String {
    let deadline = Date().addingTimeInterval(timeout)
    var last = ""
    while Date() < deadline {
        if let element = firstInApp(where: { string($0, kAXIdentifierAttribute) == id }) {
            last = allTexts(element).joined(separator: " ")
            if last.contains(needle) { return last }
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fail("等待文本 \(id) 包含「\(needle)」超时；最后：\(last)")
}

func waitTextGone(_ id: String, contains needle: String, timeout: TimeInterval = 15) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let element = firstInApp(where: { string($0, kAXIdentifierAttribute) == id }) {
            if !allTexts(element).joined(separator: " ").contains(needle) { return }
        } else {
            return
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fail("等待文本 \(id) 移除「\(needle)」超时")
}

func allTexts(_ element: AXUIElement, depth: Int = 0) -> [String] {
    guard depth < 18 else { return [] }
    var out: [String] = []
    let role = string(element, kAXRoleAttribute)
    if ["AXStaticText", "AXTextField", "AXTextArea", "AXButton"].contains(role) {
        let value = string(element, kAXValueAttribute)
        if !value.isEmpty { out.append(value) }
        let title = string(element, kAXTitleAttribute)
        if !title.isEmpty && !out.contains(title) { out.append(title) }
        let desc = string(element, kAXDescriptionAttribute)
        if !desc.isEmpty && !out.contains(desc) { out.append(desc) }
    }
    for child in children(element) {
        out.append(contentsOf: allTexts(child, depth: depth + 1))
    }
    return out
}

func textByID(_ id: String) -> String {
    guard let element = firstInApp(where: { string($0, kAXIdentifierAttribute) == id }) else { return "" }
    return allTexts(element).joined(separator: " ")
}

func press(_ element: AXUIElement) {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard result == .success else {
        fail("AXPress 失败：\(result.rawValue) id=\(string(element, kAXIdentifierAttribute)) role=\(string(element, kAXRoleAttribute)) title=\(string(element, kAXTitleAttribute))")
        return
    }
    Thread.sleep(forTimeInterval: 0.35)
}

func byTitlePrefix(_ prefix: String, roles: [String], timeout: TimeInterval = 15) -> AXUIElement {
    wait("菜单项 \(prefix)", timeout: timeout) {
        firstInApp(where: { element in
            roles.contains(string(element, kAXRoleAttribute)) &&
                [string(element, kAXTitleAttribute), string(element, kAXDescriptionAttribute),
                 string(element, kAXValueAttribute)].contains { $0.hasPrefix(prefix) }
        })
    }
}

func byExactTitle(_ title: String, roles: [String], timeout: TimeInterval = 15) -> AXUIElement {
    wait("菜单项 \(title)", timeout: timeout) {
        firstInApp(where: { element in
            roles.contains(string(element, kAXRoleAttribute)) &&
                [string(element, kAXTitleAttribute), string(element, kAXDescriptionAttribute),
                 string(element, kAXValueAttribute)].contains(title)
        })
    }
}

func pressMenu(menuID: String, itemPrefix: String) {
    press(byID(menuID))
    let item = byTitlePrefix(itemPrefix, roles: ["AXMenuItem", "AXButton", "AXMenuButton"])
    press(item)
}

func choosePicker(id: String, option: String) {
    let picker = byID(id)
    press(picker)
    let item = byExactTitle(option, roles: ["AXMenuItem", "AXButton", "AXRadioButton"])
    press(item)
    Thread.sleep(forTimeInterval: 0.4)
}

func setField(_ id: String, _ value: String, label: String = "") {
    for _ in 0..<3 {
        ensureActive()
        let field = byID(id)
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        Thread.sleep(forTimeInterval: 0.2)
        if AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) != .success {
            key(0, flags: .maskCommand)
            if value.isEmpty { key(51) } else { typeText(value) }
        }
        Thread.sleep(forTimeInterval: 0.2)
        if string(byID(id), kAXValueAttribute) == value { return }
    }
    // SwiftUI sometimes reports the previous value for one runloop; check anew.
    let current = string(byID(id), kAXValueAttribute)
    if current != value {
        fail("设置字段 \(label.isEmpty ? id : label) 失败：期望「\(value)」实际「\(current)」")
    }
}

func screenshot(_ name: String) {
    guard let window = windows().first(where: { string($0, kAXSubroleAttribute) == "AXStandardWindow" }) ?? windows().first else { return }
    if let value = attribute(window, kAXPositionAttribute), let sizeValue = attribute(window, kAXSizeAttribute),
       CFGetTypeID(value) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() {
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(value as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        let rect = CGRect(origin: point, size: size)
        let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        if let number = info.first(where: { item in
            guard item[kCGWindowOwnerPID as String] as? Int32 == pid,
                  item[kCGWindowLayer as String] as? Int == 0,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let windowRect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return windowRect.insetBy(dx: -8, dy: -8).contains(rect)
        })?[kCGWindowNumber as String] as? Int {
            let path = evidence.appendingPathComponent(name + ".png")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(number), path.path]
            try? process.run()
            process.waitUntilExit()
        }
    }
}

func copySelected(_ name: String) {
    let board = NSPasteboard.general
    let before = board.changeCount
    press(byID("audit-copy-selected"))
    guard board.changeCount != before, let text = board.string(forType: .string),
          let rows = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]],
          !rows.isEmpty, rows.allSatisfy({ $0["id"] is String && $0["host"] is String }) else {
        fail("The selected audit rows were not copied")
    }
    do { try text.write(to: evidence.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    catch { fail("Could not save fixture copy: \(error)") }
}

// MARK: - Save panel

func panelWindows() -> [AXUIElement] {
    windows().filter { window in
        let role = string(window, kAXRoleAttribute)
        guard role == "AXWindow" || role == "AXSheet" || role == "AXDialog" else { return false }
        let sub = string(window, kAXSubroleAttribute)
        if sub == "AXStandardWindow" && string(window, kAXTitleAttribute).contains("Agent2SSH") { return false }
        return true
    }
}

func findSaveNameField() -> AXUIElement? {
    // Expanded panels also expose previously exported files as editable
    // cells. Never choose a field by matching a file extension.
    for window in panelWindows() {
        if let field = first(window, where: {
            string($0, kAXRoleAttribute) == "AXTextField" &&
            string($0, kAXIdentifierAttribute) == "saveAsNameTextField"
        }) { return field }
    }
    return nil
}

func waitPanelNameField(timeout: TimeInterval = 15) -> AXUIElement {
    wait("保存面板名称字段", timeout: timeout) { findSaveNameField() }
}

func setPanelName(_ name: String, field: AXUIElement) {
    let result = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFString)
    if result != .success {
        // Fall back to keyboard editing in the focused name field.
        key(0, flags: .maskCommand)
        typeText(name)
    }
    Thread.sleep(forTimeInterval: 0.2)
    let current = string(field, kAXValueAttribute)
    if current != name {
        fail("无法设置保存文件名：期望 \(name) 实际 \(current)")
    }
}

func finishSavePanel(filename: String, directory: URL, expectedFile: URL?,
                     waitForFile: Bool = true) {
    _ = waitPanelNameField()
    // Only save once AppKit confirms the fixture folder. Never use the
    // user's last save location if the Go to Folder shortcut was missed.
    func atDestination() -> Bool {
        panelWindows().contains { window in
            first(window, where: { item in
                guard ["AXPopUpButton", "AXMenuButton"].contains(string(item, kAXRoleAttribute)) else { return false }
                return [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains {
                    string(item, $0) == directory.lastPathComponent
                }
            }) != nil
        }
    }
    if !atDestination() {
        ensureActive()
        if let disclosure = firstInApp(where: { string($0, kAXIdentifierAttribute) == "NS_OPEN_SAVE_DISCLOSURE_TRIANGLE" }),
           string(disclosure, kAXDescriptionAttribute).contains("more") {
            press(disclosure)
        }
        guard nsApp?.isActive == true, findSaveNameField() != nil else { fail("Lost save panel focus") }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 5, keyDown: down)
            event?.flags = [.maskCommand, .maskShift]
            event?.post(tap: .cgSessionEventTap)
        }
        Thread.sleep(forTimeInterval: 0.6)
        guard let field = attribute(app, kAXFocusedUIElementAttribute),
              CFGetTypeID(field) == AXUIElementGetTypeID() else { fail("Go to Folder has no input") }
        let pathField = field as! AXUIElement
        let fieldID = string(pathField, kAXIdentifierAttribute)
        let role = string(pathField, kAXRoleAttribute)
        guard fieldID != "saveAsNameTextField", ["AXTextField", "AXComboBox"].contains(role) else {
            fail("Go to Folder did not open: \(role) / \(fieldID)")
        }
        // Use actual key events so the Open/Save service updates the
        // selected completion as well as the AX value of the text field.
        guard fieldID == "PathTextField" else { fail("Unexpected go-to responder") }
        func send(_ code: CGKeyCode, flags: CGEventFlags = [], text: String = "") {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                fail("Fixture lost keyboard focus")
            }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                event?.flags = flags
                if down, !text.isEmpty {
                    var chars = Array(text.utf16)
                    event?.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
                }
                event?.post(tap: .cgSessionEventTap)
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        // The first text event can race the system's initial selection.
        // Retry only path entry, and only while the same sheet has focus.
        for _ in 0..<3 {
            guard let focused = attribute(app, kAXFocusedUIElementAttribute), CFEqual(focused, pathField) else {
                fail("Go to Folder lost focus")
            }
            send(0, flags: .maskCommand)
            Thread.sleep(forTimeInterval: 0.15)
            for component in directory.path.split(separator: "/") {
                send(0, text: "/" + component)
            }
            Thread.sleep(forTimeInterval: 0.3)
            if string(pathField, kAXValueAttribute) == directory.path { break }
        }
        guard string(pathField, kAXValueAttribute) == directory.path else { fail("Wrong folder selection") }
        _ = byID(directory.path, timeout: 4)
        send(36)
        Thread.sleep(forTimeInterval: 1)
    }
    guard atDestination() else { fail("Save panel did not navigate to the fixture folder") }
    let again = waitPanelNameField()
    setPanelName(filename, field: again)
    key(36) // Return -> save
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        if waitForFile, let expectedFile, FileManager.default.fileExists(atPath: expectedFile.path) {
            Thread.sleep(forTimeInterval: 0.3)
            return
        }
        if !waitForFile, findSaveNameField() == nil {
            Thread.sleep(forTimeInterval: 0.3)
            return
        }
        // Some panels need an explicit default-button press if Return focused
        // something else.
        if findSaveNameField() != nil,
           let button = firstInApp(where: { element in
               string(element, kAXRoleAttribute) == "AXButton" &&
                   ["Save", "保存", "存储"].contains(string(element, kAXTitleAttribute))
           }) {
            _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }
    if waitForFile, let expectedFile {
        fail("保存面板未写出文件：\(expectedFile.path)")
    } else if findSaveNameField() != nil {
        fail("保存面板未关闭")
    }
}

func cancelSavePanel() {
    _ = waitPanelNameField()
    // Escape in an expanded save dialog may dismiss an editor or popover.
    // Act on the panel's own Cancel button instead.
    let cancel = wait("save panel cancel button") {
        panelWindows().compactMap { window in
            first(window, where: { string($0, kAXIdentifierAttribute) == "CancelButton" })
        }.first
    }
    press(cancel)
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
        if findSaveNameField() == nil { return }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fail("取消保存面板失败")
}

// MARK: - Row selection

func selectRows(_ ids: [String]) {
    ensureActive()
    let table = byID("audit-list")
    // SwiftUI can flatten the parent chain for a static cell. Resolve
    // selection from the actual AXRows supplied by this specific outline.
    guard let all = attribute(table, kAXRowsAttribute) as? [AXUIElement] else {
        fail("Audit list did not expose its rows")
    }
    let rows = ids.map { id -> AXUIElement in
        guard let row = all.first(where: { row in
            first(row, where: { string($0, kAXIdentifierAttribute) == "audit-entry-" + id }) != nil
        }) else { fail("Missing audit row: \(id)") }
        return row
    }
    let result = AXUIElementSetAttributeValue(table, kAXSelectedRowsAttribute as CFString, rows as CFArray)
    if result != .success {
        fail("设置多选失败：\(result.rawValue)，table role=\(string(table, kAXRoleAttribute))")
    }
    Thread.sleep(forTimeInterval: 0.5)
}

func dumpProbe(_ name: String) {
    try? dumpAXText().write(to: evidence.appendingPathComponent(name), atomically: true, encoding: .utf8)
}

func loadPlan() -> [String: Any] {
    let url = root.appendingPathComponent("plan.json")
    guard let data = try? Data(contentsOf: url),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        fail("缺少 plan.json：\(url.path)")
        exit(1)
    }
    return object
}

func writeProxyMode(_ mode: String) {
    try? mode.write(to: root.appendingPathComponent("proxy-mode"), atomically: true, encoding: .utf8)
}

func setWindowSize(_ size: CGSize) {
    guard let window = windows().first(where: { string($0, kAXSubroleAttribute) == "AXStandardWindow" }) ?? windows().first else {
        fail("找不到主窗口")
        return
    }
    var target = size
    guard let value = AXValueCreate(.cgSize, &target) else { return }
    let result = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
    if result != .success {
        fail("设置窗口大小失败：\(result.rawValue)")
    }
    Thread.sleep(forTimeInterval: 0.7)
}

func windowSize() -> CGSize {
    guard let window = windows().first(where: { string($0, kAXSubroleAttribute) == "AXStandardWindow" }) ?? windows().first,
          let value = attribute(window, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else {
        return .zero
    }
    var size = CGSize.zero
    AXValueGetValue(value as! AXValue, .cgSize, &size)
    return size
}

// MARK: - Main script

guard AXIsProcessTrusted() else {
    fputs("NOT_TRUSTED: accessibility permission required\n", stderr)
    exit(3)
}
ensureActive()

if mode == "probe" {
    _ = byID("top-chrome", timeout: 25)
    press(byID("page-audit"))
    _ = byID("audit-applied-scope", timeout: 20)
    Thread.sleep(forTimeInterval: 0.8)
    try? dumpAXText().write(to: evidence.appendingPathComponent("ax-probe.txt"), atomically: true, encoding: .utf8)
    screenshot("probe-audit")
    press(byID("audit-export-menu"))
    Thread.sleep(forTimeInterval: 0.6)
    try? dumpAXText().write(to: evidence.appendingPathComponent("ax-probe-menu.txt"), atomically: true, encoding: .utf8)
    let item = byTitlePrefix("导出 服务端条件 · JSONL", roles: ["AXMenuItem", "AXButton"])
    press(item)
    Thread.sleep(forTimeInterval: 1.2)
    let panelDump = dumpAXText()
    try? panelDump.write(to: evidence.appendingPathComponent("ax-probe-savepanel.txt"), atomically: true, encoding: .utf8)
    key(53)
    Thread.sleep(forTimeInterval: 0.5)
    print("PROBE_WINDOWS \(windows().map { string($0, kAXTitleAttribute) })")
    exit(0)
}

let plan = loadPlan()
let planTargets = plan["targets"] as? [String: String] ?? [:]
guard let redactedID = planTargets["redacted"],
      let multilineID = planTargets["multiline"],
      let sameTSID = planTargets["same_ts"] else {
    fail("plan 缺少 targets")
    exit(1)
}

// 1. Open the audit page, check the first 50 displayed records and load the rest.
_ = byID("top-chrome", timeout: 25)
press(byID("page-audit"))
_ = byID("audit-applied-scope", timeout: 20)
let defaultLoaded = plan["defaultLoaded"] as? Int ?? 0
let defaultShown = plan["defaultShown"] as? Int ?? 0
let initialStatus = waitText("audit-status", contains: "显示 \(defaultShown)", timeout: 25)
report["initialStatus"] = initialStatus
report["initialCapNote"] = textByID("audit-cap-note")
report["initialAppliedScope"] = textByID("audit-applied-scope")
report["initialSelectionSummary"] = textByID("audit-selection-summary")
report["initialColumns"] = textByID("audit-column-header")
screenshot("01-audit-default-page")
press(byID("audit-load-more"))
report["progressiveStatus"] = waitText("audit-status", contains: "显示 \(defaultLoaded)", timeout: 10)

// Chart facets filter the same sample, including the rows below the first page.
press(byID("audit-charts-open"))
press(byID("audit-chart-risk-low"))
let riskCount = plan["lowRiskCount"] as? Int ?? -1
report["riskChartStatus"] = waitText("audit-status", contains: "匹配 \(riskCount) ·", timeout: 10)
press(byID("audit-chart-source-mcp"))
let sourceCount = plan["lowRiskMCPCount"] as? Int ?? -1
report["sourceChartStatus"] = waitText("audit-status", contains: "匹配 \(sourceCount) ·", timeout: 10)
press(byID("audit-chart-host-alpha"))
let hostCount = plan["lowRiskMCPAlphaCount"] as? Int ?? -1
report["hostChartStatus"] = waitText("audit-status", contains: "匹配 \(hostCount) ·", timeout: 10)
press(byID("audit-clear-local-filters"))
_ = waitText("audit-status", contains: "匹配 \(defaultLoaded) ·", timeout: 10)
press(byID("audit-charts-close"))

// 2. Column toggle + restore defaults.
press(byID("audit-columns-menu"))
_ = byExactTitle("来源", roles: ["AXMenuItem", "AXButton", "AXCheckBox"])
press(byExactTitle("来源", roles: ["AXMenuItem", "AXButton", "AXCheckBox"]))
Thread.sleep(forTimeInterval: 0.4)
let columnsWithoutSource = textByID("audit-column-header")
report["columnsWithoutSource"] = columnsWithoutSource
if columnsWithoutSource.contains("来源") {
    fail("隐藏来源列后表头仍显示来源：\(columnsWithoutSource)")
}
press(byID("audit-columns-menu"))
let resetItem = wait("恢复默认列") {
    firstInApp(where: { element in
        ["AXMenuItem", "AXButton", "AXCheckBox"].contains(string(element, kAXRoleAttribute)) &&
            [string(element, kAXTitleAttribute), string(element, kAXDescriptionAttribute),
             string(element, kAXValueAttribute)].contains("恢复默认列")
    })
}
press(resetItem)
Thread.sleep(forTimeInterval: 0.4)
let columnsRestored = textByID("audit-column-header")
report["columnsRestored"] = columnsRestored
if !columnsRestored.contains("来源") {
    fail("恢复默认列后表头缺少来源：\(columnsRestored)")
}
screenshot("02-audit-columns")

// 3. Narrow window folds columns without changing preferences.
let originalSize = windowSize()
report["windowSizeOriginal"] = "\(Int(originalSize.width))x\(Int(originalSize.height))"
// A 950pt window folds both sidebars, leaving a *wide* audit table.
// At 1000pt only approvals can dock. Measure the actual audit viewport.
setWindowSize(CGSize(width: 1000, height: 680))
let openApprovals = firstInApp { string($0, kAXIdentifierAttribute) == "approval-count" } == nil
if openApprovals { press(byID("toggle-approvals")) }

Thread.sleep(forTimeInterval: 0.7)
if let size = attribute(byID("audit-list"), kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() {
    var measured = CGSize.zero
    AXValueGetValue(size as! AXValue, .cgSize, &measured)
    report["auditViewportWidth"] = measured.width
}
report["narrowNote"] = waitText("audit-narrow-columns", contains: "窄窗已自动收起列", timeout: 8)
report["narrowColumns"] = textByID("audit-column-header")
screenshot("03-audit-narrow")
if openApprovals { press(byID("toggle-approvals")) }
setWindowSize(originalSize)
if firstInApp(where: { string($0, kAXIdentifierAttribute) == "approval-count" }) != nil {
    press(byID("toggle-approvals"))
}
waitGone("audit-narrow-columns", timeout: 8, "窄窗收起提示")
report["columnsAfterWiden"] = textByID("audit-column-header")

// 4. Draft vs applied filters: type a host without querying.
setField("audit-host", "alpha", label: "主机别名")
let draftNote = waitText("audit-draft-note", contains: "筛选草稿尚未提交", timeout: 8)
report["draftNote"] = draftNote
report["appliedScopeBeforeQuery"] = textByID("audit-applied-scope")
if textByID("audit-applied-scope").contains("alpha") {
    fail("未提交草稿不应出现在已应用服务端条件中")
}
press(byID("audit-query"))
let alphaLoaded = plan["alphaCount"] as? Int ?? 0
let alphaStatus = waitText("audit-status", contains: "已载入 \(alphaLoaded) / 5000", timeout: 20)
waitTextGone("audit-draft-note", contains: "筛选草稿尚未提交")
report["alphaStatus"] = alphaStatus
report["alphaAppliedScope"] = textByID("audit-applied-scope")
report["alphaCapNote"] = textByID("audit-cap-note")
screenshot("04-audit-alpha-filtered")

// 5. Server export JSONL + CSV with the applied alpha filter.
let serverJSONL = plan["server_jsonl"] as? String ?? "server-filtered.jsonl"
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · JSONL")
finishSavePanel(filename: serverJSONL, directory: outdir,
                expectedFile: outdir.appendingPathComponent(serverJSONL))
let noticeJSONL = waitText("audit-export-notice", contains: "已导出", timeout: 20)
report["serverJSONLNotice"] = noticeJSONL
let serverCSV = plan["server_csv"] as? String ?? "server-filtered.csv"
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · CSV")
finishSavePanel(filename: serverCSV, directory: outdir,
                expectedFile: outdir.appendingPathComponent(serverCSV))
let noticeCSV = waitText("audit-export-notice", contains: serverCSV, timeout: 20)
report["serverCSVNotice"] = noticeCSV
screenshot("05-audit-server-exported")

// 6. Unsubmitted draft does not change the server export scope: applied stays
//    alpha while the field says beta; export still uses the applied alpha.
setField("audit-host", "beta", label: "主机别名(草稿)")
_ = waitText("audit-draft-note", contains: "筛选草稿尚未提交", timeout: 8)
report["draftScopePrompt"] = textByID("audit-export-scope")
let draftJSONL = plan["draft_jsonl"] as? String ?? "draft-ignored.jsonl"
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · JSONL")
finishSavePanel(filename: draftJSONL, directory: outdir,
                expectedFile: outdir.appendingPathComponent(draftJSONL))
let noticeDraft = waitText("audit-export-notice", contains: draftJSONL, timeout: 20)
report["draftIgnoredNotice"] = noticeDraft
screenshot("06-audit-draft-ignored")

// 7. Restore the default sample, then apply the local-only result filter.
setField("audit-host", "", label: "主机别名(清空)")
press(byID("audit-query"))
_ = waitText("audit-status", contains: "显示 \(defaultShown)", timeout: 20)
choosePicker(id: "audit-result-filter", option: "出错")
let resultNote = waitText("audit-result-filter-note", contains: "本地样本筛选", timeout: 10)
report["resultFilterNote"] = resultNote
let errorVisible = plan["errorVisible"] as? Int ?? 0
let resultStatus = waitText("audit-status", contains: "显示 \(errorVisible)", timeout: 10)
report["errorFilteredStatus"] = resultStatus
let errorScope = waitText("audit-export-scope", contains: "已禁用", timeout: 8)
report["errorFilteredExportScope"] = errorScope
screenshot("07-audit-result-filter")

// Server export items are disabled while the local result filter is active.
press(byID("audit-export-menu"))
Thread.sleep(forTimeInterval: 0.5)
let disabledServerItem = firstInApp(where: { element in
    ["AXMenuItem", "AXButton"].contains(string(element, kAXRoleAttribute)) &&
        [string(element, kAXTitleAttribute), string(element, kAXDescriptionAttribute),
         string(element, kAXValueAttribute)].contains { $0.hasPrefix("导出 服务端条件 · JSONL") }
})
if let disabledServerItem {
    let enabled = attribute(disabledServerItem, kAXEnabledAttribute) as? Bool ?? false
    report["serverExportEnabledWithLocalFilter"] = enabled
    if enabled { fail("本地结果筛选生效时服务端导出不应可用（避免默默放宽筛选）") }
} else {
    fail("导出菜单中找不到服务端导出项")
}
key(53) // dismiss menu
Thread.sleep(forTimeInterval: 0.3)

// 8. Local visible CSV export under the local result filter.
let localCSV = plan["local_csv"] as? String ?? "local-visible-error.csv"
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 表格已显示项（\(errorVisible) 条） · CSV")
finishSavePanel(filename: localCSV, directory: outdir,
                expectedFile: outdir.appendingPathComponent(localCSV))
let localNotice = waitText("audit-export-notice", contains: localCSV, timeout: 20)
report["localCSVNotice"] = localNotice

// 9. Select all currently visible rows (the result-filtered set) and copy JSON.
report["resultSelectionBefore"] = textByID("audit-selection-summary")
press(byID("audit-select-all"))
let selectionAll = waitText("audit-selection-summary", contains: "已选 \(errorVisible) 条", timeout: 8)
report["selectionAllVisible"] = selectionAll
copySelected("clipboard-all-visible.json")
let copyAllNotice = waitText("audit-bulk-notice", contains: "已复制所选", timeout: 8)
report["copyAllVisibleNotice"] = copyAllNotice
screenshot("08-audit-select-all-visible")

// 10. Clear the local result filter; select-all again toggles to none, then a
//     three-row multi-selection by record ID and copy its JSON.
choosePicker(id: "audit-result-filter", option: "全部")
waitTextGone("audit-result-filter-note", contains: "本地样本筛选")
_ = waitText("audit-status", contains: "显示 \(defaultShown)", timeout: 10)
// Current selection still contains the visible error rows; click "全选当前可见"
// until the summary says none selected, then select exactly three rows.
report["selectionAfterClearFilter"] = textByID("audit-selection-summary")
for _ in 0..<3 {
    if textByID("audit-selection-summary").contains("已选 0 条") { break }
    press(byID("audit-select-all"))
    Thread.sleep(forTimeInterval: 0.3)
}
report["selectionCleared"] = textByID("audit-selection-summary")
selectRows([redactedID, sameTSID, multilineID])
let selectionThree = waitText("audit-selection-summary", contains: "已选 3 条", timeout: 8)
report["selectionThree"] = selectionThree
copySelected("clipboard-selected.json")
let copySelectedNotice = waitText("audit-bulk-notice", contains: "已复制所选 3 条", timeout: 8)
report["copySelectedNotice"] = copySelectedNotice
screenshot("09-audit-selected-three")

// The single-record detail stays separate from selection; its copy-command
// action is present and was not triggered by selecting or copying.
report["detailVisible"] = exists("audit-detail")

// 11. Fault handling through the real UI. The proxy is switched per request.
let deniedFile = outdir.appendingPathComponent("denied.jsonl")
writeProxyMode("deny403")
Thread.sleep(forTimeInterval: 0.2)
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · JSONL")
finishSavePanel(filename: "denied.jsonl", directory: outdir, expectedFile: deniedFile, waitForFile: false)
Thread.sleep(forTimeInterval: 0.2)
let deniedNotice = waitText("audit-export-notice", contains: "403", timeout: 15)
report["deniedNotice"] = deniedNotice
if FileManager.default.fileExists(atPath: deniedFile.path) { fail("403 导出不应写入文件") }

let oldFile = outdir.appendingPathComponent("old.jsonl")
writeProxyMode("old404")
Thread.sleep(forTimeInterval: 0.2)
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · JSONL")
finishSavePanel(filename: "old.jsonl", directory: outdir, expectedFile: oldFile, waitForFile: false)
Thread.sleep(forTimeInterval: 0.2)
let oldNotice = waitText("audit-export-notice", contains: "404", timeout: 15)
report["oldNotice"] = oldNotice
if FileManager.default.fileExists(atPath: oldFile.path) { fail("404 导出不应写入文件") }

writeProxyMode("fail500")
Thread.sleep(forTimeInterval: 0.2)
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · JSONL")
let failFile = outdir.appendingPathComponent("fail.jsonl")
finishSavePanel(filename: "fail.jsonl", directory: outdir, expectedFile: failFile, waitForFile: false)
Thread.sleep(forTimeInterval: 0.2)
let failNotice = waitText("audit-export-notice", contains: "导出失败", timeout: 15)
report["failNotice"] = failNotice
if FileManager.default.fileExists(atPath: failFile.path) { fail("500 导出不应写入文件") }
screenshot("10-audit-export-failure")

// Cancel the save panel: no request, no file, explicit notice.
writeProxyMode("normal")
Thread.sleep(forTimeInterval: 0.2)
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · JSONL")
cancelSavePanel()
let cancelNotice = waitText("audit-export-notice", contains: "已取消导出", timeout: 10)
report["cancelNotice"] = cancelNotice
if FileManager.default.fileExists(atPath: outdir.appendingPathComponent("agent2ssh-audit-filtered-cancel.jsonl").path) {
    fail("取消保存不应生成文件")
}

// 12. Daemon switch while an export response is held: the late reply must be
//     discarded and never written. The fixture's proxy buffers the response,
//     Python restarts the daemon at a new pid, and this driver releases the
//     held reply after the switch notice appears.
writeProxyMode("delay")
Thread.sleep(forTimeInterval: 0.2)
let switchFile = outdir.appendingPathComponent("switch-late.jsonl")
pressMenu(menuID: "audit-export-menu", itemPrefix: "导出 服务端条件 · JSONL")
finishSavePanel(filename: "switch-late.jsonl", directory: outdir, expectedFile: switchFile, waitForFile: false)
let switchNotice = waitText("audit-export-notice", contains: "daemon 已切换", timeout: 25)
report["switchNotice"] = switchNotice
try? Data().write(to: root.appendingPathComponent("release-export"))
Thread.sleep(forTimeInterval: 1.0)
if FileManager.default.fileExists(atPath: switchFile.path) {
    fail("daemon 切换后的迟到响应不得写入文件")
}
let noticeAfterRelease = textByID("audit-export-notice")
report["switchNoticeAfterRelease"] = noticeAfterRelease
if !noticeAfterRelease.contains("daemon 已切换") {
    fail("迟到响应覆盖了 daemon 切换提示：\(noticeAfterRelease)")
}
screenshot("11-audit-switch-late")

writeReport()
print("UI_DRIVER_OK steps=12")
exit(0)
