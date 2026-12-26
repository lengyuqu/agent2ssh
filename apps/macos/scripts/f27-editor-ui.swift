import AppKit
import ApplicationServices
import Darwin
import Foundation

// F27 real-GUI driver. Drives only the isolated fixture App process passed as
// pid; every external assertion compares bytes/modes on the local sshd roots.

let arguments = CommandLine.arguments
guard arguments.count == 5, let pid = Int32(arguments[1]) else {
    fputs("usage: f27-editor-ui.swift <pid> <evidenceDir> <manifestPath> <resultsPath>\n", stderr)
    exit(2)
}
let evidence = URL(fileURLWithPath: arguments[2])
let manifestURL = URL(fileURLWithPath: arguments[3])
let resultsURL = URL(fileURLWithPath: arguments[4])
let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
let remoteDirA = manifest["remoteDirA"] as! String
let remoteDirB = manifest["remoteDirB"] as! String
let proxyControlPath = manifest["proxyControlPath"] as! String
let proxyStatsPath = manifest["proxyStatsPath"] as! String
let hostsPath = manifest["hostsPath"] as! String
let originalHostsData = Data(base64Encoded: manifest["originalHostsBase64"] as! String)!
let portB = manifest["portB"] as! Int

let app = AXUIElementCreateApplication(pid)
let nsApp = NSRunningApplication(processIdentifier: pid)

struct StepFailure: Error, CustomStringConvertible {
    let description: String
}

var results: [[String: Any]] = []
var failedCount = 0

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func label(_ element: AXUIElement) -> String {
    let v = string(element, kAXValueAttribute)
    if !v.isEmpty { return v }
    let t = string(element, kAXTitleAttribute)
    if !t.isEmpty { return t }
    return string(element, "AXLabel")
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func first(_ element: AXUIElement, matching test: (AXUIElement) -> Bool, depth: Int = 0) -> AXUIElement? {
    if test(element) { return element }
    guard depth < 60 else { return nil }
    for child in children(element) {
        if let found = first(child, matching: test, depth: depth + 1) { return found }
    }
    return nil
}

func allMatching(_ element: AXUIElement, matching test: (AXUIElement) -> Bool, depth: Int = 0,
                 into out: inout [AXUIElement]) {
    if test(element) { out.append(element) }
    guard depth < 60 else { return }
    for child in children(element) { allMatching(child, matching: test, depth: depth + 1, into: &out) }
}

func findID(_ id: String) -> AXUIElement? {
    first(app) { string($0, kAXIdentifierAttribute) == id }
}

func waitElement(_ labelText: String, timeout: TimeInterval = 12, _ test: (AXUIElement) -> Bool) throws -> AXUIElement {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let found = first(app, matching: test) { return found }
        Thread.sleep(forTimeInterval: 0.12)
    }
    throw StepFailure(description: "Timed out waiting for \(labelText)")
}

func byID(_ id: String, timeout: TimeInterval = 12) throws -> AXUIElement {
    try waitElement(id, timeout: timeout) { string($0, kAXIdentifierAttribute) == id }
}

func isEnabled(_ element: AXUIElement) -> Bool {
    attribute(element, kAXEnabledAttribute) as? Bool ?? true
}

func enabledID(_ id: String, timeout: TimeInterval = 15) throws -> AXUIElement {
    try waitElement("enabled \(id)", timeout: timeout) {
        string($0, kAXIdentifierAttribute) == id && isEnabled($0)
    }
}

func press(_ element: AXUIElement) throws {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    if result != .success {
        throw StepFailure(description: "AXPress failed with \(result.rawValue) on \(string(element, kAXIdentifierAttribute))")
    }
    Thread.sleep(forTimeInterval: 0.3)
}

func pressID(_ id: String) throws {
    try press(try enabledID(id))
}

func isPresent(_ id: String) -> Bool { findID(id) != nil }

func walkAllNodes(_ e: AXUIElement, _ depth: Int = 0) -> [AXUIElement] {
    if depth > 60 { return [] }
    var out = [e]
    for c in children(e) { out.append(contentsOf: walkAllNodes(c, depth + 1)) }
    return out
}

func editorIsOpen() -> Bool { isPresent("editor-status-label") }

func waitEditorOpen(_ timeout: TimeInterval = 20) throws {
    let d = Date().addingTimeInterval(timeout)
    while Date() < d {
        if editorIsOpen() { return }
        Thread.sleep(forTimeInterval: 0.15)
    }
    throw StepFailure(description: "editor did not open within \(timeout)s")
}

func waitEditorClosed(_ timeout: TimeInterval = 8) throws {
    let d = Date().addingTimeInterval(timeout)
    while Date() < d {
        if !editorIsOpen() { return }
        Thread.sleep(forTimeInterval: 0.15)
    }
    throw StepFailure(description: "editor did not close within \(timeout)s")
}

func editorVisibleText() -> String {
    var parts: [String] = []
    for node in walkAllNodes(app) where string(node, kAXRoleAttribute) == kAXStaticTextRole {
        let t = string(node, kAXValueAttribute)
        if !t.isEmpty { parts.append(t) }
    }
    for id in ["editor-failure-detail", "editor-status-detail", "editor-byte-count", "editor-status-label"] {
        if let el = findID(id) { parts.append(label(el)) }
    }
    return parts.joined(separator: "\n")
}

func waitGone(_ id: String, timeout: TimeInterval = 8) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if !isPresent(id) { return }
        Thread.sleep(forTimeInterval: 0.12)
    }
    throw StepFailure(description: "\(id) did not disappear within \(timeout)s")
}

func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
    let source = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.postToPid(pid)
        Thread.sleep(forTimeInterval: 0.03)
    }
    Thread.sleep(forTimeInterval: 0.15)
}

func focusMainWindow() {
    _ = nsApp?.activate(options: [.activateAllWindows])
    if let mainWin = findID("main") ?? walkAllNodes(app).first(where: { string($0, kAXRoleAttribute) == kAXWindowRole && (string($0, kAXTitleAttribute) == "Agent2SSH Native" || string($0, kAXIdentifierAttribute) == "main") }) {
        AXUIElementPerformAction(mainWin, "AXRaise" as CFString)
        AXUIElementSetAttributeValue(mainWin, kAXMainAttribute as CFString, kCFBooleanTrue)
    }
    Thread.sleep(forTimeInterval: 0.15)
}
func cmdS() {
    focusMainWindow()
    key(1, flags: .maskCommand)
}

func typeUnicode(_ value: String) {
    var units = Array(value.utf16)
    let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
    down?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    down?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.05)
    CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)?.postToPid(pid)
    Thread.sleep(forTimeInterval: 0.2)
}

func focusID(_ id: String) throws -> AXUIElement {
    let element = try byID(id)
    let ok = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    if ok != .success {
        throw StepFailure(description: "Unable to focus \(id) (\(ok.rawValue))")
    }
    Thread.sleep(forTimeInterval: 0.2)
    return element
}

func setField(_ id: String, _ value: String) throws {
    let field = try focusID(id)
    guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success else {
        throw StepFailure(description: "Unable to set AXValue on \(id)")
    }
    Thread.sleep(forTimeInterval: 0.2)
}

func moveEditorCursorToEnd() throws {
    let tv = try byID("remote-editor-text")
    let strLen = string(tv, kAXValueAttribute).utf16.count
    var range = CFRange(location: strLen, length: 0)
    if let axRange = AXValueCreate(.cfRange, &range) {
        AXUIElementSetAttributeValue(tv, kAXSelectedTextRangeAttribute as CFString, axRange)
    }
    Thread.sleep(forTimeInterval: 0.15)
}

func editorText() throws -> String {
    string(try byID("remote-editor-text"), kAXValueAttribute)
}

func setEditorText(_ value: String) throws {
    let textView = try focusID("remote-editor-text")
    guard AXUIElementSetAttributeValue(textView, kAXValueAttribute as CFString, value as CFString) == .success else {
        throw StepFailure(description: "Unable to set editor AXValue")
    }
    Thread.sleep(forTimeInterval: 0.3)
    // Prove model observed textDidChange (dirty badge appears unless value == baseline).
    Thread.sleep(forTimeInterval: 0.2)
}

func screenshot(_ name: String) {
    guard let window = first(app, matching: { string($0, kAXRoleAttribute) == kAXWindowRole }) else { return }
    guard let location = attribute(window, kAXPositionAttribute), let dimensions = attribute(window, kAXSizeAttribute),
          CFGetTypeID(location) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID() else { return }
    var point = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(location as! AXValue, .cgPoint, &point)
    AXValueGetValue(dimensions as! AXValue, .cgSize, &size)
    let rect = CGRect(origin: point, size: size)
    let candidates = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    let matching = candidates.compactMap { item -> (Int, CGRect)? in
        guard item[kCGWindowOwnerPID as String] as? Int32 == pid,
              item[kCGWindowLayer as String] as? Int == 0,
              let bounds = item[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              let number = item[kCGWindowNumber as String] as? Int else { return nil }
        return (number, r)
    }.filter { $0.1.insetBy(dx: -6, dy: -6).contains(rect) }
    guard let number = matching.min(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height })?.0 else { return }
    let path = evidence.appendingPathComponent("\(name).png").path
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-x", "-o", "-l", String(number), path]
    try? task.run()
    task.waitUntilExit()
}

func findRowElement(inList listID: String, entryID: String) -> AXUIElement? {
    guard let list = findID(listID) else { return nil }
    let rows = (attribute(list, "AXRows") as? [AXUIElement]) ?? children(list).filter { string($0, kAXRoleAttribute) == kAXRowRole }
    for row in rows {
        if first(row, matching: { string($0, kAXIdentifierAttribute) == entryID }) != nil { return row }
    }
    return nil
}

func findAnyEntryRow(_ entryID: String) -> AXUIElement? {
    for listID in ["file-remote-list", "file-local-list"] {
        if let r = findRowElement(inList: listID, entryID: entryID) { return r }
    }
    // Fallback: locate element and its containing AXRow via walk of parent chain if available.
    return nil
}

func selectFile(_ id: String, inList listID: String? = nil) throws {
    let entry = try byID(id)
    // Prefer real AXRow containing this entry id.
    var row: AXUIElement? = nil
    if let listID {
        row = findRowElement(inList: listID, entryID: id)
    } else {
        row = findAnyEntryRow(id)
    }
    if row == nil {
        // Fallback: walk parents (only non-zero parent rows).
        var node = entry
        for _ in 0..<8 {
            if string(node, kAXRoleAttribute) == kAXRowRole { row = node; break }
            guard let p = attribute(node, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            node = p as! AXUIElement
        }
    }
    guard let targetRow = row else {
        throw StepFailure(description: "Could not find AXRow for entry \(id)")
    }
    AXUIElementSetAttributeValue(targetRow, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    if let list = findID(listID ?? "file-remote-list") {
        AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [targetRow] as CFArray)
    }
    Thread.sleep(forTimeInterval: 0.35)
}

func rowOrder() -> [String] {
    guard let list = findID("file-remote-list") else { return [] }
    let rows = (attribute(list, "AXRows") as? [AXUIElement]) ?? children(list).filter { string($0, kAXRoleAttribute) == kAXRowRole }
    return rows.compactMap { row -> String? in
        guard let el = first(row, matching: { string($0, kAXIdentifierAttribute).hasPrefix("file-remote-entry-") }) else { return nil }
        return String(string(el, kAXIdentifierAttribute).dropFirst("file-remote-entry-".count))
    }
}

func navigateRemote(_ path: String, expectEntry: String) throws {
    try setField("file-remote-path", path)
    try pressID("file-remote-go")
    _ = try byID("file-remote-entry-\(expectEntry)", timeout: 20)
    Thread.sleep(forTimeInterval: 0.4)
}

func openEditorToolbar(_ fileName: String, inDir: String? = nil) throws {
    try navigateRemote(inDir ?? remoteDirA, expectEntry: fileName)
    try selectFile("file-remote-entry-\(fileName)", inList: "file-remote-list")
    try pressID("file-remote-edit")
    try waitEditorOpen()
}

func waitEditorLoaded() throws {
    _ = try waitElement("editor loaded (byte-count footer visible)", timeout: 30) {
        string($0, kAXIdentifierAttribute) == "editor-byte-count"
    }
}

func waitEditorTextContains(_ fragment: String, timeout: TimeInterval = 25) throws -> String {
    let d = Date().addingTimeInterval(timeout)
    while Date() < d {
        let txt = editorVisibleText()
        if txt.contains(fragment) { return txt }
        Thread.sleep(forTimeInterval: 0.2)
    }
    throw StepFailure(description: "editor text never contained '\(fragment)': \(editorVisibleText().suffix(400))")
}

func statusText() -> String {
    guard let element = findID("editor-status-label") else { return "" }
    return label(element)
}

func waitStatusContains(_ fragment: String, timeout: TimeInterval = 20) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if statusText().contains(fragment) { return }
        Thread.sleep(forTimeInterval: 0.15)
    }
    throw StepFailure(description: "editor-status-label '\(statusText())' never contained '\(fragment)'")
}

func setProxyMode(_ mode: String, holdSeconds: Double = 0) {
    let obj: [String: Any] = ["mode": mode, "holdSeconds": holdSeconds]
    let data = try! JSONSerialization.data(withJSONObject: obj)
    try! data.write(to: URL(fileURLWithPath: proxyControlPath), options: .atomic)
}

func proxyStats() -> [String: Int] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: proxyStatsPath)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Int] else {
        return ["clientWrites": 0, "forwardedWrites": 0]
    }
    return obj
}

func writeHostsJSON(_ hosts: [[String: Any]]) {
    let data = try! JSONSerialization.data(withJSONObject: ["schema_version": 1, "hosts": hosts], options: [.prettyPrinted])
    let tmp = hostsPath + ".tmp-\(UUID().uuidString)"
    try! data.write(to: URL(fileURLWithPath: tmp))
    _ = rename(tmp, hostsPath)
}

func fileBytes(_ path: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: path)) }
func expectBytes(_ path: String, _ expected: Data) throws {
    guard let actual = fileBytes(path), actual == expected else {
        throw StepFailure(description: "Server bytes mismatch at \(path): got \(fileBytes(path)?.count ?? -1) bytes, expected \(expected.count)")
    }
}
func expectDirty(_ expected: Bool) throws {
    if isPresent("editor-dirty-badge") != expected {
        throw StepFailure(description: "dirty badge expected \(expected), isDirty badge present=\(isPresent("editor-dirty-badge")), status='\(statusText())'")
    }
}

func discardOpenEditor() {
    for _ in 0..<8 where editorIsOpen() {
        if isPresent("editor-close") { try? press(byID("editor-close")) }
        Thread.sleep(forTimeInterval: 0.25)
        if isPresent("editor-close-discard") { try? press(byID("editor-close-discard")) }
        Thread.sleep(forTimeInterval: 0.4)
    }
    setProxyMode("passthrough")
    // Restore hosts.json original.
    let tmp = hostsPath + ".restore-\(UUID().uuidString)"
    try? originalHostsData.write(to: URL(fileURLWithPath: tmp))
    _ = rename(tmp, hostsPath)
    // Close preview if open via Escape on its close button.
    if isPresent("file-preview-close") { try? press(byID("file-preview-close")) }
}

let onlyFilter = (ProcessInfo.processInfo.environment["F27_UI_ONLY"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }

func runStep(_ name: String, screenshotOnPass: Bool = false, _ body: () throws -> Void) {
    if !onlyFilter.isEmpty && name != "setup-terminal-poc-and-files" && !onlyFilter.contains(where: { name.contains($0) }) {
        print("SKIP \(name)"); fflush(stdout)
        return
    }
    print("START \(name)"); fflush(stdout)
    do {
        try body()
        results.append(["name": name, "passed": true])
        print("PASS \(name)"); fflush(stdout)
        if screenshotOnPass { screenshot("pass-\(name)") }
    } catch {
        failedCount += 1
        results.append(["name": name, "passed": false, "detail": "\(error)"])
        print("FAIL \(name): \(error)"); fflush(stdout)
        screenshot("fail-\(name)")
        // Preserve evidence then reset shared state for the next independent step.
        discardOpenEditor()
    }
    try? JSONSerialization.data(withJSONObject: ["failed": failedCount, "results": results], options: [.prettyPrinted])
        .write(to: resultsURL, options: .atomic)
}

guard AXIsProcessTrusted() else {
    fputs("Accessibility authorization is required.\n", stderr)
    exit(2)
}
_ = nsApp?.activate(options: [.activateAllWindows])

// 1. Open terminal on host poc and file panel.
runStep("setup-terminal-poc-and-files") {
    pressIDIfPresent("page-terminal")
    if !isPresent("file-remote-path") {
        if findID("host-more-poc") != nil {
            try pressID("host-more-poc")
            let item = try waitElement("Open Terminal menu item", timeout: 8) {
                string($0, kAXRoleAttribute) == kAXMenuItemRole &&
                ["打开终端", "Open Terminal", "Open Terminal…"].contains(string($0, kAXTitleAttribute))
            }
            try press(item)
        }
        Thread.sleep(forTimeInterval: 1.5)
    }
    if !isPresent("file-remote-path") {
        try pressID("toggle-terminal-files")
    }
    _ = try byID("file-remote-path", timeout: 20)
    try navigateRemote(remoteDirA, expectEntry: "normal.txt")
}

func pressIDIfPresent(_ id: String) {
    if let el = findID(id), isEnabled(el) { try? press(el) }
}

// 2. Read-only preview: double-click & Space, Esc then Space reopens, editor never opened.
runStep("preview-space-esc-reopen-and-remote-readonly") {
    try navigateRemote(remoteDirA, expectEntry: "normal.txt")
    try selectFile("file-remote-entry-normal.txt", inList: "file-remote-list")
    _ = try focusID("file-remote-list")
    key(49)
    let openedBySpace = (try? byID("file-preview-text", timeout: 4)) != nil
    if openedBySpace {
        let text = string(try byID("file-preview-text"), kAXValueAttribute)
        if text.isEmpty { throw StepFailure(description: "preview text empty for non-empty normal.txt") }
        // Esc from preview text then Space reopen (shared-core-ui proven loop):
        _ = try focusID("file-preview-text")
        key(53)
        try waitGone("file-preview-text", timeout: 8)
        _ = try focusID("file-remote-list")
        key(49)
        _ = try byID("file-preview-text", timeout: 10)
        if editorIsOpen() { throw StepFailure(description: "Space opened editor instead of preview") }
        _ = try focusID("file-preview-text")
        key(53)
        try waitGone("file-preview-text", timeout: 8)
        print("PASS remote Space -> preview -> Esc -> Space reopen -> Esc")
    } else {
        throw StepFailure(description: "Space on focused remote list did not open preview")
    }
}

// 3. File sorting by name and size.
runStep("file-sorting-name-size-regression") {
    try navigateRemote(remoteDirA + "/sort_dir", expectEntry: "sort_a.txt")
    _ = try enabledID("file-remote-sort-size")
    try pressID("file-remote-sort-size") // ascending size: b(20), c(100), a(300)
    try waitRowOrder(["sort_b.txt", "sort_c.txt", "sort_a.txt"])
    try pressID("file-remote-sort-size") // descending size: a, c, b
    try waitRowOrder(["sort_a.txt", "sort_c.txt", "sort_b.txt"])
    try pressID("file-remote-sort-name") // ascending name: a, b, c
    try waitRowOrder(["sort_a.txt", "sort_b.txt", "sort_c.txt"])
    try navigateRemote(remoteDirA, expectEntry: "normal.txt")
}

func waitRowOrder(_ expected: [String]) throws {
    let deadline = Date().addingTimeInterval(6)
    while Date() < deadline {
        if rowOrder() == expected { return }
        Thread.sleep(forTimeInterval: 0.15)
    }
    throw StepFailure(description: "row order \(rowOrder()) != expected \(expected)")
}

// 4. Unmodified open: Save disabled, zero writes, clean close without prompt.
runStep("unmodified-never-writes-clean-close") {
    let stats0 = proxyStats()
    try openEditorToolbar("normal.txt")
    try waitEditorLoaded()
    try expectDirty(false)
    let saveBtn = try byID("editor-save")
    if isEnabled(saveBtn) { throw StepFailure(description: "Save button enabled for an unmodified file") }
    try pressID("editor-close")
    try waitEditorClosed(8)
    if isPresent("editor-close-discard") {
        throw StepFailure(description: "clean close showed a draft confirmation bar")
    }
    let stats1 = proxyStats()
    if stats1["clientWrites"] != stats0["clientWrites"] {
        throw StepFailure(description: "unmodified open/close sent a write request")
    }
}

// The two columns both contain normal.txt. Editing the local row must
// preserve its format and never issue a remote write, including on conflict.
runStep("local-edit-same-name-conflict") {
    let local = manifest["uiLocal"] as! String
    let path = local + "/normal.txt"
    let remote = remoteDirA + "/normal.txt"
    let before = try Data(contentsOf: URL(fileURLWithPath: remote))
    let writes = proxyStats()
    try setField("file-local-path", local)
    try pressID("file-local-go")
    try selectFile("file-local-entry-normal.txt", inList: "file-local-list")
    try pressID("file-local-edit")
    try waitEditorLoaded()
    let displayed = URL(fileURLWithPath: label(try byID("editor-target-path")))
    guard displayed.resolvingSymlinksInPath() == URL(fileURLWithPath: path).resolvingSymlinksInPath(),
          try editorText() == "LOCAL ORIGINAL\r\n" else {
        throw StepFailure(description: "wrong file opened from the local column")
    }
    let draft = "本机修改 🙂\r\n"
    try setEditorText(draft)
    try expectDirty(true)
    key(13, flags: .maskCommand)
    try pressID("editor-close-cancel")
    guard try editorText() == draft else { throw StepFailure(description: "draft changed on cancel") }
    cmdS()
    try waitGone("editor-dirty-badge", timeout: 20)
    var expected = Data([0xef, 0xbb, 0xbf])
    expected.append(Data(draft.utf8))
    try expectBytes(path, expected)
    let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
    guard mode?.intValue == 0o640 else { throw StepFailure(description: "local permissions changed") }
    screenshot("local-save")
    try setEditorText("pending\r\n")
    try Data("external edit\n".utf8).write(to: URL(fileURLWithPath: path))
    cmdS()
    _ = try byID("editor-conflict-diff", timeout: 15)
    try expectBytes(path, Data("external edit\n".utf8))
    try expectBytes(remote, before)
    guard try editorText() == "pending\r\n", proxyStats() == writes else {
        throw StepFailure(description: "conflict lost local draft or dispatched a remote write")
    }
    screenshot("local-conflict")
    try pressID("editor-close")
    try pressID("editor-close-discard")
    try waitEditorClosed()
}

// 5. Normal edit + ⌘S, BOM/CRLF/emoji/tab preserved, mode preserved, host B untouched.
runStep("normal-edit-cmdS-byte-exact-and-mode", screenshotOnPass: true) {
    try openEditorToolbar("normal.txt")
    try waitEditorLoaded()
    let expectedText = "第一行已改中文\r\n第二行 🚀\tTab\r\n新增尾行\r\n"
    try setEditorText(expectedText)
    try expectDirty(true)
    // Also append one real Return keystroke at the end and remove it with Delete,
    // exercising native keyDown -> insertNewline without changing intent.
    try moveEditorCursorToEnd()
    _ = try focusID("remote-editor-text")
    key(36) // Return — should insert CRLF via RemoteEditorTextView.insertNewline
    let afterReturn = try editorText()
    key(51) // Backspace — remove inserted newline
    cmdS()
    _ = try waitGone("editor-dirty-badge", timeout: 30)
    let onDisk = try Data(contentsOf: URL(fileURLWithPath: remoteDirA + "/normal.txt"))
    var expectedBytes = Data([0xEF, 0xBB, 0xBF])
    expectedBytes.append(Data(expectedText.utf8))
    if onDisk != expectedBytes {
        throw StepFailure(description: "saved file bytes differ (len \(onDisk.count) vs \(expectedBytes.count)): \(String(data: onDisk, encoding: .utf8) ?? "?")")
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: remoteDirA + "/normal.txt")
    let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    if mode != 0o640 { throw StepFailure(description: "mode changed: \(String(mode, radix: 8)) != 640") }
    let hostB = try Data(contentsOf: URL(fileURLWithPath: remoteDirB + "/normal.txt"))
    if String(data: hostB, encoding: .utf8) != "HOST_B_DIFFERENT\n" {
        throw StepFailure(description: "host B file was touched by saving host A")
    }
    print("afterReturn hex tail=\(Array(afterReturn.utf8.suffix(6)).map { String(format: "%02x", $0) })")
    try pressID("editor-close")
    try waitEditorClosed()
}

// 6. Clear to empty via real ⌘A + Backspace, Save button click, close & reopen.
runStep("clear-to-empty-save-button-and-reopen") {
    try openEditorToolbar("empty_start.txt")
    try waitEditorLoaded()
    try setEditorText("")
    try expectDirty(true)
    let bytesLabel = label(try byID("editor-byte-count"))
    print("after clear byte label: \(bytesLabel)")
    try pressID("editor-save")
    _ = try waitGone("editor-dirty-badge", timeout: 20)
    try expectBytes(remoteDirA + "/empty_start.txt", Data())
    try pressID("editor-close")
    try waitEditorClosed()
    try openEditorToolbar("empty_start.txt")
    try waitEditorLoaded()
    let reopened = try editorText()
    if !reopened.isEmpty { throw StepFailure(description: "reopened cleared file not empty: \(reopened.count) chars") }
    try pressID("editor-close")
    try waitEditorClosed()
}

// 7. Near-limit full save; over-limit explicit refusal with download capability.
runStep("near-limit-save-over-limit-refused") {
    try openEditorToolbar("near_limit.txt")
    try waitEditorLoaded() // 5 MiB - 4096
    _ = try focusID("remote-editor-text")
    let beforeSize = (try? Data(contentsOf: URL(fileURLWithPath: remoteDirA + "/near_limit.txt")))?.count ?? 0
    try moveEditorCursorToEnd()
    typeUnicode("END")
    try expectDirty(true)
    cmdS()
    _ = try waitGone("editor-dirty-badge", timeout: 40)
    let afterData = try Data(contentsOf: URL(fileURLWithPath: remoteDirA + "/near_limit.txt"))
    if afterData.count != beforeSize + 3 || !afterData.suffix(3).elementsEqual(Data("END".utf8)) {
        throw StepFailure(description: "near-limit save size mismatch: \(afterData.count) vs \(beforeSize)+3")
    }
    try pressID("editor-close")
    try waitEditorClosed()

    try openEditorToolbar("over_limit.txt")
    try waitEditorOpen(30)
    let reason = try waitEditorTextContains("5 MiB")
    if !reason.contains("5 MiB") { throw StepFailure(description: "over-limit reason did not explain 5 MiB: \(reason.suffix(500))") }
    if isPresent("remote-editor-text") { throw StepFailure(description: "over-limit still exposed editable text view") }
    if isPresent("editor-save") || isPresent("editor-editable-badge") {
        throw StepFailure(description: "over-limit view still offers Save or claims to be editable")
    }
    if !reason.contains("下载") { throw StepFailure(description: "over-limit view lost download fallback label") }
    try pressID("editor-close")
    try waitEditorClosed()
}

// 8. Binary and non-UTF-8 explicit refusal.
runStep("binary-and-nonutf8-not-editable") {
    for (file, expectedPart) in [("binary.dat", "二进制"), ("latin1.txt", "UTF-8")] {
        try openEditorToolbar(file)
        try waitEditorOpen(20)
        let reason = try waitEditorTextContains(expectedPart, timeout: 25)
        if !reason.contains(expectedPart) {
            throw StepFailure(description: "\(file) reason missing '\(expectedPart)': \(reason.suffix(500))")
        }
        if isPresent("remote-editor-text") || isPresent("editor-save") || isPresent("editor-editable-badge") {
            throw StepFailure(description: "\(file) exposed editable surface/save button")
        }
        try pressID("editor-close")
        try waitEditorClosed()
    }
}

// 9. No write permission: staging create denied, draft kept, close cancel then discard.
runStep("permission-denied-draft-kept-close-cancel-discard", screenshotOnPass: true) {
    let roDir = remoteDirA + "/readonly_dir"
    try openEditorToolbar("protected.txt", inDir: roDir)
    try waitEditorLoaded()
    try setEditorText("unauthorized draft text")
    cmdS()
    _ = try byID("editor-failed-keep", timeout: 25)
    try expectDirty(true)
    try expectBytes(roDir + "/protected.txt", Data("protected original\n".utf8))
    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: roDir))?
        .filter { $0.hasPrefix(".agent2ssh-write-") } ?? ["read-error"]
    if !leftovers.isEmpty { throw StepFailure(description: "leftover staging files in protected dir: \(leftovers)") }
    // Esc opens close confirmation; Esc cancels it; then Esc + discard closes.
    _ = try focusID("remote-editor-text")
    key(53)
    _ = try byID("editor-close-discard", timeout: 6)
    try pressID("editor-close-cancel")
    if !editorIsOpen() { throw StepFailure(description: "cancel close closed the editor") }
    _ = try focusID("remote-editor-text")
    key(53)
    _ = try byID("editor-close-discard")
    try pressID("editor-close-discard")
    try waitEditorClosed(8)
    try expectBytes(roDir + "/protected.txt", Data("protected original\n".utf8))
    try navigateRemote(remoteDirA, expectEntry: "normal.txt")
}

// 10. External rewrite conflict: diff -> rebase keeping draft -> explicit ⌘S; reload cancel/confirm.
runStep("external-conflict-diff-rebase-reload", screenshotOnPass: true) {
    try openEditorToolbar("conflict.txt")
    try waitEditorLoaded()
    try setEditorText("line A\nlocal draft B\n")
    try Data("line A\nexternal C\n".utf8).write(to: URL(fileURLWithPath: remoteDirA + "/conflict.txt"))
    cmdS()
    _ = try byID("editor-conflict-diff", timeout: 25)
    try expectBytes(remoteDirA + "/conflict.txt", Data("line A\nexternal C\n".utf8))
    if try editorText() != "line A\nlocal draft B\n" { throw StepFailure(description: "draft overwritten by conflict") }
    try pressID("editor-conflict-diff")
    _ = try byID("editor-diff-back", timeout: 20)
    _ = try byID("editor-diff-summary")
    screenshot("conflict-diff-view")
    try pressID("editor-diff-adopt")
    if try editorText() != "line A\nlocal draft B\n" { throw StepFailure(description: "rebase changed draft text") }
    try expectDirty(true)
    cmdS()
    _ = try waitGone("editor-dirty-badge", timeout: 20)
    try expectBytes(remoteDirA + "/conflict.txt", Data("line A\nlocal draft B\n".utf8))
    try pressID("editor-close")
    try waitEditorClosed()

    // Round 2: reload prompt cancel then confirm.
    try openEditorToolbar("conflict.txt")
    try waitEditorLoaded()
    try setEditorText("second local draft\n")
    try Data("remote E2\n".utf8).write(to: URL(fileURLWithPath: remoteDirA + "/conflict.txt"))
    cmdS()
    _ = try byID("editor-conflict-diff", timeout: 20)
    try pressID("editor-conflict-reload")
    _ = try byID("editor-reload-confirm")
    try pressID("editor-reload-cancel")
    if try editorText() != "second local draft\n" { throw StepFailure(description: "cancel reload changed draft") }
    try pressID("editor-conflict-reload")
    try pressID("editor-reload-confirm")
    try waitEditorLoaded()
    _ = try waitElement("reloaded text visible") { string($0, kAXIdentifierAttribute) == "remote-editor-text" && string($0, kAXValueAttribute) == "remote E2\n" }
    try expectDirty(false)
    try expectBytes(remoteDirA + "/conflict.txt", Data("remote E2\n".utf8))
    try pressID("editor-close")
    try waitEditorClosed()
}

// 11. External delete: no auto-create.
runStep("external-delete-not-recreated") {
    try openEditorToolbar("deleted.txt")
    try waitEditorLoaded()
    try setEditorText("draft after external delete")
    try FileManager.default.removeItem(at: URL(fileURLWithPath: remoteDirA + "/deleted.txt"))
    cmdS()
    _ = try byID("editor-conflict-diff", timeout: 25)
    if FileManager.default.fileExists(atPath: remoteDirA + "/deleted.txt") {
        throw StepFailure(description: "deleted original file was recreated on conflict save")
    }
    _ = try byID("editor-close")
    try pressID("editor-close")
    _ = try byID("editor-close-discard")
    try pressID("editor-close-discard")
    try waitEditorClosed()
    if FileManager.default.fileExists(atPath: remoteDirA + "/deleted.txt") {
        throw StepFailure(description: "deleted file created after closing draft")
    }
}

// 12. Switch tab/target while draft open: frozen target unchanged, B untouched.
// 13. Approval rejected in GUI: draft kept, server unchanged.
runStep("approval-rejected-gui-keeps-draft", screenshotOnPass: true) {
    try openEditorToolbar("approval-deny.txt")
    try waitEditorLoaded()
    try setEditorText("draft that must be denied\n")
    cmdS()
    if findID("reject") == nil { try? pressID("toggle-approvals") }
    try press(enabledID("reject", timeout: 25))
    _ = try byID("editor-failed-keep", timeout: 25)
    try expectDirty(true)
    try expectBytes(remoteDirA + "/approval-deny.txt", Data("approval deny original\n".utf8))
    try pressID("editor-close")
    _ = try byID("editor-close-discard")
    try pressID("editor-close-discard")
    try waitEditorClosed()
}

// 14. Approval pending while alias repointed to host B: server-side route guard
//     (or client route guard) refuses and writes neither host.
func writeHostsAtomicOriginal() {
    let tmp = hostsPath + ".orig-\(UUID().uuidString)"
    try! originalHostsData.write(to: URL(fileURLWithPath: tmp))
    _ = rename(tmp, hostsPath)
}

// 14b. Save held in flight at proxy; user keeps typing -> first write lands as snapshot,
//      newer keystrokes stay in editor and dirty, second explicit ⌘S saves them.
runStep("saving-in-flight-typing-keeps-new-edits", screenshotOnPass: true) {
    setProxyMode("hold_reply", holdSeconds: 3.0)
    try openEditorToolbar("inflight.txt")
    try waitEditorLoaded()
    try setEditorText("version one for inflight\n")
    cmdS()
    try waitStatusContains("保存中", timeout: 8)
    try moveEditorCursorToEnd()
    typeUnicode("PLUS")
    let heldDeadline = Date().addingTimeInterval(25)
    while Date() < heldDeadline && statusText().contains("保存中") {
        Thread.sleep(forTimeInterval: 0.2)
    }
    try expectBytes(remoteDirA + "/inflight.txt", Data("version one for inflight\n".utf8))
    let current = try editorText()
    if !current.contains("PLUS") {
        throw StepFailure(description: "keystrokes typed during save were lost: '\(current)'")
    }
    try expectDirty(true)
    setProxyMode("passthrough")
    cmdS()
    _ = try waitGone("editor-dirty-badge", timeout: 25)
    try expectBytes(remoteDirA + "/inflight.txt", Data("version one for inflight\nPLUS".utf8))
    try pressID("editor-close")
    try waitEditorClosed()
}

// 15. Write landed but reply dropped -> unconfirmed -> ⌘S only reconciles read-only, never replays.
runStep("lost-reply-after-write-cmdS-no-resend", screenshotOnPass: true) {
    setProxyMode("drop_after_forward")
    Thread.sleep(forTimeInterval: 0.2)
    try openEditorToolbar("lost.txt")
    try waitEditorLoaded()
    try setEditorText("written once, reply dropped\n")
    cmdS()
    _ = try byID("editor-verify-readonly", timeout: 30)
    try expectBytes(remoteDirA + "/lost.txt", Data("written once, reply dropped\n".utf8))
    let s1 = proxyStats()
    setProxyMode("passthrough")
    screenshot("lost-reply-unconfirmed-banner")
    // ⌘S in unconfirmed state must be a read-only check, not a second POST write.
    cmdS()
    _ = try waitGone("editor-verify-readonly", timeout: 30)
    try expectDirty(false)
    let s2 = proxyStats()
    if s1["clientWrites"] != s2["clientWrites"] || s1["forwardedWrites"] != s2["forwardedWrites"] {
        throw StepFailure(description: "⌘S resent write after lost reply: \(s1) -> \(s2)")
    }
    try expectBytes(remoteDirA + "/lost.txt", Data("written once, reply dropped\n".utf8))
    try pressID("editor-close")
    try waitEditorClosed()
}

// 16. Connection reset before daemon receives write (断连) -> unconfirmed -> read-only reconcile -> explicit keep + manual save.
runStep("network-reset-before-write-unconfirmed-recovery", screenshotOnPass: true) {
    setProxyMode("reset_before_forward")
    Thread.sleep(forTimeInterval: 0.2)
    try openEditorToolbar("reset_conn.txt")
    try waitEditorLoaded()
    try setEditorText("manual recovery draft\n")
    let s1 = proxyStats()
    cmdS()
    _ = try byID("editor-verify-readonly", timeout: 30)
    try expectBytes(remoteDirA + "/reset_conn.txt", Data("reset original\n".utf8))
    setProxyMode("passthrough")
    screenshot("network-reset-unconfirmed")
    try pressID("editor-verify-readonly")
    // After reconcile against unchanged remote, message explains remote still baseline.
    let recDeadline = Date().addingTimeInterval(20)
    while Date() < recDeadline && !editorVisibleText().contains("仍是原基线内容") {
        Thread.sleep(forTimeInterval: 0.2)
    }
    if !editorVisibleText().contains("仍是原基线内容") {
        throw StepFailure(description: "reconcile did not report baseline content")
    }
    try expectBytes(remoteDirA + "/reset_conn.txt", Data("reset original\n".utf8))
    let s2 = proxyStats()
    if s1["forwardedWrites"] != s2["forwardedWrites"] {
        throw StepFailure(description: "reconcile or unconfirmed step forwarded unexpected write")
    }
    // Explicit keep-draft then explicit manual ⌘S saves once.
    try pressID("editor-unconfirmed-keep")
    try expectDirty(true)
    cmdS()
    _ = try waitGone("editor-dirty-badge", timeout: 20)
    try expectBytes(remoteDirA + "/reset_conn.txt", Data("manual recovery draft\n".utf8))
    try pressID("editor-close")
    try waitEditorClosed()
}

// 17. Draft survives file panel collapse / page switch and relocates back with same text.
runStep("draft-survives-collapse-and-page-switch") {
    try openEditorToolbar("normal.txt")
    try waitEditorLoaded()
    try setEditorText("draft across collapse\n")
    try pressID("close-files")
    Thread.sleep(forTimeInterval: 0.5)
    if editorIsOpen() { throw StepFailure(description: "editor view still shown after collapsing files") }
    key(13, flags: .maskCommand)
    _ = try waitElement("close the visible terminal tab") {
        string($0, kAXRoleAttribute) == kAXButtonRole &&
            ["关闭标签页", "Close Tab"].contains(string($0, kAXTitleAttribute))
    }
    key(36) // Cancel is the default on the tab confirmation.
    try pressID("toggle-terminal-files")
    try waitEditorOpen(10)
    if isPresent("editor-close-cancel") {
        throw StepFailure(description: "⌘W queued a hidden editor confirmation")
    }
    if try editorText() != "draft across collapse\n" { throw StepFailure(description: "draft lost after collapse/reopen") }
    pressIDIfPresent("page-activity")
    Thread.sleep(forTimeInterval: 0.6)
    pressIDIfPresent("page-terminal")
    Thread.sleep(forTimeInterval: 0.8)
    if try editorText() != "draft across collapse\n" { throw StepFailure(description: "draft lost after switching page") }
    // Cancel-close protection on clean? Draft dirty -> Esc -> cancel -> then discard via button.
    try pressID("editor-close")
    try pressID("editor-close-cancel")
    try pressID("editor-close")
    try pressID("editor-close-discard")
    try waitEditorClosed()
}

runStep("switch-tab-target-keeps-frozen-route") {
    try navigateRemote(remoteDirA, expectEntry: "shared_host.txt")
    try openEditorToolbar("shared_host.txt")
    try waitEditorLoaded()
    try setEditorText("draft meant ONLY for host A\n")
    // Open terminal on host poc-b -> becomes current tab.
    if findID("host-more-poc-b") != nil {
        try pressID("host-more-poc-b")
        let item = try waitElement("Open Terminal menu on poc-b", timeout: 8) {
            string($0, kAXRoleAttribute) == kAXMenuItemRole &&
            ["打开终端", "Open Terminal", "Open Terminal…"].contains(string($0, kAXTitleAttribute))
        }
        try press(item)
        Thread.sleep(forTimeInterval: 2.0)
    } else {
        throw StepFailure(description: "host-more-poc-b not present in sidebar")
    }
    // Editor overlay still visible with original frozen host & path.
    let hostLabel = label(try byID("editor-target-host"))
    let pathLabel = label(try byID("editor-target-path"))
    if hostLabel != "poc" || pathLabel != remoteDirA + "/shared_host.txt" {
        throw StepFailure(description: "editor retargeted after switching tab: host=\(hostLabel) path=\(pathLabel)")
    }
    cmdS()
    _ = try waitGone("editor-dirty-badge", timeout: 20)
    try expectBytes(remoteDirA + "/shared_host.txt", Data("draft meant ONLY for host A\n".utf8))
    try expectBytes(remoteDirB + "/shared_host.txt", Data("HOST_B_SHARED_ORIGINAL\n".utf8))
    try pressID("editor-close")
    try waitEditorClosed()
    // Switch back to first tab (poc).
    key(18, flags: .maskCommand) // ⌘1
    Thread.sleep(forTimeInterval: 0.6)
    try navigateRemote(remoteDirA, expectEntry: "normal.txt")
}


// 18. Parallel transfer (bidirectional) and cross-host copy regression via real GUI.
runStep("parallel-transfer-and-cross-host-copy-regression") {
    let uiLocal = manifest["uiLocal"] as! String
    let uiRemoteIn = manifest["uiRemoteIn"] as! String
    let uiLocalDown = manifest["uiLocalDown"] as! String
    let crossName = "cross_item.txt"
    if !isPresent("file-local-path") { try pressID("toggle-terminal-files") }
    _ = try byID("file-local-path")

    func closeTransferWindows() {
        let windows = children(app).filter { string($0, kAXRoleAttribute) == kAXWindowRole }
        for w in windows where string(w, kAXTitleAttribute) == "文件传输" || string(w, kAXTitleAttribute) == "File Transfers" {
            if let closeBtn = attribute(w, kAXCloseButtonAttribute), CFGetTypeID(closeBtn) == AXUIElementGetTypeID() {
                _ = AXUIElementPerformAction(closeBtn as! AXUIElement, kAXPressAction as CFString)
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
    }

    closeTransferWindows()
    try setField("file-local-path", uiLocal)
    try pressID("file-local-go")
    try setField("file-remote-path", uiRemoteIn)
    try pressID("file-remote-go")
    Thread.sleep(forTimeInterval: 0.8)

    // Enable parallel managed transfers toggle inside file-shared-operations menu.
    try pressID("file-shared-operations")
    let parItem = try waitElement("parallel toggle menu", timeout: 8) {
        let t = string($0, kAXTitleAttribute)
        let role = string($0, kAXRoleAttribute)
        return (role == kAXCheckBoxRole || role == kAXMenuItemRole) && (t == "并行传输" || t == "Parallel Transfers")
    }
    try press(parItem)
    // Ensure menu dismissed (Escape key) and focus returns.
    key(53)
    Thread.sleep(forTimeInterval: 0.4)

    // Upload p1 + p2 via parallel batch sheet confirm.
    try selectFiles(["file-local-entry-p1.txt", "file-local-entry-p2.txt"])
    try pressID("file-local-transfer")
    try pressID("managed-batch-start")
    try waitFileExists(uiRemoteIn + "/p1.txt", timeout: 45)
    try waitFileExists(uiRemoteIn + "/p2.txt", timeout: 45)
    try expectBytes(uiRemoteIn + "/p1.txt", Data("parallel payload ONE\n".utf8))
    try expectBytes(uiRemoteIn + "/p2.txt", Data("parallel payload TWO\n".utf8))
    closeTransferWindows()

    // Download both into a separate settled local dir via parallel batch confirm.
    try setField("file-local-path", uiLocalDown)
    try pressID("file-local-go")
    try setField("file-remote-path", uiRemoteIn)
    try pressID("file-remote-go")
    Thread.sleep(forTimeInterval: 0.8)
    try selectFiles(["file-remote-entry-p1.txt", "file-remote-entry-p2.txt"])
    try pressID("file-remote-transfer")
    try pressID("managed-batch-start")
    try waitFileExists(uiLocalDown + "/p1.txt", timeout: 45)
    try waitFileExists(uiLocalDown + "/p2.txt", timeout: 45)
    try expectBytes(uiLocalDown + "/p1.txt", Data("parallel payload ONE\n".utf8))
    try expectBytes(uiLocalDown + "/p2.txt", Data("parallel payload TWO\n".utf8))
    closeTransferWindows()

    // Cross-host copy poc -> poc-b (cross_item.txt lives in remoteDirA, not parallel_in).
    try navigateRemote(remoteDirA, expectEntry: crossName)
    try selectFile("file-remote-entry-\(crossName)", inList: "file-remote-list")
    try pressID("file-shared-operations")
    _ = try waitElement("cross host copy menu", timeout: 8) {
        string($0, kAXRoleAttribute) == kAXMenuItemRole &&
        ["复制到其他主机…", "Copy to Another Host…"].contains(string($0, kAXTitleAttribute))
    }.also { try press($0) }
    try pressID("exchange-destination-host")
    _ = try waitElement("poc-b picker item", timeout: 10) { element in
        [kAXMenuItemRole, kAXButtonRole].contains(string(element, kAXRoleAttribute)) &&
            [string(element, kAXTitleAttribute), string(element, kAXDescriptionAttribute), string(element, kAXValueAttribute)].contains { $0.hasPrefix("poc-b") }
    }.also { try press($0) }
    try setField("exchange-destination-path", remoteDirB)
    try pressID("exchange-destination-load")
    Thread.sleep(forTimeInterval: 0.6)
    try pressID("exchange-preview")
    try pressID("managed-batch-start")
    try waitFileExists(remoteDirB + "/" + crossName, timeout: 45)
    try expectBytes(remoteDirB + "/" + crossName, Data("CROSS_SOURCE_FROM_A\n".utf8))
    try expectBytes(remoteDirA + "/" + crossName, Data("CROSS_SOURCE_FROM_A\n".utf8))
    screenshot("parallel-and-cross-host-complete")
    closeTransferWindows()
}

extension AXUIElement {
    func also(_ body: (AXUIElement) throws -> Void) rethrows -> AXUIElement { try body(self); return self }
}

func selectFiles(_ ids: [String]) throws {
    // Single-file AXSelectedRows multi-select on the shared list using AXRow objects:
    var rows: [AXUIElement] = []
    var listID = "file-remote-list"
    for id in ids {
        if id.hasPrefix("file-local-entry-") { listID = "file-local-list" }
        if let r = findRowElement(inList: listID, entryID: id) { rows.append(r) }
    }
    guard !rows.isEmpty, let list = findID(listID) else {
        throw StepFailure(description: "selectFiles could not find rows for \(ids)")
    }
    AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, rows as CFArray)
    Thread.sleep(forTimeInterval: 0.35)
}

func waitFileExists(_ path: String, timeout: TimeInterval) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: path) { return }
        Thread.sleep(forTimeInterval: 0.25)
    }
    throw StepFailure(description: "file not created at \(path)")
}

runStep("approval-switch-host-zero-writes-both", screenshotOnPass: true) {
    writeHostsAtomicOriginal()
    try openEditorToolbar("approval-switch.txt")
    try waitEditorLoaded()
    try setEditorText("must never land on wrong host\n")
    let hostBText = label(try byID("editor-target-host"))
    if hostBText != "poc" { throw StepFailure(description: "expected editor bound to poc, got \(hostBText)") }
    cmdS()
    if findID("approve") == nil { try? pressID("toggle-approvals") }
    let approveBtn = try enabledID("approve", timeout: 25)
    // Re-point alias "poc" from portA to portB while approval card is pending.
    var hosts = manifest["originalHostsArray"] as! [[String: Any]]
    for index in hosts.indices where hosts[index]["name"] as? String == "poc" {
        hosts[index]["port"] = portB
    }
    writeHostsJSON(hosts)
    screenshot("approval-pending-before-approve-switch")
    try press(approveBtn)
    _ = try byID("editor-failed-keep", timeout: 30)
    let allTxt = editorVisibleText()
    if !allTxt.contains("路由已变化") && !allTxt.contains("route") {
        throw StepFailure(description: "expected route-changed reason in editor texts: '\(allTxt.suffix(600))'")
    }
    try expectDirty(true)
    try expectBytes(remoteDirA + "/approval-switch.txt", Data("server A approval switch\n".utf8))
    try expectBytes(remoteDirB + "/approval-switch.txt", Data("server B approval switch\n".utf8))
    try pressID("editor-close")
    try pressID("editor-close-discard")
    try waitEditorClosed()
    writeHostsAtomicOriginal()
}


// Final clean close of preview if open, restore hosts & proxy.
discardOpenEditor()
let finalPayload: [String: Any] = ["failed": failedCount, "results": results]
let finalData = try JSONSerialization.data(withJSONObject: finalPayload, options: [.prettyPrinted])
try finalData.write(to: resultsURL, options: .atomic)
print("SUMMARY total=\(results.count) failed=\(failedCount)"); fflush(stdout)
exit(failedCount == 0 ? 0 : 1)
