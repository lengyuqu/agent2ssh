import AppKit
import ApplicationServices
import Foundation

/// F43 real-window driver for the packaged macOS app.
///
/// Talks only to the isolated fixture PID on argv[1] through macOS
/// Accessibility. Modes:
///   open-detail-a <pid> <evidence> <targetA> <targetB>
///   stale-row-b    <pid> <evidence> <targetA> <targetB>
///   recreated-b    <pid> <evidence> <targetA> <targetB>
///   after-refresh  <pid> <evidence> <targetA> <targetB>
///   terminal-shot  <out.png>
let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    fputs("usage: f43-container-terminal-ui.swift <mode> ...\n", stderr)
    exit(2)
}
let mode = arguments[1]
let evidence: URL
let pid: Int32
let targetA: String
let targetB: String

func terminalApplication() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal")
        .first(where: { !$0.isTerminated })
}

func axAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func axString(_ element: AXUIElement, _ name: String) -> String {
    axAttribute(element, name) as? String ?? ""
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func terminalAX() -> (NSRunningApplication, AXUIElement)? {
    guard let app = terminalApplication() else { return nil }
    return (app, AXUIElementCreateApplication(app.processIdentifier))
}

func terminalTextAreas(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 20 else { return [] }
    var result: [AXUIElement] = []
    if axString(element, kAXRoleAttribute) == "AXTextArea" { result.append(element) }
    for child in axChildren(element) { result += terminalTextAreas(child, depth: depth + 1) }
    return result
}

func terminalWindowText() -> String {
    guard let (_, app) = terminalAX() else { return "" }
    let windows = (axAttribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    var chunks: [String] = []
    for window in windows {
        for area in terminalTextAreas(window) {
            let value = axString(area, kAXValueAttribute)
            if !value.isEmpty { chunks.append(value) }
        }
    }
    return chunks.joined(separator: "\n")
}

if mode == "terminal-text" {
    print(terminalWindowText())
    exit(0)
}

if mode == "terminal-windows" {
    guard let terminal = terminalApplication() else { print(0); exit(0) }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [[String: Any]] ?? []
    let count = windows.filter { item in
        guard (item[kCGWindowOwnerPID as String] as? Int32) == terminal.processIdentifier,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
        return rect.width * rect.height > 10_000
    }.count
    print(count)
    exit(0)
}

if mode == "quit-empty-fixture-terminal" {
    guard arguments.count == 3, let expected = Int32(arguments[2]) else { exit(2) }
    if let (terminal, ax) = terminalAX(), terminal.processIdentifier == expected,
       let windows = axAttribute(ax, kAXWindowsAttribute) as? [AXUIElement], windows.isEmpty {
        _ = terminal.terminate()
    }
    exit(0)
}

if mode == "terminal-type" {
    guard arguments.count >= 4, let returnKey = Int(arguments[3]) else { exit(2) }
    guard let (terminal, _) = terminalAX() else {
        fputs("Terminal is not running\n", stderr)
        exit(1)
    }
    _ = terminal.activate(options: [.activateAllWindows])
    Thread.sleep(forTimeInterval: 0.6)
    let text = arguments[2]
    let units = Array(text.utf16)
    let source = CGEventSource(stateID: .hidSystemState)
    if !units.isEmpty {
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        down?.postToPid(terminal.processIdentifier)
        Thread.sleep(forTimeInterval: 0.08)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        up?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        up?.postToPid(terminal.processIdentifier)
        Thread.sleep(forTimeInterval: 0.2)
    }
    if returnKey != 0 {
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true)
        keyDown?.postToPid(terminal.processIdentifier)
        Thread.sleep(forTimeInterval: 0.05)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)
        keyUp?.postToPid(terminal.processIdentifier)
    }
    print("PASS terminal typed")
    exit(0)
}

if mode == "terminal-close" {
    guard let (app, ax) = terminalAX() else {
        print("PASS terminal already closed")
        exit(0)
    }
    _ = app.activate(options: [.activateAllWindows])
    Thread.sleep(forTimeInterval: 0.3)
    let windows = (axAttribute(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    for window in windows {
        // If Terminal is asking to terminate the running process, choose 终止
        // (Terminate) for our own test window before closing it.
        for child in axChildren(window) where axString(child, kAXRoleAttribute) == "AXSheet" {
            func findButton(_ element: AXUIElement, _ depth: Int = 0) -> AXUIElement? {
                guard depth < 12 else { return nil }
                if axString(element, kAXRoleAttribute) == "AXButton",
                   axString(element, kAXTitleAttribute) == "终止" {
                    return element
                }
                for sub in axChildren(element) {
                    if let hit = findButton(sub, depth + 1) { return hit }
                }
                return nil
            }
            if let button = findButton(child) {
                _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let current = (axAttribute(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
            let stillOpen = current.contains(where: { CFEqual($0, window) })
            if !stillOpen { break }
            if let closeButton = axAttribute(window, kAXCloseButtonAttribute),
               CFGetTypeID(closeButton) == AXUIElementGetTypeID() {
                _ = AXUIElementPerformAction(closeButton as! AXUIElement, kAXPressAction as CFString)
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
    }
    print("PASS terminal close")
    exit(0)
}

if mode == "terminal-shot" {
    guard arguments.count == 3 else { exit(2) }
    let out = URL(fileURLWithPath: arguments[2])
    guard let terminal = terminalApplication() else {
        fputs("no Terminal window to capture\n", stderr)
        exit(1)
    }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [[String: Any]] ?? []
    let terminalWindows = windows.compactMap { item -> (number: Int, area: CGFloat)? in
        guard (item[kCGWindowOwnerPID as String] as? Int32) == terminal.processIdentifier,
              let number = item[kCGWindowNumber as String] as? Int,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              rect.width * rect.height > 20_000 else { return nil }
        return (number, rect.width * rect.height)
    }.sorted { $0.area > $1.area }
    guard let main = terminalWindows.first else {
        fputs("no Terminal window to capture\n", stderr)
        exit(1)
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(main.number), out.path]
    try! process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, (try? Data(contentsOf: out))?.count ?? 0 > 10_000 else {
        fputs("screencapture failed for Terminal window\n", stderr)
        exit(1)
    }
    print("PASS terminal screenshot \(out.path) window=\(main.number) count=\(terminalWindows.count)")
    exit(0)
}

guard arguments.count >= 6, let parsed = Int32(arguments[2]) else {
    fputs("usage: f43-container-terminal-ui.swift <mode> <pid> <evidence> <targetA> <targetB>\n", stderr)
    exit(2)
}
pid = parsed
evidence = URL(fileURLWithPath: arguments[3], isDirectory: true)
targetA = arguments[4]
targetB = arguments[5]

let app = AXUIElementCreateApplication(pid)
let nsApp = NSRunningApplication(processIdentifier: pid)

struct StepReport: Codable {
    var mode: String
    var pid: Int32
    var terminalWindows: Int
    var notice: String
    var error: String
    var detailAppeared: Bool
    var screenshots: [String]
    var steps: [String]
}

var report = StepReport(mode: mode, pid: pid, terminalWindows: 0, notice: "", error: "",
                        detailAppeared: false, screenshots: [], steps: [])

func saveReport() {
    if let data = try? JSONEncoder().encode(report) {
        try? data.write(to: evidence.appendingPathComponent("f43-ui-\(mode).json"))
    }
}

func note(_ message: String) {
    print("F43 UI: \(message)")
    fflush(stdout)
}

func fail(_ message: String) -> Never {
    report.steps.append("FAIL: \(message)")
    saveReport()
    dumpAX(evidence.appendingPathComponent("f43-fail-\(mode).ax"))
    fputs("F43 UI FAIL: \(message)\n", stderr)
    exit(1)
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    if let value = attribute(element, name) as? String { return value }
    if let value = attribute(element, name) as? NSNumber { return value.stringValue }
    return ""
}

func elementText(_ element: AXUIElement) -> String {
    let parts = [string(element, kAXValueAttribute), string(element, kAXTitleAttribute),
                 string(element, kAXDescriptionAttribute)]
    return parts.joined(separator: " ")
}

func role(_ element: AXUIElement) -> String { string(element, kAXRoleAttribute) }
func identifier(_ element: AXUIElement) -> String { string(element, kAXIdentifierAttribute) }

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
          let size = attribute(element, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(),
          CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    var dimensions = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &dimensions)
    return CGRect(origin: point, size: dimensions)
}

func roots() -> [AXUIElement] {
    var result: [AXUIElement] = []
    if let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] { result += windows }
    if let menuBar = attribute(app, kAXMenuBarAttribute) { result.append(menuBar as! AXUIElement) }
    return result
}

func descendants(_ element: AXUIElement) -> [AXUIElement] {
    var all: [AXUIElement] = []
    var seen = Set<Int>()
    func walk(_ current: AXUIElement, depth: Int) {
        guard depth < 45 else { return }
        for child in children(current) {
            let key = Int(CFHash(child))
            if seen.contains(key) { continue }
            seen.insert(key)
            all.append(child)
            walk(child, depth: depth + 1)
        }
    }
    walk(element, depth: 0)
    return all
}

func allElements() -> [AXUIElement] {
    var result: [AXUIElement] = []
    for root in roots() {
        result.append(root)
        result += descendants(root)
    }
    return result
}

func find(_ predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    allElements().first(where: predicate)
}

func byID(_ id: String, timeout: TimeInterval = 20) -> AXUIElement {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let element = find({ identifier($0) == id }) { return element }
        Thread.sleep(forTimeInterval: 0.15)
    }
    fail("missing accessibility identifier \(id)")
}

func waitForText(identifier id: String, containing needle: String, timeout: TimeInterval = 20) -> String {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let element = find({ identifier($0) == id }) {
            let text = elementText(element)
            if text.contains(needle) { return text }
        }
        Thread.sleep(forTimeInterval: 0.15)
    }
    let current = find({ identifier($0) == id }).map(elementText) ?? "missing"
    fail("text \(id) never contained \(needle); current=\(current)")
}

func dumpAX(_ url: URL) {
    var lines: [String] = []
    func walk(_ element: AXUIElement, depth: Int) {
        guard depth < 20 else { return }
        let pad = String(repeating: "  ", count: depth)
        lines.append("\(pad)\(role(element)) id=\(identifier(element)) text=\(elementText(element).replacingOccurrences(of: "\n", with: " ")) frame=\(frame(element).map { NSStringFromRect($0) } ?? "-")")
        for child in children(element) { walk(child, depth: depth + 1) }
    }
    for root in roots() { walk(root, depth: 0) }
    try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
}

func activate() {
    let axApp = AXUIElementCreateApplication(pid)
    for _ in 0..<4 {
        nsApp?.activate(options: [.activateAllWindows])
        _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString,
                                         kCFBooleanTrue)
        if let windows = attribute(axApp, kAXWindowsAttribute) as? [AXUIElement],
           let window = windows.first {
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        Thread.sleep(forTimeInterval: 0.4)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return }
    }
}

func terminalWindows() -> Int {
    guard let terminal = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.apple.Terminal").first(where: { !$0.isTerminated }) else { return 0 }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.filter { item in
        guard (item[kCGWindowOwnerPID as String] as? Int32) == terminal.processIdentifier,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              (item[kCGWindowLayer as String] as? Int) == 0 else { return false }
        return rect.width * rect.height > 10_000
    }.count
}

func postPointer(_ event: CGEvent, at point: CGPoint) {
    var hit: AXUIElement?
    var owner: pid_t = 0
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    let covering = windows.first(where: { item in
        guard (item[kCGWindowLayer as String] as? Int ?? 0) == 0,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
        return rect.contains(point)
    })
    guard let window = covering, window[kCGWindowOwnerPID as String] as? Int32 == pid,
          let number = window[kCGWindowNumber as String] as? Int64,
          AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x),
                                           Float(point.y), &hit) == .success,
          let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid else {
        let owner = (covering?[kCGWindowOwnerName as String] as? String) ?? "none"
        fail("app is not frontmost at pointer target \(point); covering=\(owner)")
    }
    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
    event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.post(tap: .cgSessionEventTap)
}

func clickElement(_ element: AXUIElement) {
    guard let rect = frame(element), rect.width > 1, rect.height > 1 else {
        fail("no frame for click id=\(identifier(element))")
    }
    let point = CGPoint(x: rect.midX, y: rect.midY)
    let source = CGEventSource(stateID: .hidSystemState)
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: .left) else { continue }
        postPointer(event, at: point)
        Thread.sleep(forTimeInterval: 0.05)
    }
    Thread.sleep(forTimeInterval: 0.35)
}

func press(_ element: AXUIElement) {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard result == .success else {
        fail("AXPress failed: \(result.rawValue) id=\(identifier(element))")
    }
    Thread.sleep(forTimeInterval: 0.4)
}

func screenshot(_ name: String) {
    let candidates = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] ?? []
    let mine = candidates.compactMap { item -> (number: Int, area: CGFloat)? in
        guard item[kCGWindowOwnerPID as String] as? Int32 == pid,
              let number = item[kCGWindowNumber as String] as? Int,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
        return (number, rect.width * rect.height)
    }.filter { $0.area > 10_000 }
    guard let main = mine.max(by: { $0.area < $1.area }) else {
        fail("no app window for screenshot \(name)")
    }
    let path = evidence.appendingPathComponent("f43-\(name).png")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(main.number), path.path]
    try! process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, (try? Data(contentsOf: path))?.count ?? 0 > 10_000 else {
        fail("screencapture failed for \(name)")
    }
    report.screenshots.append(path.lastPathComponent)
    note("screenshot \(path.lastPathComponent)")
}

func openActivityContainers() {
    activate()
    let activity = byID("page-activity")
    press(activity)
    _ = byID("activity-section", timeout: 15)
    // Segmented picker segments are AXRadioButton/AXButton children with the
    // localized title. Press the 容器 segment; fall back to a coordinate click.
    let deadline = Date().addingTimeInterval(8)
    var pressed = false
    while Date() < deadline && !pressed {
        if let segment = find({ element in
            let r = role(element)
            guard r == "AXRadioButton" || r == "AXButton" else { return false }
            return elementText(element).contains("容器")
        }) {
            if AXUIElementPerformAction(segment, kAXPressAction as CFString) == .success {
                pressed = true
                break
            }
            clickElement(segment)
            pressed = true
            break
        }
        Thread.sleep(forTimeInterval: 0.2)
    }
    guard pressed else { fail("container segment not found in activity picker") }
    Thread.sleep(forTimeInterval: 0.6)
    report.steps.append("activity containers segment opened")
}

func waitForRow(_ target: String) -> AXUIElement {
    let button = byID("containers-open-\(target)", timeout: 25)
    _ = button
    return byID("containers-row-\(target)", timeout: 10)
}

/// Click the row's blank header area (between the status pill and the copy
/// button, away from selectable text and action buttons) so SwiftUI's row
/// selection gesture receives the click.
func selectRow(_ row: AXUIElement) {
    activate()
    guard let rect = frame(row) else { fail("row has no frame for selection") }
    let point = CGPoint(x: rect.minX + rect.width * 0.55, y: rect.minY + 20)
    guard rect.contains(point) else { fail("selection point outside row \(rect)") }
    let source = CGEventSource(stateID: .hidSystemState)
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: .left) else { continue }
        postPointer(event, at: point)
        Thread.sleep(forTimeInterval: 0.05)
    }
    Thread.sleep(forTimeInterval: 0.5)
}

func currentText(_ id: String) -> String {
    find({ identifier($0) == id }).map(elementText) ?? ""
}

do {
    switch mode {
    case "docker-open-row":
        openActivityContainers()
        _ = waitForRow(targetB)
        _ = waitForRow(targetA)
        let open = byID("containers-open-\(targetA)", timeout: 10)
        press(open)
        report.notice = waitForText(identifier: "containers-launch-notice",
                                    containing: "已请求在 Terminal.app 中打开", timeout: 30)
        report.error = currentText("containers-launch-error")
        guard report.error.isEmpty else { fail("Docker target launch failed") }

    case "open-detail-a":
        let before = terminalWindows()
        openActivityContainers()
        _ = waitForRow(targetB)
        let row = waitForRow(targetA)
        report.steps.append("rows for both test containers visible")

        // Selecting the row (not a button) must only reveal details.
        selectRow(row)
        _ = byID("containers-detail-\(targetA)", timeout: 5)
        report.detailAppeared = true
        guard terminalWindows() == before else { fail("selecting a row opened a Terminal window") }
        report.steps.append("row selection shows details without launching")

        // Details entry: press Open in Terminal for target A.
        let detailOpen = byID("containers-detail-open-\(targetA)", timeout: 5)
        press(detailOpen)
        let notice = waitForText(identifier: "containers-launch-notice",
                                 containing: "已请求在 Terminal.app 中打开", timeout: 30)
        report.notice = notice
        report.error = currentText("containers-launch-error")
        guard notice.contains("不代表已进入容器") else { fail("notice omits the non-entry caveat: \(notice)") }
        guard report.error.isEmpty else { fail("unexpected launch error: \(report.error)") }
        report.terminalWindows = terminalWindows()
        screenshot("after-open-a")
        report.steps.append("detail open requested; notice shown")

    case "stale-row-b":
        activate()
        let before = terminalWindows()
        let open = byID("containers-open-\(targetB)", timeout: 10)
        guard terminalWindows() == before else { fail("Terminal changed before stale click") }
        press(open)
        let deadline = Date().addingTimeInterval(30)
        var text = ""
        while Date() < deadline {
            text = currentText("containers-launch-error")
            if !text.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        guard !text.isEmpty else { fail("stale target click produced no error") }
        report.error = text
        report.notice = currentText("containers-launch-notice")
        report.terminalWindows = terminalWindows()
        guard report.terminalWindows == before else { fail("stale click opened a Terminal window") }
        // Docker discovery may include unrelated local workloads.
        if !targetB.hasPrefix("docker_exec:") { screenshot("stale-target-error") }
        report.steps.append("stale row action refused without terminal")

    case "recreated-b":
        activate()
        let before = terminalWindows()
        let open = byID("containers-open-\(targetB)", timeout: 10)
        press(open)
        let text = waitForText(identifier: "containers-launch-error",
                               containing: "同名目标已被重建", timeout: 30)
        report.error = text
        report.notice = currentText("containers-launch-notice")
        report.terminalWindows = terminalWindows()
        guard report.terminalWindows == before else { fail("recreated target click opened a Terminal window") }
        screenshot("recreated-target-error")
        report.steps.append("recreated same-name target refused without terminal")

    case "after-refresh":
        activate()
        let before = terminalWindows()
        let refresh = byID("containers-refresh", timeout: 10)
        press(refresh)
        Thread.sleep(forTimeInterval: 2.0)
        _ = waitForRow(targetA)
        let row = waitForRow(targetB)
        selectRow(row)
        _ = byID("containers-detail-\(targetB)", timeout: 5)
        report.detailAppeared = true
        report.terminalWindows = terminalWindows()
        guard report.terminalWindows == before else { fail("refresh/select opened a Terminal window") }
        report.notice = currentText("containers-launch-notice")
        report.error = currentText("containers-launch-error")
        screenshot("after-refresh-select")
        report.steps.append("app still alive; refresh and selection did not launch")

    default:
        fail("unknown mode \(mode)")
    }
}

report.terminalWindows = terminalWindows()
saveReport()
print("PASS f43-ui-\(mode) terminalWindows=\(report.terminalWindows)")
