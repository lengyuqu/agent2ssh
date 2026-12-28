func choose(_ query: String, id: String) {
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", query)
    let row = wait("palette-row-" + id)
    settleUI(0.5)
    click(row)
    gone("palette-search")
    settleUI()
}

func switchTo(_ section: String) {
    tap("remote-service-settings-section")
    labeled(section)
}

func saveFixtureHost() {
    choose("新增主机", id: "action:new-host")
    for (field, value) in [("editor-name", "new-profile"), ("editor-address", "192.0.2.30")] {
        click(wait(field))
        settleUI()
        key(0, [.maskCommand])
        key(0, text: value)
        text(field, is: value)
    }
    tap("editor-save")
    gone("editor-save")
    _ = wait("host-row-new-profile")
}

func automatic() {
    choose("Sync now", id: "tool:webdav-sync")
    tap("webdav-confirm-cancel")
    let option = "webdav-auto-backup"
    let toggle = wait(option)
    guard (attribute(toggle, kAXValueAttribute) as? NSNumber)?.boolValue == false else {
        fail("Automatic backup was not off by default")
    }
    tap(option)
    tap("webdav-confirm-cancel")
    checkpoint("declined")
    tap(option)
    tap("webdav-confirm")
    _ = until("enabled automatic backup") {
        (attribute(wait(option), kAXValueAttribute) as? NSNumber)?.boolValue == true ? true : nil
    }
    checkpoint("enabled")
    key(13, .maskCommand)
    bringMainForward()
    saveFixtureHost()
    checkpoint("saved")
    key(43, .maskCommand)
    _ = wait("config-sync-section")
    if byID("webdav-auto-status") == nil { labeled("WebDAV", in: wait("config-sync-section")) }
    if phase == "auto-lost" { _ = wait("webdav-auto-review") }
    let expected = phase == "auto-lost" ? "已暂停" : phase == "auto-changed" ? "已变化" : "备份成功"
    _ = until("automatic backup status " + expected) {
        byID("webdav-auto-status").map(readText)?.contains(expected) == true ? true : nil
    }
}

func answerPrompts() {
    checkpoint("prompt-start")
    var seen = Set<String>()
    for _ in 0..<3 {
        let button = until("new synthetic challenge") {
            find { item in
                guard let name = attribute(item, kAXIdentifierAttribute) as? String,
                      name.hasPrefix("prompt-answer-"), !seen.contains(name) else { return false }
                return true
            }
        }
        guard let name = attribute(button, kAXIdentifierAttribute) as? String else { fail("Missing prompt identifier") }
        seen.insert(name)
        press(button)
        let field = wait("secret-primary")
        click(field)
        settleUI()
        guard attribute(field, kAXFocusedAttribute) as? Bool == true else { fail("No focus in fixture prompt") }
        key(0, text: "fixture16")
        tap("secret-submit")
        gone("secret-primary")
    }
    checkpoint("prompt-finished")
    _ = wait("prompts-empty")
}

func credentials() {
    tap("remote-workflow-activity-menu"); tap("remote-workflow-dashboard")
    tap("overview-action-credentials")
    _ = wait("remote-credentials-target")
    _ = wait("credential-status")
    _ = wait("prompts-empty")
    ensureAbsent("credential-open")
    ensureAbsent("credential-change-password")
    if phase == "peer-prompt" { answerPrompts(); return }
    tap("remote-cache-host")
    labeled("poc-b")
    tap("cache-remember")
    let entry = wait("secret-primary")
    click(entry)
    settleUI()
    guard attribute(entry, kAXFocusedAttribute) as? Bool == true else { fail("Secure field not focused") }
    key(0, text: "m16-fixture-value")
    tap("secret-submit")
    gone("secret-primary")
    _ = until("cache saved") { byID("cache-message").map(readText)?.contains("已记忆") == true ? true : nil }
    tap("cache-forget")
    _ = until("cache forgotten") { byID("cache-message").map(readText)?.contains("已清除") == true ? true : nil }
}

func openTerminal() {
    choose("poc-b", id: "host-terminal:poc-b")
    _ = until("registered SSH marker", timeout: 15) {
        byID("terminal").map(readText)?.contains("PTY-remote-beta") == true ? true : nil
    }
}

setbuf(stdout, nil)
AXUIElementSetMessagingTimeout(app, 1.5)
_ = wait("host-row-poc")
settleUI(0.65)
if phase.hasPrefix("peer-") && phase != "peer-limited" { usePeer() }
switch phase {
case "auto-change", "auto-lost", "auto-changed":
    automatic()
case "peer-team", "peer-import", "peer-preview":
    let name = phase == "peer-team" ? "ssh_config_export" : phase == "peer-import" ? "ssh_config_import" : "ssh_config_import_preview"
    tool(name)
    _ = wait("remote-service-settings-content-team")
    _ = wait("config-export")
    _ = wait("config-import-choose")
    if phase == "peer-import" {
        let path = bundle.deletingLastPathComponent().appending(path: "m16-team.json").path
        guard FileManager.default.fileExists(atPath: path) else { fail("Missing synthetic import") }
        // The fixture app runs NSOpenPanel in a nested modal loop.
        click(wait("config-import-choose"))
        let open = until("fixture open panel") {
            find { node in
                attribute(node, kAXRoleAttribute) as? String == kAXButtonRole &&
                    ["Open", "打开"].contains(attribute(node, kAXTitleAttribute) as? String ?? "")
            }
        }
        // The file picker runs in a separate system process. Let the front
        // window handle Go to Folder, then verify the path before accepting.
        func pickerKey(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
            foreground()
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
                event?.flags = flags
                event?.post(tap: .cghidEventTap)
            }
            settleUI(0.35)
        }
        pickerKey(5, [.maskCommand, .maskShift])
        let field = until("file picker location") {
            find { node in
                let role = attribute(node, kAXRoleAttribute) as? String
                return (role == kAXTextFieldRole || role == kAXComboBoxRole)
                    && attribute(node, kAXFocusedAttribute) as? Bool == true
            }
        }
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, path as CFString) == .success,
              readText(field) == path else { fail("Fixture path not accepted") }
        settleUI(0.6)
        pickerKey(36)
        settleUI(0.7)
        if byID("remote-team-import-target") == nil {
            guard attribute(open, kAXEnabledAttribute) as? Bool == true else { fail("Open panel did not select the fixture") }
            press(open)
        }
        _ = wait("remote-team-import-target")
        _ = wait("config-import-add")
        checkpoint("preview")
        tap("config-import-confirm")
        _ = wait("config-import-result")
    }
case "peer-template":
    tool("ssh_config_export")
    switchTo("配置模板")
    tap("config-template-apply-development")
    tap("config-sync-confirm-cancel")
    checkpoint("cancelled")
    tap("config-template-apply-development")
    tap("config-sync-confirm")
    _ = wait("config-template-last-apply")
case "peer-ssh", "peer-diff":
    tool(phase == "peer-ssh" ? "ssh_sync_export" : "ssh_sync_diff")
    _ = wait("ssh-sync-summary")
    if phase == "peer-ssh" {
        tap("ssh-sync-export")
        tap("config-sync-confirm-cancel")
        checkpoint("cancelled")
        tap("ssh-sync-export")
        tap("config-sync-confirm")
        _ = wait("ssh-sync-last-export")
    }
case "peer-doctor":
    tool("ssh_doctor")
    _ = wait("registered-doctor-check-hosts_config")
    tap("registered-doctor-refresh")
    _ = wait("registered-doctor-version")
    ensureAbsent("registered-doctor-error")
case "peer-credentials", "peer-prompt":
    credentials()
case "peer-terminal":
    openTerminal()
    openTerminal()
case "peer-limited":
    tap("remote-workflow-picker")
    tap("remote-workflow-select-restricted")
    _ = wait("remote-workflow-host-poc")
    ensureAbsent("remote-workflow-host-poc-b")
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", ">ssh_sync_export")
    _ = wait("palette-row-mcp:ssh_sync_export")
    key(36)
    ensureAbsent("ssh-sync-export")
    ensureAbsent("remote-service-settings-content-sshSync")
case "trust":
    tap("host-more-poc")
    tap("host-forget-system-trust-poc")
    let port = try String(contentsOf: bundle.deletingLastPathComponent().appending(path: "port"), encoding: .utf8)
    text("trust-forget-host", is: "127.0.0.1")
    text("trust-forget-port", is: port)
    tap("trust-preview-forget")
    _ = wait("trust-forget-match")
    tap("trust-cancel-forget")
    gone("trust-confirm-forget")
default:
    fail("Unknown phase")
}
print("PASS", phase)
