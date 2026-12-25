import AppKit
import ApplicationServices
import CryptoKit
import Foundation

let args = CommandLine.arguments

func fail(_ message: String) -> Never {
    fputs("M12 UI FAIL: \(message)\n", stderr)
    exit(1)
}

guard args.count >= 6, let pid = Int32(args[1]) else {
    fail("usage: m12-host-filter-ui.swift <pid> <evidence> <profile> <origin> <bundle-id> [--phase2|--inspect]")
}
let evidence = URL(fileURLWithPath: args[2], isDirectory: true)
let profile = URL(fileURLWithPath: args[3], isDirectory: true)
let origin = args[4]
let bundleID = args[5]
let inspectMode = args.contains("--inspect")
let phase2 = args.contains("--phase2")

let app = AXUIElementCreateApplication(pid)
let nsApp = NSRunningApplication(processIdentifier: pid)

var report: [String: Any] = [
    "pid": Int(pid),
    "bundle_id": bundleID,
    "origin": origin,
    "evidence": evidence.path,
    "steps": [],
]

func saveReport() {
    guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? data.write(to: evidence.appendingPathComponent(phase2 ? "ui-report-phase2.json" : "ui-report.json"))
}

func record(_ step: String, _ details: [String: Any] = [:]) {
    var entry = details
    entry["step"] = step
    entry["time"] = ISO8601DateFormatter().string(from: Date())
    var steps = report["steps"] as? [[String: Any]] ?? []
    steps.append(entry)
    report["steps"] = steps
}

func note(_ message: String) {
    print("M12: \(message)")
    fflush(stdout)
}

func pass(_ message: String) {
    print("PASS \(message)")
    fflush(stdout)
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

func descendants(_ element: AXUIElement) -> [AXUIElement] {
    var all: [AXUIElement] = []
    var visited: [AXUIElement] = []
    func walk(_ current: AXUIElement, depth: Int) {
        guard depth < 45 else { return }
        for child in children(current) {
            if visited.contains(where: { CFEqual($0, child) }) { continue }
            visited.append(child)
            all.append(child)
            walk(child, depth: depth + 1)
        }
    }
    walk(element, depth: 0)
    return all
}

func matchesIdentifier(_ element: AXUIElement, _ identifier: String) -> Bool {
    string(element, kAXIdentifierAttribute) == identifier
}

func find(id: String, timeout: TimeInterval = 12) -> AXUIElement? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let hit = descendants(app).first(where: { matchesIdentifier($0, id) }) {
            return hit
        }
        Thread.sleep(forTimeInterval: 0.12)
    }
    return nil
}

func knownIDs() -> String {
    descendants(app).compactMap { element -> String? in
        let ident = string(element, kAXIdentifierAttribute)
        guard ident.hasPrefix("host") || ident.hasPrefix("group-") || ident.hasPrefix("batch-") else { return nil }
        let role = string(element, kAXRoleAttribute)
        return "\(role) id=\(ident) value=\(elementText(element))"
    }.joined(separator: "\n")
}

func requireID(_ id: String, timeout: TimeInterval = 12, file: StaticString = #fileID, line: UInt = #line) -> AXUIElement {
    guard let element = find(id: id, timeout: timeout) else {
        fail("missing element \(id) (\(file):\(line))\nknown ids:\n\(knownIDs())")
    }
    return element
}

func elementText(_ element: AXUIElement) -> String {
    for key in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute, kAXHelpAttribute] {
        let value = string(element, key)
        if !value.isEmpty { return value }
    }
    return ""
}

func rowNames() -> [String] {
    var seen = Set<String>()
    var names: [String] = []
    for element in descendants(app) {
        let id = string(element, kAXIdentifierAttribute)
        guard id.hasPrefix("host-row-") else { continue }
        let name = String(id.dropFirst("host-row-".count))
        if seen.insert(name).inserted { names.append(name) }
    }
    return names
}

func findRow(_ name: String) -> AXUIElement? {
    descendants(app).first { matchesIdentifier($0, "host-row-\(name)") }
}

func intValue(_ id: String) -> Int {
    let value = string(requireID(id), kAXValueAttribute)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return Int(value) ?? -1
}

func waitUntil(_ label: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return }
        Thread.sleep(forTimeInterval: 0.15)
    }
    fail("timed out: \(label); rows=\(rowNames()) known:\n\(knownIDs())")
}

func expectRows(_ expected: [String], _ label: String, timeout: TimeInterval = 10) {
    let expectedSet = Set(expected)
    waitUntil(label, timeout: timeout) {
        let actual = rowNames()
        return Set(actual) == expectedSet && actual.count == expected.count
    }
    let actual = rowNames()
    record("rows:\(label)", ["expected": expected.sorted(), "actual": actual.sorted(),
                             "hit_count": intValue("host-match-count")])
    note("\(label): expected=\(expected.sorted()) actual=\(actual) count=\(intValue("host-match-count"))")
}

func expectHitCount(_ count: Int, _ label: String, timeout: TimeInterval = 8) {
    waitUntil("\(label) hit count \(count)") { intValue("host-match-count") == count }
    record("hit-count:\(label)", ["expected": count, "actual": intValue("host-match-count")])
}

func press(_ element: AXUIElement) {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    guard result == .success else {
        fail("AXPress failed: \(result.rawValue) id=\(string(element, kAXIdentifierAttribute))")
    }
    Thread.sleep(forTimeInterval: 0.35)
}

func activate() {
    _ = nsApp?.activate(options: [.activateAllWindows])
    Thread.sleep(forTimeInterval: 0.5)
}

// A PID-directed mouse event without a window number is ignored by
// SwiftUI gestures. Only post while the fixture actually owns the point.
func postPointer(_ event: CGEvent, at point: CGPoint) {
    var hit: AXUIElement?
    var owner: pid_t = 0
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    guard let window = windows.first(where: { item in
        guard item[kCGWindowLayer as String] as? Int == 0,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
        return rect.contains(point)
    }), window[kCGWindowOwnerPID as String] as? Int32 == pid,
          let number = window[kCGWindowNumber as String] as? Int64,
          AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x),
                                           Float(point.y), &hit) == .success,
          let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid else {
        fail("The fixture is not frontmost at the pointer target")
    }
    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
    event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.post(tap: .cgSessionEventTap)
}

func clickElement(_ element: AXUIElement, flags: CGEventFlags = [], file: StaticString = #fileID, line: UInt = #line) {
    guard let rect = frame(element), rect.width > 1, rect.height > 1 else {
        fail("no frame for click (\(file):\(line)) id=\(string(element, kAXIdentifierAttribute))")
    }
    let point = CGPoint(x: rect.midX, y: rect.midY)
    let source = CGEventSource(stateID: .hidSystemState)
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: .left) else { continue }
        event.flags = flags
        postPointer(event, at: point)
        Thread.sleep(forTimeInterval: 0.04)
    }
    Thread.sleep(forTimeInterval: 0.3)
}

func clickID(_ id: String) {
    if id == "host-search" {
        _ = AXUIElementSetAttributeValue(requireID(id), kAXFocusedAttribute as CFString, kCFBooleanTrue)
        return
    }
    press(requireID(id))
}

func clickRow(_ name: String, flags: CGEventFlags = []) {
    guard let row = findRow(name) else { fail("row \(name) not found for click") }
    clickElement(row, flags: flags)
}

func pressKey(_ keyCode: CGKeyCode, flags: CGEventFlags = []) {
    let source = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
    down?.flags = flags
    down?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.05)
    let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
    up?.flags = flags
    up?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.2)
}

func typeText(_ text: String, selectAllFirst: Bool = true) {
    if selectAllFirst { pressKey(0, flags: .maskCommand) }
    let units = Array(text.utf16)
    let source = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
    down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    down?.postToPid(pid)
    let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
    up?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.5)
}

func searchValue() -> String {
    string(requireID("host-search"), kAXValueAttribute)
}

func drag(from start: CGPoint, to end: CGPoint, steps: Int = 8) {
    let source = CGEventSource(stateID: .hidSystemState)
    func post(_ type: CGEventType, _ point: CGPoint, flags: CGEventFlags = []) {
        let event = CGEvent(mouseEventSource: source, mouseType: type,
                            mouseCursorPosition: point, mouseButton: .left)
        event?.flags = flags
        if let event { postPointer(event, at: point) }
    }
    post(.mouseMoved, start)
    Thread.sleep(forTimeInterval: 0.08)
    post(.leftMouseDown, start)
    Thread.sleep(forTimeInterval: 0.08)
    for index in 1...steps {
        let fraction = CGFloat(index) / CGFloat(steps)
        let point = CGPoint(x: start.x + (end.x - start.x) * fraction,
                            y: start.y + (end.y - start.y) * fraction)
        post(.leftMouseDragged, point)
        Thread.sleep(forTimeInterval: 0.04)
    }
    post(.leftMouseUp, end)
    Thread.sleep(forTimeInterval: 0.4)
}

func screenshot(_ name: String, file: StaticString = #fileID, line: UInt = #line) {
    let candidates = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let mine = candidates.compactMap { item -> (number: Int, area: CGFloat, layer: Int)? in
        guard item[kCGWindowOwnerPID as String] as? Int32 == pid,
              let number = item[kCGWindowNumber as String] as? Int,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
        return (number, rect.width * rect.height, item[kCGWindowLayer as String] as? Int ?? 0)
    }.filter { $0.area > 10_000 }
    guard let main = mine.max(by: { $0.area < $1.area }) else {
        fail("no app window for screenshot \(name) (\(file):\(line))")
    }
    let path = evidence.appendingPathComponent(name + ".png")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(main.number), path.path]
    try! process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, (try? Data(contentsOf: path).count) ?? 0 > 10_000 else {
        fail("screencapture failed for \(name)")
    }
    note("screenshot \(name).png (\(mine.map(\.number)))")
}

func menuItem(titled title: String, timeout: TimeInterval = 4) -> AXUIElement? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let items = descendants(app).filter { string($0, kAXRoleAttribute) == "AXMenuItem" }
        if let hit = items.first(where: { string($0, kAXTitleAttribute) == title || elementText($0) == title }) {
            return hit
        }
        Thread.sleep(forTimeInterval: 0.12)
    }
    return nil
}

func menuTitles() -> [String] {
    descendants(app).filter { string($0, kAXRoleAttribute) == "AXMenuItem" }
        .map { string($0, kAXTitleAttribute) }
        .filter { !$0.isEmpty }
}

func chooseMenuItem(_ title: String, file: StaticString = #fileID, line: UInt = #line) {
    guard let item = menuItem(titled: title) else {
        fail("menu item \(title) not found (\(file):\(line)); items=\(menuTitles())")
    }
    let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
    if result != .success {
        clickElement(item)
    }
    Thread.sleep(forTimeInterval: 0.4)
}

func openFilterMenu(_ attribute: String) {
    if find(id: "host-filter-panel", timeout: 1) == nil {
        press(requireID("host-filter-toggle"))
        _ = requireID("host-filter-panel")
    }
    clickID("host-filter-\(attribute)")
}

func chooseFilter(_ attribute: String, _ title: String) {
    openFilterMenu(attribute)
    chooseMenuItem(title)
}

func toggleDisplayField(_ title: String) {
    clickID("host-fields-menu")
    chooseMenuItem(title)
}

func sha256(_ url: URL) -> String {
    guard let data = try? Data(contentsOf: url) else { return "" }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func token() -> String {
    (try? String(contentsOf: profile.appendingPathComponent("daemon.token"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

func httpJSON(_ method: String, _ path: String, body: Any? = nil) -> (Int, Any?) {
    var request = URLRequest(url: URL(string: origin + path)!)
    request.httpMethod = method
    request.setValue("Bearer \(token())", forHTTPHeaderField: "Authorization")
    if let body {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    }
    let semaphore = DispatchSemaphore(value: 0)
    var status = -1
    var result: Any?
    URLSession.shared.dataTask(with: request) { data, response, _ in
        status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if let data, !data.isEmpty { result = try? JSONSerialization.jsonObject(with: data) }
        semaphore.signal()
    }.resume()
    _ = semaphore.wait(timeout: .now() + 10)
    return (status, result)
}

func hostNamesFromDaemon() -> [String] {
    let (status, result) = httpJSON("GET", "/hosts")
    guard status == 200, let rows = result as? [[String: Any]] else { return [] }
    return rows.compactMap { $0["name"] as? String }.sorted()
}

func rowsContainLabel(_ expected: String, inRow name: String) -> Bool {
    guard let row = findRow(name) else { return false }
    let blob = descendants(app).filter { CFEqual($0, row) || elementText($0).contains(expected) }.map(elementText).joined(separator: "\n")
    _ = blob
    return elementText(row).contains(expected) || descendants(row).contains { elementText($0).contains(expected) }
}

func rowLabel(_ name: String) -> String {
    guard let row = findRow(name) else { return "" }
    var parts = [elementText(row)]
    for child in descendants(row) {
        let text = elementText(child)
        if !text.isEmpty { parts.append(text) }
    }
    return parts.joined(separator: " | ")
}

guard AXIsProcessTrusted() else { fail("Accessibility permission is required") }
activate()
if inspectMode {
    _ = find(id: "host-row-prod-db-01", timeout: 15)
    Thread.sleep(forTimeInterval: 1.0)
    print("ROWS \(rowNames())")
    print("RUNNING finished=\(nsApp?.isFinishedLaunching ?? false) active=\(nsApp?.isActive ?? false) hidden=\(nsApp?.isHidden ?? false) policy=\(nsApp?.activationPolicy.rawValue ?? -1) terminated=\(nsApp?.isTerminated ?? false)")
    for item in (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []) where (item[kCGWindowOwnerPID as String] as? Int32) == pid {
        print("CGWINDOW num=\(item[kCGWindowNumber as String] ?? "?") layer=\(item[kCGWindowLayer as String] ?? "?") name=\(item[kCGWindowName as String] ?? "") bounds=\(item[kCGWindowBounds as String] ?? "?")")
    }
    let windowList = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    print("WINDOWS \(windowList.count)")
    for window in windowList {
        print("WINDOW role=\(string(window, kAXRoleAttribute)) title=\(string(window, kAXTitleAttribute)) frame=\(String(describing: frame(window))) children=\(children(window).count)")
        for child in children(window).prefix(6) {
            print(" CHILD role=\(string(child, kAXRoleAttribute)) id=\(string(child, kAXIdentifierAttribute)) value=\(elementText(child).prefix(80))")
        }
    }
    print("KNOWNIDS\n\(knownIDs())")
    if find(id: "host-row-prod-db-01", timeout: 2) != nil { screenshot("inspect-window") }
    exit(0)
}

func quickElement(_ id: String) -> AXUIElement? {
    descendants(app).first { matchesIdentifier($0, id) }
}

func currentHitCount() -> Int {
    guard let element = quickElement("host-match-count") else { return -1 }
    return Int(string(element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
}

func filterActiveCount() -> Int {
    guard let element = quickElement("host-filter-toggle") else { return -1 }
    return Int(string(element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
}

func textOf(_ id: String, timeout: TimeInterval = 8) -> String {
    elementText(requireID(id, timeout: timeout))
}

func optionalText(_ id: String) -> String {
    guard let element = quickElement(id) else { return "" }
    return elementText(element)
}

func expect(condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #fileID, line: UInt = #line) {
    guard condition() else {
        fail("expectation failed: \(message) (\(file):\(line))")
    }
}

func expectLabelContains(_ id: String, _ fragments: [String], _ label: String) {
    let text = textOf(id)
    for fragment in fragments {
        expect(condition: text.contains(fragment), "\(label): expected \(fragment) in \(text)")
    }
    record("label:\(label)", ["id": id, "text": text])
}

let initialNames = ["prod-case", "prod-db-01", "prod-db-02", "prod-web-01",
                    "staging-db", "staging-long", "dev-blank", "dev-box", "edge-ops"]
let renamedNames = ["prod-case", "prod-db-01-renamed", "prod-db-02", "prod-web-01",
                    "staging-db", "staging-long", "dev-blank", "dev-box", "edge-ops"]

func resizeWindow(width: CGFloat, height: CGFloat) {
    guard let windowRef = attribute(app, kAXFocusedWindowAttribute) else { return }
    let window = windowRef as! AXUIElement
    var size = CGSize(width: width, height: height)
    if let value = AXValueCreate(.cgSize, &size) {
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        Thread.sleep(forTimeInterval: 0.5)
    }
}

func runPhase1() {
    waitUntil("initial host list", timeout: 25) {
        rowNames().count == 9 && currentHitCount() == 9 && filterActiveCount() == 0
    }
    resizeWindow(width: 1280, height: 900)
    Thread.sleep(forTimeInterval: 0.6)
    expectRows(initialNames, "initial")
    expectHitCount(9, "initial")
    _ = requireID("host-more-prod-db-01")
    screenshot("00-initial")
    pass("initial host table: \(rowNames().count) rows, count=\(currentHitCount())")

    // A. Fold 生产组, then filter env=生产: the folded group must open
    // temporarily even before clearing, and clear restores folding.
    press(requireID("group-prod"))
    waitUntil("prod folded") { !rowNames().contains("prod-db-01") }
    let foldedNames = ["staging-db", "staging-long", "dev-blank", "dev-box", "edge-ops"]
    expectRows(foldedNames, "folded-prod")
    record("folded-prod", ["rows": rowNames(), "hit_count": currentHitCount()])

    press(requireID("host-filter-toggle"))
    _ = requireID("host-filter-panel")
    clickID("host-filter-env")
    waitUntil("env menu open") { menuItem(titled: "生产", timeout: 0.2) != nil }
    chooseMenuItem("生产")
    expectRows(["prod-db-01", "prod-db-02", "prod-web-01", "edge-ops"], "env-production")
    expectHitCount(4, "env-production")
    waitUntil("filter active 1") { filterActiveCount() == 1 }
    expect(condition: rowNames().contains("prod-db-01"), "折叠组在属性筛选命中时临时展开")
    expect(condition: quickElement("host-filter-chip-env-生产") != nil || textOf("host-filter-chips").contains("生产"),
           "筛选标签应显示环境值")
    screenshot("01-filter-env-expanded")
    record("env-production", ["expected": ["edge-ops", "prod-db-01", "prod-db-02", "prod-web-01"],
                              "actual": rowNames(), "filter_active_count": filterActiveCount()])

    // Multi-select inside env: add 未设置 -> OR with 生产.
    chooseFilter("env", "未设置")
    expectRows(["prod-db-01", "prod-db-02", "prod-web-01", "dev-blank", "dev-box", "edge-ops"],
               "env-production-or-unset")
    expectHitCount(6, "env-production-or-unset")
    record("env-production-or-unset", ["actual": rowNames(), "hit_count": currentHitCount()])

    // AND across attributes: role 数据库.
    chooseFilter("role", "数据库")
    expectRows(["prod-db-01", "prod-db-02"], "env-and-role")
    expectHitCount(2, "env-and-role")
    waitUntil("filter active 2") { filterActiveCount() == 2 }
    record("env-and-role", ["actual": rowNames(), "hit_count": currentHitCount()])

    // AND tags=核心: only prod-db-01 has 核心 among the two.
    chooseFilter("tags", "核心")
    expectRows(["prod-db-01"], "env-role-tags")
    expectHitCount(1, "env-role-tags")
    waitUntil("filter active 3") { filterActiveCount() == 3 }
    screenshot("02-filter-combined")
    record("env-role-tags", ["actual": rowNames(), "hit_count": currentHitCount()])

    // Remove one chip: 标签 核心, leaving env+role.
    let chip = requireID("host-filter-chip-tags-核心")
    press(chip)
    expectRows(["prod-db-01", "prod-db-02"], "chip-remove-tags")
    waitUntil("filter active 2 after chip") { filterActiveCount() == 2 }
    record("chip-remove-tags", ["actual": rowNames(), "filter_active_count": filterActiveCount()])

    // Clear all restores the folded 生产组 (no rows from prod).
    clickID("host-filter-clear-all")
    waitUntil("filter cleared") { filterActiveCount() == 0 }
    expectRows(foldedNames, "clear-restores-folded")
    expectHitCount(9, "clear-restores-folded")
    expect(condition: quickElement("host-filter-chips") == nil, "清除全部后筛选标签应消失")
    screenshot("03-clear-restores-folded")
    record("clear-restores-folded", ["actual": rowNames(), "hit_count": currentHitCount()])
    pass("folded group expanded by attribute filter and restored after clear-all")

    // B. Multi-word search + group title + attribute filter on the same result.
    clickID("host-search")
    typeText("生产组 数据库")
    waitUntil("search value typed") { searchValue() == "生产组 数据库" }
    expectRows(["prod-case", "prod-db-01", "prod-db-02"], "search-title-role")
    expectHitCount(3, "search-title-role")
    record("search-title-role", ["actual": rowNames(), "hit_count": currentHitCount()])

    chooseFilter("env", "生产")
    expectRows(["prod-db-01", "prod-db-02"], "search-plus-env")
    expectHitCount(2, "search-plus-env")
    record("search-plus-env", ["actual": rowNames(), "hit_count": currentHitCount()])

    pressKey(53) // Esc clears non-empty search, leaving the attribute filter
    waitUntil("escape clears search") { searchValue().isEmpty }
    expectRows(["prod-db-01", "prod-db-02", "prod-web-01", "edge-ops"], "esc-search-filter-remains")
    expectHitCount(4, "esc-search-filter-remains")
    record("esc-search-filter-remains", ["actual": rowNames(), "hit_count": currentHitCount()])

    clickID("host-filter-clear-all")
    waitUntil("filter cleared after search") { filterActiveCount() == 0 }
    expectRows(foldedNames, "search-clear-restores-folded")
    expectHitCount(9, "search-clear-restores-folded")
    pass("multi-word search, group title and attribute filters share one result set")

    // C. Keyboard arrows move only across filtered matches.
    chooseFilter("env", "生产")
    expectRows(["prod-db-01", "prod-db-02", "prod-web-01", "edge-ops"], "keyboard-filter")
    clickID("host-search")
    pressKey(125) // down arrow
    waitUntil("arrow selects prod-db-02") {
        optionalText("selected-host").contains("prod-db-02")
    }
    pressKey(125) // down arrow
    waitUntil("arrow selects prod-web-01") {
        optionalText("selected-host").contains("prod-web-01")
    }
    pressKey(126) // up arrow
    waitUntil("arrow returns prod-db-02") {
        optionalText("selected-host").contains("prod-db-02")
    }
    record("keyboard-arrows", ["selected": textOf("selected-host"), "rows": rowNames(),
                               "hit_count": currentHitCount()])
    pressKey(53) // search is already empty: leaves the search field
    clickID("host-filter-clear-all")
    waitUntil("filter cleared after keyboard") { filterActiveCount() == 0 }
    expectRows(foldedNames, "folded-after-keyboard")
    pass("keyboard arrow navigation follows the filtered result set")

    // D. Unfold prod, enable display fields, verify full values and narrow window.
    press(requireID("group-prod"))
    expectRows(initialNames, "prod-unfolded")
    for field in ["环境", "角色", "负责人", "标签"] {
        toggleDisplayField(field)
    }
    waitUntil("display fields shown") {
        rowLabel("prod-db-01").contains("环境：生产") && rowLabel("prod-db-01").contains("标签：主库、核心")
    }
    let prodLabel = rowLabel("prod-db-01")
    for fragment in ["环境：生产", "角色：数据库", "负责人：张三", "标签：主库、核心"] {
        expect(condition: prodLabel.contains(fragment), "prod-db-01 row label missing \(fragment): \(prodLabel)")
    }
    let stagingLabel = rowLabel("staging-long")
    let longOwner = "非常长的负责人姓名用于验证窄窗和长值截断不会溢出侧边栏-张三-20261225"
    expect(condition: stagingLabel.contains(longOwner), "长负责人必须在可访问文本中完整保留")
    expect(condition: stagingLabel.contains("灰度发布环境标签一、灰度发布环境标签二"), "多标签应完整显示")
    let devBlankLabel = rowLabel("dev-blank")
    for fragment in ["环境：", "角色：", "负责人：", "标签："] {
        expect(condition: !devBlankLabel.contains(fragment), "空属性不应显示占位：\(fragment) in \(devBlankLabel)")
    }
    record("display-fields", ["prod": prodLabel, "staging_long_contains_full": stagingLabel.contains(longOwner),
                              "dev_blank": devBlankLabel])
    screenshot("04-display-fields")

    // Narrow the sidebar by dragging its divider to the 200pt floor, and check
    // the long values stay inside the row instead of overflowing the window.
    activate()
    let divider = requireID("sidebar-divider")
    let dividerRect = frame(divider) ?? .zero
    let beforeRow = frame(findRow("staging-long") ?? divider) ?? .zero
    drag(from: CGPoint(x: dividerRect.midX, y: dividerRect.midY),
         to: CGPoint(x: dividerRect.midX - 46, y: dividerRect.midY))
    waitUntil("sidebar narrowed") {
        let after = frame(findRow("staging-long") ?? divider) ?? .zero
        return after.width < beforeRow.width - 15
    }
    let afterRow = frame(findRow("staging-long") ?? divider) ?? .zero
    let windowRect = frame(attribute(app, kAXFocusedWindowAttribute).map { $0 as! AXUIElement } ?? app) ?? .zero
    if windowRect.width > 0 {
        expect(condition: afterRow.maxX <= windowRect.maxX + 2, "行不得溢出窗口右边界")
    }
    expect(condition: rowLabel("staging-long").contains(longOwner), "窄窗下仍保留完整可访问文本")
    record("narrow-sidebar", ["row_width_before": beforeRow.width, "row_width_after": afterRow.width,
                              "row_max_x": afterRow.maxX, "window_max_x": windowRect.maxX])
    screenshot("05-narrow-long-value")
    pass("display fields show full values, omit empty attributes, and stay inside a 200pt sidebar")

    // E. Batch selection while filtered: Shift range only selects rendered
    // filtered rows; changing the filter hides one selected host and names it.
    chooseFilter("env", "生产")
    clickID("host-select-toggle")
    waitUntil("selection mode on") { quickElement("host-select-toggle") != nil }
    clickRow("prod-db-01")
    waitUntil("one row selected") { optionalText("host-batch-count").contains("已选 1 台") }
    clickRow("prod-web-01", flags: .maskShift)
    waitUntil("shift range selects three") { optionalText("host-batch-count").contains("已选 3 台") }
    record("selection-range", ["batch_count": textOf("host-batch-count"), "rows": rowNames()])

    // Filtering to role 数据库 hides prod-web-01 from the three selected.
    chooseFilter("role", "数据库")
    expectRows(["prod-db-01", "prod-db-02"], "batch-filtered")
    waitUntil("hidden selection warning") {
        optionalText("host-batch-hidden").contains("prod-web-01")
    }
    let hiddenText = textOf("host-batch-hidden")
    expect(condition: hiddenText.contains("其中 1 台被当前筛选隐藏"), "隐藏提示应写明数量：\(hiddenText)")
    expect(condition: textOf("host-batch-count").contains("已选 3 台"), "隐藏项仍在已选集合中")
    record("batch-hidden-selection", ["batch_count": textOf("host-batch-count"),
                                      "hidden_text": hiddenText, "visible_rows": rowNames()])

    let hostsFile = profile.appendingPathComponent("hosts.json")
    let shaBeforeCancel = sha256(hostsFile)
    let daemonBefore = hostNamesFromDaemon()
    clickID("host-batch-delete")
    _ = requireID("batch-summary")
    let summary = textOf("batch-summary")
    expect(condition: summary.contains("将删除 3 台主机"), "确认范围应包含 3 台：\(summary)")
    let warning = textOf("batch-hidden-warning")
    expect(condition: warning.contains("当前筛选隐藏了 1 台已选主机：prod-web-01"),
           "确认框应明确列出筛选隐藏的已选主机：\(warning)")
    screenshot("06-batch-confirm-hidden")
    clickID("batch-cancel")
    waitUntil("batch sheet closed") { quickElement("batch-summary") == nil }
    Thread.sleep(forTimeInterval: 0.5)
    let shaAfterCancel = sha256(hostsFile)
    let daemonAfter = hostNamesFromDaemon()
    expect(condition: shaBeforeCancel == shaAfterCancel, "取消确认后 hosts.json 必须零变更")
    expect(condition: daemonBefore == daemonAfter, "取消确认后 daemon 主机列表必须零变更")
    expect(condition: shaAfterCancel == shaBeforeCancel, "取消确认后哈希一致")
    record("batch-cancel-zero-write", ["sha_before": shaBeforeCancel, "sha_after": shaAfterCancel,
                                       "daemon_before": daemonBefore, "daemon_after": daemonAfter,
                                       "summary": summary, "hidden_warning": warning])
    screenshot("07-after-cancel-zero-write")
    pass("batch plan showed 3 selected / 1 hidden; cancel left hosts.json and daemon list byte-identical")

    // Cancel always exits selection mode (existing behavior); rows remain filtered.
    expectRows(["prod-db-01", "prod-db-02"], "after-cancel")

    // F. Rename a host through the daemon and wait for the periodic refresh;
    // the temporary filter must stay active and re-evaluate the new alias.
    let (getStatus, getResult) = httpJSON("GET", "/hosts")
    expect(condition: getStatus == 200, "GET /hosts status \(getStatus)")
    let rows = (getResult as? [[String: Any]]) ?? []
    guard var original = rows.first(where: { ($0["name"] as? String) == "prod-db-01" }) else {
        fail("prod-db-01 missing from daemon /hosts")
    }
    var updated = original
    updated["name"] = "prod-db-01-renamed"
    let renameStart = Date()
    let (putStatus, putResult) = httpJSON("PUT", "/hosts", body: [
        "intent": "update", "original_name": "prod-db-01",
        "expected": original, "host": updated,
    ])
    expect(condition: putStatus == 200 && (putResult as? [String: Any])?["name"] as? String == "prod-db-01-renamed",
           "rename PUT failed: \(putStatus) \(String(describing: putResult))")
    original.removeAll()
    updated.removeAll()
    waitUntil("periodic refresh picks renamed host under active filter", timeout: 25) {
        let names = rowNames()
        return Set(names) == Set(["prod-db-01-renamed", "prod-db-02"]) && names.count == 2
    }
    let renameSeconds = Date().timeIntervalSince(renameStart)
    expect(condition: filterActiveCount() == 2, "外部重命名/刷新后临时筛选应保持生效")
    expectHitCount(2, "rename-filter")
    screenshot("08-rename-refresh-filter-kept")
    record("rename-refresh", ["seconds": renameSeconds, "rows": rowNames(),
                              "filter_active_count": filterActiveCount(), "hit_count": currentHitCount()])
    pass("external rename + refresh kept the filter active and re-evaluated the new alias")

    // G. Zero-match state is distinct and clears search + attribute filters.
    chooseFilter("tags", "测试")
    waitUntil("zero match state") { quickElement("hosts-no-match") != nil && currentHitCount() == 0 }
    expectRows([], "zero-match")
    let zeroTitle = textOf("hosts-no-match")
    expect(condition: zeroTitle.contains("没有匹配的主机"), "零匹配提示：\(zeroTitle)")
    expect(condition: quickElement("host-clear-filters") != nil, "零匹配应提供清除筛选按钮")
    screenshot("09-zero-match")
    record("zero-match", ["title": zeroTitle, "hit_count": currentHitCount(),
                          "filter_active_count": filterActiveCount()])
    clickID("host-clear-filters")
    waitUntil("clear filters restores all rows") {
        rowNames().count == 9 && currentHitCount() == 9 && filterActiveCount() == 0
    }
    expectRows(renamedNames, "clear-zero-match")
    expect(condition: searchValue().isEmpty, "零匹配清除应同时清空搜索")
    expect(condition: quickElement("host-filter-chips") == nil, "零匹配清除后不应残留筛选标签")
    record("clear-zero-match", ["rows": rowNames(), "hit_count": currentHitCount(),
                                "display_fields_still_on": rowLabel("prod-db-01-renamed").contains("环境：生产")])
    screenshot("10-clear-zero-match")
    pass("zero-match prompt distinct, cleared by its action with all hosts restored")
    report["result"] = "passed"
    saveReport()
}

func runPhase2() {
    waitUntil("relaunch initial rows", timeout: 25) {
        rowNames().count == 9 && currentHitCount() == 9 && filterActiveCount() == 0
    }
    expectRows(renamedNames, "relaunch-initial")
    expect(condition: quickElement("host-filter-chips") == nil, "临时筛选重启后不应保留")
    let label = rowLabel("prod-db-01-renamed")
    for fragment in ["环境：生产", "角色：数据库", "负责人：张三", "标签：主库、核心"] {
        expect(condition: label.contains(fragment), "显示字段偏好重启后应保留 \(fragment)：\(label)")
    }
    record("relaunch-display-persisted", ["row_label": label, "filter_active_count": filterActiveCount(),
                                          "rows": rowNames()])
    screenshot("11-relaunch-display-persisted")
    clickID("host-fields-menu")
    waitUntil("fields menu open") { menuItem(titled: "全部隐藏", timeout: 0.2) != nil }
    chooseMenuItem("全部隐藏")
    waitUntil("display fields hidden") { !rowLabel("prod-db-01-renamed").contains("环境：生产") }
    record("hide-all", ["row_label": rowLabel("prod-db-01-renamed")])
    screenshot("12-display-hidden-all")
    pass("display-field preference survived relaunch while temporary filter did not")
    report["result"] = "passed"
    saveReport()
}

if phase2 {
    runPhase2()
} else {
    runPhase1()
}
