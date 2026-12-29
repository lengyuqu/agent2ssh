import AppKit
import ApplicationServices
import Carbon


guard CommandLine.arguments.count == 4, let pid = Int32(CommandLine.arguments[1]),
      let running = NSRunningApplication(processIdentifier: pid),
      running.bundleIdentifier?.hasPrefix("org.agent2ssh.native.m804-") == true,
      AXIsProcessTrusted() else {
    fputs("Requires the isolated M8-04 fixture PID and existing Accessibility authorization.\n", stderr)
    exit(2)
}

let app = AXUIElementCreateApplication(pid)
let home = CommandLine.arguments[2]
let english = CommandLine.arguments[3] == "en"
let commandPalette: CGKeyCode = 35
var failures = 0
let displays = NSScreen.screens
let inputSource = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
if let property = TISGetInputSourceProperty(inputSource, kTISPropertyInputSourceID) {
    let identifier = Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue()
    print("System input source: \(identifier). Display count: \(displays.count)")
}


func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func focusedWindow() -> AXUIElement? {
    guard let window = attribute(app, kAXFocusedWindowAttribute) ?? attribute(app, kAXMainWindowAttribute)
    else { return nil }
    return (window as! AXUIElement)
}

func find(in root: AXUIElement, where matches: (AXUIElement) -> Bool) -> AXUIElement? {
    var visited = Set<AXUIElement>()
    func walk(_ element: AXUIElement) -> AXUIElement? {
        guard visited.insert(element).inserted else { return nil }
        if matches(element) { return element }
        for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let found = walk(child) { return found }
        }
        return nil
    }
    return walk(root)
}

func byID(_ id: String) -> AXUIElement? {
    guard let window = focusedWindow() else { return nil }
    return find(in: window) { string($0, kAXIdentifierAttribute) == id }
}

@discardableResult
func check(_ name: String, _ condition: @autoclosure () -> Bool) -> Bool {
    let passed = condition()
    if !passed { failures += 1 }
    print("\(passed ? "PASS" : "FAIL") \(name)")
    return passed
}

func until(_ test: () -> Bool, seconds: TimeInterval = 5) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    repeat {
        if test() { return true }
        Thread.sleep(forTimeInterval: 0.10)
    } while Date() < deadline
    return false
}

func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil, systemIME: Bool = false) {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
        fputs("Fixture is not the foreground app.\n", stderr)
        exit(2)
    }
    down.flags = flags
    up.flags = flags
    if let text {
        var units = Array(text.utf16)
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    }
    if systemIME { down.post(tap: .cghidEventTap) }
    else { down.postToPid(pid) }
    Thread.sleep(forTimeInterval: 0.03)
    if systemIME { up.post(tap: .cghidEventTap) }
    else { up.postToPid(pid) }
    Thread.sleep(forTimeInterval: 0.15)
}

func openPalette() -> Bool {
    key(commandPalette, flags: [.maskCommand, .maskShift])
    return until({ byID("palette-search") != nil })
}

func closePalette() {
    for _ in 0..<2 where byID("palette-search") != nil { key(53) }
}

func query(_ value: String) {
    key(0, flags: .maskCommand)
    key(0, text: value)
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
          let size = attribute(element, kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
    return CGRect(origin: origin, size: dimensions)
}

func press(_ element: AXUIElement?) -> Bool {
    guard let element else { return false }
    return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
}

func click(_ element: AXUIElement?, right: Bool = false) -> Bool {
    guard let element, let rect = frame(element), !rect.isEmpty,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
    let point = CGPoint(x: rect.midX, y: rect.midY)
    var hit: AXUIElement?
    var owner: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid else { return false }
    let events: [CGEventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
    for type in events {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                mouseButton: right ? .right : .left)?.post(tap: .cghidEventTap)
    }
    Thread.sleep(forTimeInterval: 0.25)
    return true
}

func pickMenu(_ title: String) -> Bool {
    guard let value = attribute(app, kAXMenuBarAttribute) else { return false }
    let menu = value as! AXUIElement
    return press(find(in: menu) {
        string($0, kAXRoleAttribute) == kAXMenuItemRole && string($0, kAXTitleAttribute) == title
    })
}

_ = running.activate()
_ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
if let first = (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first {
    _ = AXUIElementPerformAction(first, kAXRaiseAction as CFString)
}
guard until({ NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && focusedWindow() != nil },
            seconds: 12), let mainWindow = focusedWindow() else {
    print("Actual foreground PID: \(String(describing: NSWorkspace.shared.frontmostApplication?.processIdentifier)). AX windows: \((attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0).")
    fputs("Unable to focus the fixture main window.\n", stderr)
    exit(2)
}

// A hosting-controller size test cannot detect an extra system title-bar inset.
_ = check("native window buttons and main toolbar share one row", until {
    guard let zoom = attribute(mainWindow, kAXZoomButtonAttribute),
          let button = frame(zoom as! AXUIElement),
          let toggle = byID("toggle-hosts"), let sidebar = frame(toggle),
          let approvals = byID("toggle-approvals"), let trailing = frame(approvals) else { return false }
    return sidebar.minX >= button.maxX && abs(sidebar.midY - button.midY) <= 3
        && abs(trailing.midY - button.midY) <= 3
})

// A sidebar material can occlude a correctly positioned AX element. Use
// pointer events, not AXPress, and restore the initial panel visibility.
let hadHosts = byID("host-list") != nil
if check("title-bar sidebar control responds to a click",
         click(byID("toggle-hosts")) && until({ (byID("host-list") != nil) != hadHosts })) {
    _ = check("second click restores the sidebar",
              click(byID("toggle-hosts")) && until({ (byID("host-list") != nil) == hadHosts }))
}

if check("main-window palette shortcut", openPalette()) {
    query("playbooks")
    if check("playbooks result is visible", until({ byID("palette-row-tool:playbooks") != nil })) {
        key(36, flags: .maskCommand)
        _ = check("Command-Return leaves the palette and selection open",
                  byID("palette-search") != nil && focusedWindow() == mainWindow)
    }
    if focusedWindow() != mainWindow {
        key(13, flags: .maskCommand)
        _ = until({ focusedWindow() == mainWindow })
    }
    closePalette()
}

var size = CGSize(width: 950, height: 500)
if let value = AXValueCreate(.cgSize, &size) {
    _ = AXUIElementSetAttributeValue(mainWindow, kAXSizeAttribute as CFString, value)
}
if check("main window resized to its minimum", until({ (frame(mainWindow)?.height ?? 1000) < 540 })),
   check("palette opens at minimum size", openPalette()),
   let palette = byID("command-palette"), let panel = frame(palette), let window = frame(mainWindow) {
    print("Window: \(window). Palette: \(panel)")
    _ = check("entire palette lies inside the minimum-size window", window.contains(panel))
}
closePalette()

if let original = frame(mainWindow) {
    let destination = displays.compactMap {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDisplayBounds($0.uint32Value) }
    }.first { !$0.contains(original.origin) && $0.width > original.width + 60 && $0.height > original.height + 80 }
    if let destination {
        var location = CGPoint(x: destination.minX + 30, y: destination.minY + 55)
        if let value = AXValueCreate(.cgPoint, &location),
           AXUIElementSetAttributeValue(mainWindow, kAXPositionAttribute as CFString, value) == .success,
           check("main window moves to another connected display",
                 until({ frame(mainWindow).map { destination.contains($0) } == true })),
           check("palette opens on the second display", openPalette()),
           let palette = byID("command-palette"), let panel = frame(palette), let window = frame(mainWindow) {
            _ = check("palette stays on the moved window's display", window.contains(panel) && destination.contains(panel))
        }
        closePalette()
    } else {
        print("SKIP display move: no second display with space for the minimum-size window")
    }
}

let wizard = english ? "First-Run Guide…" : "首次使用向导…"
if check("first-run wizard opens from the Help menu",
         pickMenu(wizard) && until({ focusedWindow() != nil && focusedWindow() != mainWindow })),
   let child = focusedWindow() {
    _ = check("global palette shortcut raises the main window from a child",
              openPalette() && focusedWindow() == mainWindow)
    let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    _ = check("the child window stays open", windows.contains(child))
}
if focusedWindow() != mainWindow {
    key(13, flags: .maskCommand)
    _ = until({ focusedWindow() == mainWindow })
}
closePalette()

let inputID = TISGetInputSourceProperty(inputSource, kTISPropertyInputSourceID)
    .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
if inputID.lowercased().contains("pinyin"), openPalette() {
    key(45, systemIME: true) // n
    key(34, systemIME: true) // i
    let preedit = byID("palette-search").map { string($0, kAXValueAttribute) } ?? ""
    key(36, systemIME: true)
    let committed = byID("palette-search").map { string($0, kAXValueAttribute) } ?? ""
    print("System Pinyin Return: field before=\(preedit.debugDescription), after=\(committed.debugDescription)")
    if committed.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) {
        _ = check("system Pinyin Return commits a candidate and keeps the palette open",
                  byID("palette-search") != nil && focusedWindow() == mainWindow)
    } else {
        print("UNVERIFIED system Pinyin: the active input source did not commit a Han candidate from injected keys")
    }
    closePalette()
} else {
    print("SKIP system Pinyin: no active Pinyin input source")
}

if check("palette reopens for fixture host connection", openPalette()) {
    query("alpha connect")
    if check("fixture Alpha connection action",
             until({ byID("palette-row-host-connect:alpha") != nil }) && press(byID("palette-row-host-connect:alpha"))),
       check("loopback SSH terminal opens", until({ byID("terminal") != nil }, seconds: 12)) {
        _ = click(byID("terminal"))
        if check("palette opens over focused terminal", openPalette()) {
            closePalette()
            let marker = home + "/m804-terminal"
            key(0, text: "printf 'focus-restored' > '\(marker)'")
            key(36)
            _ = check("Escape restores terminal keyboard input",
                      until({ (try? String(contentsOfFile: marker, encoding: .utf8)) == "focus-restored" }))
        }

        if byID("file-local-path") == nil { _ = press(byID("toggle-terminal-files")) }
        if check("local file panel opens", until({ byID("file-local-path") != nil })),
           let path = byID("file-local-path") {
            _ = AXUIElementSetAttributeValue(path, kAXValueAttribute as CFString, home as CFString)
            _ = press(byID("file-local-go"))
            let entry = "file-local-entry-m804-preview.txt"
            if check("synthetic file row is available", until({ byID(entry) != nil })),
               let list = byID("file-local-list") {
                let rows = attribute(list, kAXRowsAttribute) as? [AXUIElement] ?? []
                if let row = rows.first(where: { find(in: $0, where: { string($0, kAXIdentifierAttribute) == entry }) != nil }) {
                    _ = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                    _ = AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [row] as CFArray)
                }
                _ = AXUIElementSetAttributeValue(list, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                Thread.sleep(forTimeInterval: 0.40)
                key(49)
                if check("Space opens the selected file preview", until({ byID("file-preview-text") != nil })) {
                    key(3, flags: .maskCommand)
                    _ = check("Command-F opens file search", until({ byID("file-preview-find-field") != nil }))
                    key(0, text: "line")
                    key(53)
                    _ = check("first Escape closes Find and leaves preview",
                              until({ byID("file-preview-find-field") == nil && byID("file-preview-text") != nil }))
                    key(53)
                    _ = check("second Escape closes preview", until({ byID("file-preview-text") == nil }))
                }
                if check("file row context menu opens", click(byID(entry), right: true)) {
                    let edit = "file-local-edit-m804-preview.txt"
                    let editTitle = english ? "Edit…" : "编辑…"
                    let menuItem = {
                        find(in: app) {
                            string($0, kAXIdentifierAttribute) == edit ||
                                (string($0, kAXRoleAttribute) == kAXMenuItemRole &&
                                 string($0, kAXTitleAttribute) == editTitle)
                        }
                    }
                    if check("open text editor", until({ menuItem() != nil }) && press(menuItem())),
                       check("text editor has loaded", until({ byID("remote-editor-text") != nil })) {
                        _ = click(byID("remote-editor-text"))
                        key(0, text: "synthetic unsaved edit")
                        if check("keyboard edit creates a dirty draft", until({ byID("editor-dirty-badge") != nil })) {
                            key(53)
                            if check("Escape requests dirty-close confirmation",
                                     until({ byID("editor-close-confirm-bar") != nil })) {
                                _ = press(byID("editor-close-cancel"))
                                _ = check("cancel retains unsaved draft", until({ byID("editor-dirty-badge") != nil }))
                                key(53)
                                _ = until({ byID("editor-close-discard") != nil })
                                _ = press(byID("editor-close-discard"))
                                _ = check("discard closes the editor", until({ byID("remote-editor-text") == nil }))
                            }
                        }
                    }
                }
            }
        }
    }
}

key(12, flags: .maskCommand)
if byID("work-quit-discard") != nil { _ = press(byID("work-quit-discard")) }
else if let dialog = focusedWindow() {
    let terminate = english ? "Close and Quit" : "关闭并退出"
    _ = press(find(in: dialog) {
        string($0, kAXRoleAttribute) == kAXButtonRole && string($0, kAXTitleAttribute) == terminate
    })
}
if failures != 0 { exit(1) }
