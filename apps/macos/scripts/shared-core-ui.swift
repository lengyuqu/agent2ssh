import AppKit
import ApplicationServices
import Foundation

let arguments = CommandLine.arguments
guard ([3, 4, 5].contains(arguments.count)), let pid = Int32(arguments[1]) else { exit(2) }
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


if arguments.count == 4 {
    let root = URL(fileURLWithPath: arguments[3])
    let receipt = root.appendingPathComponent("ui-journal")
    let replayCommand = "printf 'UI_%s\\n' BLOCK_OUTPUT; printf x >> ui-journal"
    func terminalText() -> String {
        guard let terminal = first(app, matching: { string($0, kAXIdentifierAttribute) == "terminal" }) else { return "" }
        return string(terminal, kAXValueAttribute)
    }
    func waitForTerminal(_ label: String, _ predicate: (String) -> Bool) {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if predicate(terminalText()) { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
        fputs("Terminal condition failed: \(label)\n\(terminalText().split(separator: "\n").prefix(5).joined(separator: "\n"))\n", stderr)
        exit(1)
    }
    func waitForReceipt(_ expected: String) {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline && (try? Data(contentsOf: receipt)) != Data(expected.utf8) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard (try? Data(contentsOf: receipt)) == Data(expected.utf8) else {
            fputs("Unexpected number of command executions.\n", stderr)
            exit(1)
        }
    }
    func waitForPrompt() {
        waitForTerminal("returned shell prompt") {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("poc>")
        }
    }
    func waitForReplayInput() {
        waitForTerminal("history inserted in current shell input line") { text in
            text.split(separator: "\n").last(where: {
                !$0.trimmingCharacters(in: .whitespaces).isEmpty
            })?.trimmingCharacters(in: .whitespaces) == "poc> " + replayCommand
        }
    }
    func ensureActive() {
        // Accessibility can raise an already running app even when this
        // command-line driver itself is not the frontmost process.
        _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = nsApp?.activate(options: [.activateAllWindows])
        if let window = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() {
            _ = AXUIElementPerformAction(window as! AXUIElement, kAXRaiseAction as CFString)
        }
        let deadline = Date().addingTimeInterval(5)
        while attribute(app, kAXFrontmostAttribute) as? Bool != true && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        guard attribute(app, kAXFrontmostAttribute) as? Bool == true else {
            fputs("Fixture app did not become frontmost.\n", stderr)
            exit(1)
        }
    }
    func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        ensureActive()
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.postToPid(pid)
        }
        Thread.sleep(forTimeInterval: 0.2)
    }
    func typeTerminal(_ text: String) {
        ensureActive()
        for character in text {
            var units = Array(String(character).utf16)
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
            event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            event?.postToPid(pid)
            CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)?.postToPid(pid)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }
    func terminalFrame() -> CGRect {
        let terminal = byID("terminal")
        guard let position = attribute(terminal, kAXPositionAttribute),
              let dimensions = attribute(terminal, kAXSizeAttribute) else { exit(1) }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &point)
        AXValueGetValue(dimensions as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }
    func postPointer(_ event: CGEvent?, at target: CGPoint) {
        guard let event else { exit(1) }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        guard let window = windows.first(where: { item in
            guard item[kCGWindowLayer as String] as? Int == 0,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return rect.contains(target)
        }), window[kCGWindowOwnerPID as String] as? Int32 == pid,
              let number = window[kCGWindowNumber as String] as? Int64 else {
            fputs("Pointer target is outside the frontmost fixture window.\n", stderr)
            exit(1)
        }
        var hit: AXUIElement?
        var hitPID: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),
                  Float(target.x), Float(target.y), &hit) == .success,
              let hit, AXUIElementGetPid(hit, &hitPID) == .success, hitPID == pid else {
            fputs("Fixture is covered at the pointer target.\n", stderr)
            exit(1)
        }
        event.location = target
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
        // AppKit performs hit-testing for the scrollback gutter using the
        // window server's actual pointer dispatch. Only the fixture's
        // frontmost window is eligible for these pointer events.
        event.post(tap: .cgSessionEventTap)
    }
    func clickTerminal(at target: CGPoint) {
        ensureActive()
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: target, mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: 1)
            postPointer(event, at: target)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }
    func focusTerminal() {
        let frame = terminalFrame()
        clickTerminal(at: CGPoint(x: frame.minX + frame.width * 0.24, y: frame.minY + frame.height * 0.55))
    }
    func openCommandBlocks() {
        // Toolbar mode puts command blocks in the terminal actions menu.
        let id = "open-terminal-command-blocks"
        if first(app, matching: { string($0, kAXIdentifierAttribute) == id }) == nil {
            press(byID("terminal-list"))
        }
        press(byID(id))
    }
    func clickTopFoldMarker() {
        let frame = terminalFrame()
        clickTerminal(at: CGPoint(x: frame.minX + 11, y: frame.minY + 15))
    }
    func scrollTerminal(_ wheel: Int32) {
        let frame = terminalFrame()
        ensureActive()
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: wheel, wheel2: 0, wheel3: 0)
        postPointer(event, at: CGPoint(x: frame.midX, y: frame.midY))
        Thread.sleep(forTimeInterval: 0.3)
    }
    press(byID("page-terminal"))
    press(byID("host-more-poc"))
    press(byLabel(["打开终端", "Open Terminal", "Open Terminal…"], roles: [kAXMenuItemRole, kAXButtonRole]))
    waitForTerminal("shell prompt") { $0.contains("poc>") }
    if first(app, matching: { string($0, kAXIdentifierAttribute) == "file-local-path" }) != nil {
        press(enabledID("toggle-terminal-files"))
    }
    focusTerminal()
    typeTerminal(replayCommand)
    key(36)
    waitForFiles([receipt])
    waitForTerminal("output and returned prompt") { $0.contains("UI_BLOCK_OUTPUT") && $0.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("poc>") }
    guard (try? Data(contentsOf: receipt)) == Data("x".utf8) else { exit(1) }
    openCommandBlocks()
    screenshot("app-command-panel-open")
    _ = byID("terminal-command-search")
    setValue("terminal-command-search", "UI_BLOCK_OUTPUT")
    press(byID("terminal-command-block"))
    _ = byID("terminal-command-output")
    screenshot("app-command-block-output-search")
    press(byID("close-command-panel"))
    focusTerminal()
    key(15, flags: .maskControl)  // Control-R, physical R key
    _ = byID("terminal-command-search")
    typeTerminal("ui-journal")
    _ = wait("focused history search query") { string($0, kAXIdentifierAttribute) == "terminal-command-search" &&
        string($0, kAXValueAttribute) == "ui-journal" }
    _ = byID("terminal-history-entry")
    screenshot("app-command-history-search")
    ensureActive()
    press(enabledID("terminal-history-entry"))
    Thread.sleep(forTimeInterval: 0.7)
    guard (try? Data(contentsOf: receipt)) == Data("x".utf8) else {
        fputs("History selection executed without Return.\n", stderr)
        exit(1)
    }
    waitForReplayInput()
    screenshot("app-command-history-inserted")
    key(36)
    waitForReceipt("xx")
    waitForPrompt()

    // Return while the native search field has focus selects the highlighted
    // history entry. The same key must not leak into the terminal afterwards.
    key(15, flags: .maskControl)
    _ = byID("terminal-command-search")
    typeTerminal("ui-journal")
    _ = wait("history keyboard query") { string($0, kAXIdentifierAttribute) == "terminal-command-search" &&
        string($0, kAXValueAttribute) == "ui-journal" }
    key(36)
    waitForReplayInput()
    guard (try? Data(contentsOf: receipt)) == Data("xx".utf8) else {
        fputs("Return in the history search executed the command.\n", stderr)
        exit(1)
    }
    key(36)
    waitForReceipt("xxx")
    waitForPrompt()

    // Closing search with Escape must return keyboard input to the same PTY.
    key(15, flags: .maskControl)
    _ = byID("terminal-command-search")
    key(53)
    let closeDeadline = Date().addingTimeInterval(5)
    while first(app, matching: { string($0, kAXIdentifierAttribute) == "terminal-command-search" }) != nil &&
            Date() < closeDeadline { Thread.sleep(forTimeInterval: 0.1) }
    guard first(app, matching: { string($0, kAXIdentifierAttribute) == "terminal-command-search" }) == nil else {
        fputs("Escape did not dismiss history.\n", stderr)
        exit(1)
    }
    typeTerminal("printf y >> ui-journal")
    key(36)
    waitForReceipt("xxxy")
    waitForPrompt()

    // Search while a command is still running. The fixture gates output and
    // completion independently, so a metadata refresh at exit cannot make
    // this test pass.
    typeTerminal("while [ ! -f release-ui-output ]; do sleep .1; done; printf 'LATE_%s\\n' OUTPUT; while [ ! -f release-ui-finish ]; do sleep .1; done")
    key(36)
    openCommandBlocks()
    setValue("terminal-command-search", "LATE_OUTPUT")
    Thread.sleep(forTimeInterval: 0.4)
    guard first(app, matching: { string($0, kAXIdentifierAttribute) == "terminal-command-block" }) == nil else {
        fputs("Search matched the output before the program produced it.\n", stderr)
        exit(1)
    }
    try! Data().write(to: root.appendingPathComponent("release-ui-output"))
    press(byID("terminal-command-block"))
    _ = byID("terminal-command-output")
    screenshot("app-command-streaming-search")
    try! Data().write(to: root.appendingPathComponent("release-ui-finish"))
    press(byID("close-command-panel"))
    waitForPrompt()
    // Keep later scrollback so the command's header can anchor the viewport
    // in both layouts. The second command's output should move into view
    // when the first command's body is hidden.
    typeTerminal("printf 'FOLD_%s\\n' BODY_A BODY_B; seq 1 60")
    key(36)
    waitForPrompt()
    typeTerminal("printf 'AFTER_%s\\n' FOLD_MARK; seq 61 120")
    key(36)
    waitForPrompt()
    openCommandBlocks()
    setValue("terminal-command-search", "FOLD_BODY_A")
    press(byID("terminal-command-block"))
    press(enabledID("terminal-command-fold"))
    waitForTerminal("panel folds the original terminal rows") {
        $0.contains("已折叠") && !$0.contains("FOLD_BODY_A") && $0.contains("AFTER_FOLD_MARK")
    }
    _ = byID("terminal-command-output")
    press(enabledID("terminal-command-fold"))
    press(byID("close-command-panel"))
    waitForTerminal("expanded block at viewport top") { $0.hasPrefix("poc> printf 'FOLD_") && $0.contains("FOLD_BODY_A") && !$0.contains("AFTER_FOLD_MARK") }
    screenshot("app-scrollback-block-expanded")

    clickTopFoldMarker()
    waitForTerminal("fold hides body and moves later output up") {
        $0.hasPrefix("poc> printf 'FOLD_") && $0.contains("已折叠") &&
            !$0.contains("FOLD_BODY_A") && $0.contains("AFTER_FOLD_MARK")
    }
    screenshot("app-scrollback-block-folded")
    scrollTerminal(-4)
    waitForTerminal("scroll down from folded header") { !$0.contains("已折叠") && !$0.contains("FOLD_BODY_A") }
    scrollTerminal(4)
    waitForTerminal("scroll back to folded header") { $0.hasPrefix("poc> printf 'FOLD_") && $0.contains("已折叠") }

    clickTopFoldMarker()
    waitForTerminal("unfold restores original body in place") {
        $0.hasPrefix("poc> printf 'FOLD_") && $0.contains("FOLD_BODY_A") &&
            !$0.contains("已折叠") && !$0.contains("AFTER_FOLD_MARK")
    }
    screenshot("app-scrollback-block-restored")
    clickTopFoldMarker()
    waitForTerminal("fold again before typing") { $0.contains("已折叠") && !$0.contains("FOLD_BODY_A") }
    typeTerminal("printf z >> ui-journal")
    key(36)
    waitForReceipt("xxxyz")
    waitForPrompt()
    print("PASS actual scrollback fold and unfold via gutter, projected scrolling, and input to the original live PTY")
    print("PASS actual command output search while running, Control-R, click and keyboard insertion without submit, Escape focus, explicit Return executes once")
    exit(0)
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
    // Space is local to the focused list. Esc from the text view must
    // return to that list, preserving the row for the second Space.
    func fileKey(_ code: CGKeyCode) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = []
            event?.postToPid(pid)
        }
        Thread.sleep(forTimeInterval: 0.25)
    }
    selectFile("file-local-entry-preview.json")
    let fileList = byID("file-local-list")
    guard AXUIElementSetAttributeValue(fileList, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    else { exit(1) }
    for _ in 0..<2 {
        fileKey(49)
        let text = byID("file-preview-text")
        guard string(text, kAXValueAttribute) == "{\"test\": 42}\n" else { exit(1) }
        _ = AXUIElementSetAttributeValue(text, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        fileKey(53)
        _ = wait("focus restored to file list") { element in
            string(element, kAXIdentifierAttribute) == "file-local-list" &&
            attribute(element, kAXFocusedAttribute) as? Bool == true
        }
    }
    print("PASS Space opened the same preview twice, Esc restored list focus")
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
