import AppKit
import ApplicationServices
import Carbon
import Security
import UserNotifications

func fail(_ message: String) -> Never {
    fputs("\(message)\n", stderr)
    exit(1)
}

func json(_ value: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

func inputSourceID() -> String {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
}

func knownPinyin(_ source: String) -> Bool {
    source.lowercased().contains("pinyin") || source == "com.apple.inputmethod.SCIM.ITABC"
}

func lockState() -> String {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return "unavailable" }
    if session["CGSSessionScreenIsLocked"] as? Bool == true { return "locked" }
    return session[kCGSessionOnConsoleKey as String] as? Bool == true ? "unlocked" : "unavailable"
}

func defaultKeychainStatus() -> String {
    var keychain: SecKeychain?
    guard SecKeychainCopyDefault(&keychain) == errSecSuccess, let keychain else { return "unavailable" }
    var flags: SecKeychainStatus = 0
    guard SecKeychainGetStatus(keychain, &flags) == errSecSuccess else { return "unavailable" }
    return (flags & SecKeychainStatus(kSecUnlockStateStatus)) != 0 ? "unlocked" : "locked"
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--screen-state"] {
    print(lockState())
    exit(0)
}
if arguments == ["--probe"] {
    let source = inputSourceID()
    json(["screen": lockState(), "displays": NSScreen.screens.count, "input_source": source,
          "known_pinyin": knownPinyin(source),
          "accessibility": AXIsProcessTrusted(), "post_events": CGPreflightPostEventAccess(),
          "default_keychain": defaultKeychainStatus()])
    exit(0)
}

let prefix = "org.agent2ssh.fixture.m1105-"
if arguments.count >= 2, arguments[0] == "--notification-status" || arguments[0] == "--clear-notifications" {
    guard arguments[1].hasPrefix(prefix), Bundle.main.bundleIdentifier == arguments[1],
          Bundle.main.bundleURL.pathExtension == "app" else { fail("Requires the dedicated fixture app bundle") }
    Task { @MainActor in
        let center = UNUserNotificationCenter.current()
        if arguments[0] == "--notification-status" {
            let settings = await center.notificationSettings()
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            json(["authorization": settings.authorizationStatus.rawValue, "alerts": settings.alertSetting.rawValue,
                  "can_alert": allowed && settings.alertSetting == .enabled])
            exit(0)
        }
        let identifiers = arguments.dropFirst(2)
        guard !identifiers.isEmpty, identifiers.allSatisfy({
            $0.hasPrefix("approval-") && UUID(uuidString: String($0.dropFirst("approval-".count))) != nil
        }) else { fail("Requires synthetic approval notification identifiers") }
        let ids = Array(identifiers)
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        try? await Task.sleep(for: .milliseconds(300))
        let delivered = await center.deliveredNotifications().map(\.request.identifier)
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        guard ids.allSatisfy({ !delivered.contains($0) && !pending.contains($0) }) else {
            fail("Synthetic notifications still present after cleanup")
        }
        print("PASS synthetic notifications absent from pending and delivered lists")
        exit(0)
    }
    RunLoop.main.run()
    fail("Notification probe did not complete")
}

func fixtureApplication(_ target: pid_t, identifier: String) -> NSRunningApplication? {
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
        if let candidate = NSRunningApplication(processIdentifier: target),
           candidate.bundleIdentifier == identifier, candidate.isFinishedLaunching { return candidate }
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
    }
    return nil
}

guard arguments.count >= 4, let pid = Int32(arguments[1]), arguments[2].hasPrefix(prefix),
      let running = fixtureApplication(pid, identifier: arguments[2]), AXIsProcessTrusted() else {
    fail("Requires the dedicated fixture PID and existing Accessibility authorization")
}
let application = AXUIElementCreateApplication(pid)

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    attribute(element, name) as? String ?? ""
}

func find(in root: AXUIElement, id: String) -> AXUIElement? {
    var seen = Set<AXUIElement>()
    func walk(_ element: AXUIElement) -> AXUIElement? {
        guard seen.insert(element).inserted else { return nil }
        if string(element, kAXIdentifierAttribute) == id { return element }
        for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let matched = walk(child) { return matched }
        }
        return nil
    }
    return walk(root)
}

func byID(_ id: String) -> AXUIElement? {
    let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
    for window in windows {
        if let match = find(in: window, id: id) { return match }
    }
    return nil
}

func until(_ predicate: () -> Bool, seconds: TimeInterval = 8) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    repeat {
        if predicate() { return true }
        Thread.sleep(forTimeInterval: 0.12)
    } while Date() < deadline
    return false
}

func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil, hardware: Bool = false) {
    guard lockState() == "unlocked", NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
        fail("Fixture lost the unlocked foreground session")
    }
    down.flags = flags
    up.flags = flags
    if let text {
        var units = Array(text.utf16)
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    }
    if hardware { down.post(tap: .cghidEventTap) } else { down.postToPid(pid) }
    Thread.sleep(forTimeInterval: 0.04)
    if hardware { up.post(tap: .cghidEventTap) } else { up.postToPid(pid) }
    Thread.sleep(forTimeInterval: 0.18)
}

func click(_ element: AXUIElement) {
    guard lockState() == "unlocked", NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute) else {
        fail("Fixture terminal is not ready for focus")
    }
    var origin = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { fail("Fixture terminal has no AX frame") }
    let center = CGPoint(x: origin.x + dimensions.width / 2, y: origin.y + dimensions.height / 2)
    for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: center, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    Thread.sleep(forTimeInterval: 0.3)
}

func hasHan(_ value: String) -> Bool {
    value.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
}

if arguments[0] == "--inspect" {
    guard until({ byID(arguments[3]) != nil }, seconds: 12) else { fail("Missing fixture control \(arguments[3])") }
    if arguments.count == 5, let control = byID(arguments[3]),
       (attribute(control, kAXValueAttribute) as? NSNumber)?.intValue != Int(arguments[4]) {
        fail("Fixture control \(arguments[3]) has the wrong value")
    }
    print("PASS observed \(arguments[3])")
    exit(0)
}

guard arguments[0] == "--ime", lockState() == "unlocked", CGPreflightPostEventAccess() else {
    fail("IME drive requires an unlocked session that already allows posting events")
}
guard knownPinyin(inputSourceID()) else {
    print("SKIP system candidate: the active source changed before the fixture started")
    exit(3)
}
_ = running.activate()
_ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
if let window = (attribute(application, kAXWindowsAttribute) as? [AXUIElement])?.first {
    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
}
guard until({ NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && byID("host-search") != nil }, seconds: 12) else {
    fail("Fixture main window did not become active")
}
key(35, flags: [.maskCommand, .maskShift])
guard until({ byID("palette-search") != nil }) else { fail("Could not open the fixture command palette") }
key(45, hardware: true) // n
key(34, hardware: true) // i
let marked = byID("palette-search").map { string($0, kAXValueAttribute) } ?? ""
key(36, hardware: true)
guard let search = byID("palette-search") else { fail("First Return left the palette during composition") }
let committed = string(search, kAXValueAttribute)
let returnChoosesCandidate = hasHan(committed)
if returnChoosesCandidate {
    print("PASS desktop Pinyin Return committed Han text and left the palette open")
} else {
    guard !marked.isEmpty || !committed.isEmpty else { fail("The active input source did not receive Pinyin input") }
    print("System Pinyin Return produced \(committed.debugDescription) and kept the palette open")
    key(0, flags: .maskCommand)
    key(51)
    key(45, hardware: true)
    key(34, hardware: true)
    key(49, hardware: true)
    guard let field = byID("palette-search"), hasHan(string(field, kAXValueAttribute)) else {
        fail("The active input source did not commit a Han candidate with Space")
    }
    print("PASS desktop Pinyin Space committed Han text and left the palette open")
}

key(0, flags: .maskCommand)
key(0, text: "alpha connect")
guard until({ byID("palette-row-host-connect:alpha") != nil }) else { fail("Fixture host action missing") }
key(36)
guard until({ byID("terminal") != nil }, seconds: 14), let terminal = byID("terminal") else { fail("Fixture terminal did not open") }
click(terminal)
let marker = URL(fileURLWithPath: arguments[3])
let ready = marker.appendingPathExtension("ready")
key(0, text: "printf ready > '\(ready.path)'")
key(36)
guard until({ (try? String(contentsOf: ready, encoding: .utf8)) == "ready" }) else {
    fail("The fixture terminal did not execute its readiness marker")
}
key(45, hardware: true)
key(34, hardware: true)
key(35, flags: [.maskCommand, .maskShift], hardware: true)
guard byID("palette-search") == nil else { fail("App palette shortcut took terminal focus during composition") }
key(53, hardware: true)
key(8, flags: .maskControl) // Reset only the fixture shell input line.

func captureComposition(commitKey: CGKeyCode, output: URL) -> String {
    // Read from the PTY before the shell line editor can transform Unicode.
    key(0, text: "head -n 1 > '\(output.path).part' && mv '\(output.path).part' '\(output.path)'")
    key(36)
    guard until({ FileManager.default.fileExists(atPath: output.path + ".part") }) else {
        fail("The PTY reader did not start")
    }
    key(45, hardware: true)
    key(34, hardware: true)
    Thread.sleep(forTimeInterval: 0.5)
    key(commitKey, hardware: true)
    Thread.sleep(forTimeInterval: 0.4)
    guard !FileManager.default.fileExists(atPath: output.path) else { fail("The composition key submitted the PTY line") }
    key(36)
    guard until({ FileManager.default.fileExists(atPath: output.path) }),
          let line = try? String(contentsOf: output, encoding: .utf8), line.last == "\n" else {
        fail("The composition key sent a shell newline, or the next Return failed to run the fixture command")
    }
    let result = String(line.dropLast())
    return result
}

if returnChoosesCandidate {
    guard hasHan(captureComposition(commitKey: 36, output: marker)) else { fail("Terminal Return did not commit a Han candidate") }
} else {
    let raw = marker.appendingPathExtension("return")
    guard captureComposition(commitKey: 36, output: raw) == committed else { fail("Terminal Return did not commit the same input as the desktop editor") }
    guard hasHan(captureComposition(commitKey: 49, output: marker)) else { fail("Terminal Space did not commit a Han candidate") }
}
print("PASS terminal Pinyin retained focus and only the next Return submitted the PTY line")
