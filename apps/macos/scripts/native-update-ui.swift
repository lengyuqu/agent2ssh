import AppKit
import ApplicationServices
import CoreGraphics

let args = CommandLine.arguments
guard args.count >= 4, let pid = Int32(args[1]), AXIsProcessTrusted() else { exit(3) }
let launchDeadline = Date().addingTimeInterval(25)
var running: NSRunningApplication?
repeat {
    running = NSRunningApplication(processIdentifier: pid)
    if running?.isFinishedLaunching == true { break }
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
} while Date() < launchDeadline
guard let application = running, application.isFinishedLaunching else { exit(3) }
let app = AXUIElementCreateApplication(pid)

func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(item, key as CFString, &value)
    return value
}

func string(_ item: AXUIElement, _ key: String) -> String {
    attribute(item, key) as? String ?? ""
}

func walk(_ item: AXUIElement, depth: Int = 0, match: (AXUIElement) -> Bool) -> AXUIElement? {
    if match(item) { return item }
    guard depth < 40 else { return nil }
    let children = attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
    let windows = depth == 0 ? attribute(item, kAXWindowsAttribute) as? [AXUIElement] ?? [] : []
    for child in children + windows {
        if let result = walk(child, depth: depth + 1, match: match) { return result }
    }
    return nil
}

@MainActor func find(_ key: String, _ expected: String...) -> AXUIElement {
    let deadline = Date().addingTimeInterval(25)
    repeat {
        if let result = walk(app, match: { expected.contains(string($0, key)) }) { return result }
        Thread.sleep(forTimeInterval: 0.15)
    } while Date() < deadline
    _ = walk(app) {
        let id = string($0, kAXIdentifierAttribute)
        let title = string($0, kAXTitleAttribute)
        if id.hasPrefix("update-") || id.hasPrefix("settings-nav-") || string($0, kAXRoleAttribute) == kAXButtonRole {
            print(id, title, id.hasPrefix("update-") ? string($0, kAXValueAttribute) : "")
        }
        return false
    }
    print("Missing", key, expected)
    exit(1)
}

func press(_ item: AXUIElement, mayQuit: Bool = false) {
    let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
    // AppKit may terminate before replying. The outer fixture then verifies the
    // old PID exited and the replacement or restored bundle actually launched.
    guard result == .success || (mayQuit && result == .cannotComplete) else {
        print("AXPress failed", result.rawValue)
        exit(2)
    }
}

@MainActor func postKey(_ key: CGKeyCode, flags: CGEventFlags = []) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
        event?.flags = flags
        event?.postToPid(pid)
    }
}

_ = application.activate(options: [.activateAllWindows])
for command in args.dropFirst(3) {
    print("AX", pid, command)
    switch command {
    case "connect":
        press(find(kAXIdentifierAttribute, "host-more-poc"))
        press(find(kAXTitleAttribute, "打开终端", "Open Terminal"))
        _ = find(kAXIdentifierAttribute, "terminal-host")
    case "quit-session", "veto":
        // A live fixture terminal now has a recoverable layout. The dialog
        // offers Keep/Discard instead of the legacy Close and Quit button.
        let close = find(kAXTitleAttribute, "关闭并退出", "Close and Quit",
                         "放弃草稿和布局并退出", "Discard Drafts and Layout and Quit")
        if command == "quit-session" {
            press(close, mayQuit: true)
        } else {
            postKey(36) // The existing close protection sets Return to Cancel.
        }
    case "about":
        postKey(43, flags: .maskCommand)
        var row = find(kAXIdentifierAttribute, "settings-nav-about")
        for _ in 0..<6 {
            if string(row, kAXRoleAttribute) == kAXRowRole { break }
            guard let parent = attribute(row, kAXParentAttribute) else { break }
            row = parent as! AXUIElement
        }
        AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        _ = find(kAXIdentifierAttribute, "update-status")
    case "confirm", "decline":
        let labels = command == "confirm" ? ["Install and Restart", "安装并重启"] : ["Cancel", "取消"]
        let deadline = Date().addingTimeInterval(10)
        var button: AXUIElement?
        repeat {
            button = walk(app) { item in
                string(item, kAXRoleAttribute) == kAXButtonRole &&
                [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains {
                    labels.contains(string(item, $0))
                }
            }
            if button == nil { Thread.sleep(forTimeInterval: 0.1) }
        } while button == nil && Date() < deadline
        guard let button else {
            _ = walk(app) {
                let role = string($0, kAXRoleAttribute)
                if [kAXButtonRole, kAXSheetRole, kAXWindowRole].contains(role) {
                    print("AX alert probe", role, string($0, kAXTitleAttribute),
                          string($0, kAXDescriptionAttribute), string($0, kAXIdentifierAttribute))
                }
                return false
            }
            exit(4)
        }
        press(button, mayQuit: command == "confirm")
    case "build-info":
        for id in ["help-app-version", "help-source-revision",
                   "update-installed-version", "update-installed-revision"] {
            let item = find(kAXIdentifierAttribute, id)
            print("VALUE", id, attribute(item, kAXValueAttribute) ?? "" as CFString)
        }
    case "status", "version":
        let id = command == "version" ? "help-app-version" : "update-" + command
        let item = find(kAXIdentifierAttribute, id)
        print("VALUE", attribute(item, kAXValueAttribute) ?? "" as CFString)
    case "progress":
        let item = find(kAXIdentifierAttribute, "update-progress")
        let deadline = Date().addingTimeInterval(5)
        var fraction = 0.0
        repeat {
            fraction = (attribute(item, kAXValueAttribute) as? NSNumber)?.doubleValue ?? 0
            if fraction > 0 { break }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        print("VALUE", fraction)
        guard fraction > 0, fraction < 1 else { exit(6) }
    case "current", "network", "invalid", "cancelled", "available", "installed", "restored", "destination":
        let labels = [
            "current": ["已是最新版本", "You’re up to date"],
            "network": ["无法连接更新源", "Cannot reach the update source"],
            "invalid": ["更新签名或应用包验证失败", "Update signature or app verification failed"],
            "cancelled": ["已取消更新", "Update canceled"],
            "available": ["有可用更新", "Update available"],
            "installed": ["更新已安装", "Update installed"],
            "restored": ["安装失败，已重新启动原版本", "Installation failed. The previous version has restarted."],
            "destination": ["安装位置不可写", "The installation location is read-only"]
        ]
        let deadline = Date().addingTimeInterval(15)
        var actual = ""
        repeat {
            actual = string(find(kAXIdentifierAttribute, "update-status"), kAXValueAttribute)
            if labels[command]!.contains(where: { actual.contains($0) }) { break }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        print("VALUE", actual)
        guard labels[command]!.contains(where: { actual.contains($0) }) else { exit(5) }
    case "ready":
        _ = find(kAXIdentifierAttribute, "update-install")
    case "capture":
        guard CGPreflightScreenCaptureAccess(),
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
              let window = windows.first(where: { item in
                  let name = item[kCGWindowName as String] as? String ?? ""
                  return item[kCGWindowOwnerPID as String] as? Int32 == pid &&
                      item[kCGWindowLayer as String] as? Int == 0 &&
                      (name.contains("设置") || name.contains("Settings"))
              }), let number = window[kCGWindowNumber as String] as? Int else {
            print("Settings screenshot unavailable")
            continue
        }
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(number), args[2] + "/ready.png"]
        try capture.run()
        capture.waitUntilExit()
    default:
        press(find(kAXIdentifierAttribute, "update-" + command))
    }
    Thread.sleep(forTimeInterval: 0.35)
}
