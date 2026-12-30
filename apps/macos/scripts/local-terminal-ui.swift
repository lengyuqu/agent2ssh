// Compiled and launched by local-terminal-ui.py against its disposable GUI only.
import AppKit
import ApplicationServices

func fail(_ message: String) -> Never {
  fputs("\(message)\n", stderr)
  exit(1)
}

func lockState() -> String {
  guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
    return "unavailable"
  }
  if session["CGSSessionScreenIsLocked"] as? Bool == true { return "locked" }
  return session[kCGSessionOnConsoleKey as String] as? Bool == true ? "unlocked" : "unavailable"
}

let args = CommandLine.arguments
func checkApp(_ id: pid_t) -> NSRunningApplication? {
  for _ in 0..<120 {
    if let a = NSRunningApplication(processIdentifier: id), a.isFinishedLaunching,
      a.bundleIdentifier == "org.agent2ssh.native-fixture.l1"
    {
      return a
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
  }
  return nil
}

guard args.count == 5, let pid = Int32(args[1]), let running = checkApp(pid),
  running.executableURL?.resolvingSymlinksInPath().path
    == URL(fileURLWithPath: args[2]).resolvingSymlinksInPath().path,
  AXIsProcessTrusted(), CGPreflightPostEventAccess(), lockState() == "unlocked"
else {
  fail("Requires the isolated fixture, unlocked desktop and existing Accessibility access")
}
let application = AXUIElementCreateApplication(pid)

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
    return nil
  }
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

func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil) {
  guard lockState() == "unlocked",
    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
    let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
  else {
    fail("Fixture lost the unlocked foreground session")
  }
  down.flags = flags
  up.flags = flags
  if let text {
    var units = Array(text.utf16)
    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
  }
  down.postToPid(pid)
  Thread.sleep(forTimeInterval: 0.04)
  up.postToPid(pid)
  Thread.sleep(forTimeInterval: 0.18)
}

func checkPointer(_ point: CGPoint) {
  var hit: AXUIElement?
  var owner: pid_t = 0
  guard lockState() == "unlocked",
    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    AXUIElementCopyElementAtPosition(
      AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
    let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid
  else {
    fail("Pointer is outside the fixture")
  }
}

func click(_ element: AXUIElement) {
  guard lockState() == "unlocked",
    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    let position = attribute(element, kAXPositionAttribute),
    let size = attribute(element, kAXSizeAttribute)
  else {
    fail("Fixture terminal is not ready for focus")
  }
  var origin = CGPoint.zero
  var dimensions = CGSize.zero
  guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
    AXValueGetValue(size as! AXValue, .cgSize, &dimensions)
  else { fail("Fixture terminal has no AX frame") }
  let center = CGPoint(x: origin.x + dimensions.width / 2, y: origin.y + dimensions.height / 2)
  checkPointer(center)
  for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
    CGEvent(
      mouseEventSource: nil, mouseType: type, mouseCursorPosition: center, mouseButton: .left)?
      .post(tap: .cghidEventTap)
  }
  Thread.sleep(forTimeInterval: 0.3)
}

let base = URL(fileURLWithPath: args[3], isDirectory: true)
let mode = args[4]
func press(_ name: String) {
  guard until({ byID(name) != nil }), let button = byID(name),
    AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
  else { fail("Missing button: " + name) }
}
func submit(_ text: String) {
  key(0, text: text)
  key(36)
}
func verify(_ url: URL, _ expected: String) {
  guard
    until({
      (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(
        in: .whitespacesAndNewlines) == expected
    })
  else { fail("Missing output for " + url.lastPathComponent) }
}
func marker(_ name: String) {
  let f = base.appendingPathComponent(name)
  submit("printf yes > '\(f.path)'")
  verify(f, "yes")
  print("PASS marker", name)
}
_ = running.activate()
_ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
guard until({ NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }) else {
  fail("not in foreground")
}
func palette(_ text: String, _ row: String) {
  key(35, flags: [.maskCommand, .maskShift])
  guard until({ byID("palette-search") != nil }) else { fail("Missing palette") }
  key(0, flags: .maskCommand)
  key(0, text: text)
  guard until({ byID("palette-row-" + row) != nil }) else { fail("Missing palette item " + row) }
  key(36)
}
func text(_ id: String) -> String {
  guard let element = byID(id) else { return "" }
  return ["AXValue", "AXTitle", "AXDescription"].map { string(element, $0) }.joined(separator: " ")
}
func file(_ name: String) -> String {
  (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? ""
}
let environment = file("environment")
switch mode {
case "open":
  if environment.isEmpty {
    press("welcome-local-terminal")
  } else {
    palette("mac-dev", "local-environment:" + environment)
  }
  guard until({ byID("terminal") != nil }), let terminal = byID("terminal") else {
    fail("No terminal")
  }
  Thread.sleep(forTimeInterval: 0.5)
  click(terminal)
  submit("echo REPLAY_''START")
  if !environment.isEmpty {
    submit("echo \"$PREPARED\" > observed")
  }
  marker("started")
case "audit":
  palette("audit", "page:audit")
  let id = file("audit-id")
  guard until({ byID("audit-entry-" + id) != nil }), let list = byID("audit-list"),
    let rows = attribute(list, kAXRowsAttribute) as? [AXUIElement],
    let row = rows.first(where: { find(in: $0, id: "audit-entry-" + id) != nil })
  else { fail("No matching audit row") }
  guard
    AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [row] as CFArray)
      == .success
  else { fail("Select failed") }
  press("audit-insert-terminal")
  guard
    until({
      text("audit-insert-command").contains("echo local-audit")
        && text("audit-insert-target").contains("zsh")
        && (environment.isEmpty || text("audit-insert-target").contains(environment))
    })
  else { fail("Command or target not visible") }
  print("target", text("audit-insert-target"))
  press("audit-insert-cancel")
  guard file("receipt") == "local-audit\n" else { fail("cancel executed") }
  press("audit-insert-terminal")
  press("audit-insert-confirm")
  guard until({ byID("terminal") != nil }) else { fail("did not return") }
  Thread.sleep(forTimeInterval: 1)
  print("notice", text("action-notice"))
  guard file("receipt") == "local-audit\n" else { fail("premature execution") }
  key(36)
  guard until({ file("receipt") == "local-audit\nlocal-audit\n" }) else {
    fail("Return did not execute exactly once")
  }
  print("PASS audit cancellation and insert, Return exactly once")
case "files":
  guard let terminal = byID("terminal") else { fail("Cannot refocus terminal") }
  // Restoring a saved layout can already have opened the drawer.
  if byID("file-local-list") == nil { press("toggle-terminal-files") }
  guard until({ byID("file-local-entry-local-probe.txt") != nil }) else {
    fail("Missing launch directory listing")
  }
  click(terminal)
  submit("echo created > from-shell.txt")
  guard until({ byID("file-local-entry-from-shell.txt") != nil }) else {
    fail("Local file created in the shell did not appear")
  }
  submit(". '\(base.path)/report'")
  guard until({ text("file-local-directory-hint").contains("工作 目录") }) else {
    fail("Missing new OSC 7 directory hint")
  }
  // Arrival of the OSC report must not navigate the file browser by itself.
  guard byID("file-local-entry-located.txt") == nil else { fail("Unexpected auto-navigation") }
  press("file-local-terminal-directory")
  guard until({ byID("file-local-entry-located.txt") != nil }) else { fail("Directory not revealed") }
  press("close-files")
  print("PASS explicit navigation to the local OSC 7 directory, including Unicode and spaces")
case "finish":
  guard let terminal = byID("terminal") else { fail("terminal missing") }
  click(terminal)
  submit("echo REPLAY_''END")
  marker("finished")
  submit("exit")
case "play":
  palette("playback", "tool:recordings")
  press("recording-refresh")
  guard
    until({ text("recording-target").contains("zsh") && byID("recording-" + file("rid")) != nil })
  else { fail("Wrong recording or target") }
  press("recording-play")
  guard until({ byID("recording-replay-terminal") != nil }) else {
    fail("no replay terminal: " + text("recording-player-error-message"))
  }
  guard text("recording-player-title").contains("zsh") else { fail("Wrong playback title") }
  print(
    "initial", text("recording-time"), text("recording-play-pause"), text("recording-player-title"))
  press("recording-restart")
  guard until({ text("recording-replay-terminal").contains("REPLAY_START") }) else {
    fail("first frame missing")
  }
  press("recording-play-pause")
  let midpoint = text("recording-time")
  Thread.sleep(forTimeInterval: 1.1)
  guard midpoint == text("recording-time"),
    !text("recording-replay-terminal").contains("REPLAY_END")
  else { fail("pause ineffective") }
  press("recording-play-pause")
  guard
    until(
      {
        text("recording-replay-terminal").contains("REPLAY_END")
          && byID("recording-finished") != nil
      }, seconds: 22)
  else { fail("end frame missing " + text("recording-time")) }
  print("end", text("recording-time"))
  press("recording-restart")
  guard until({ !text("recording-replay-terminal").contains("REPLAY_END") }) else {
    fail("restart retained stale content")
  }
  press("recording-play-pause")
  guard let slider = byID("recording-progress") else { fail("slider not found") }
  guard let position = attribute(slider, "AXPosition"), let size = attribute(slider, "AXSize")
  else { fail("slider missing") }
  var pt = CGPoint.zero
  var extent = CGSize.zero
  guard AXValueGetValue(position as! AXValue, .cgPoint, &pt),
    AXValueGetValue(size as! AXValue, .cgSize, &extent), extent.width > 50
  else { fail("slider frame invalid") }
  let source = CGEventSource(stateID: .hidSystemState)
  let start = CGPoint(x: pt.x + 9, y: pt.y + extent.height / 2)
  checkPointer(start)
  CGEvent(
    mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left
  )?.post(tap: .cghidEventTap)
  Thread.sleep(forTimeInterval: 0.1)
  for i in 0...15 {
    let pos = CGPoint(
      x: pt.x + 8 + (extent.width - 16) * CGFloat(min(14, i)) / 14, y: pt.y + extent.height / 2)
    let event: CGEventType = i == 0 ? .leftMouseDown : (i == 15 ? .leftMouseUp : .leftMouseDragged)
    checkPointer(pos)
    CGEvent(
      mouseEventSource: source, mouseType: event, mouseCursorPosition: pos, mouseButton: .left)?
      .post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.04)
  }
  Thread.sleep(forTimeInterval: 0.5)
  print("seek position", text("recording-time"))
  guard until({ text("recording-replay-terminal").contains("REPLAY_END") }, seconds: 1) else {
    fail("Seek failed")
  }
  print("PASS actual replay start pause resume end restart seek")
default: fail("invalid mode")
}
