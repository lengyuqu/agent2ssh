func checkpoint(_ name: String) {
    let root = bundle.deletingLastPathComponent()
    let path = root.appending(path: name)
    guard FileManager.default.createFile(atPath: path.path, contents: nil) else { fail("No fixture signal") }
    _ = until("verification: " + name, timeout: 16) {
        FileManager.default.fileExists(atPath: path.path + ".verified") ? true : nil
    }
}

func chooseTool(_ query: String, expecting id: String) {
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", query)
    _ = wait("palette-row-" + id)
    settleUI(0.4)
    print("Select", id)
    key(36)
    gone("palette-search")
}

func tool(_ query: String) {
    let name = String(query.prefix { !$0.isWhitespace })
    chooseTool(">" + query, expecting: "mcp:" + name)
}

func manageConnections() {
    let state = "remote-workflow-host-status-poc-b"
    let cancel = "remote-host-connection-cancel"
    let confirm = "remote-host-connection-confirm"
    text(state, is: "未建立保持连接")
    tap("remote-host-connection-connect-poc-b")
    text(state, is: "已保持连接")
    checkpoint("connected")
    tap("remote-host-connection-disconnect-poc-b")
    tap(cancel)
    gone(confirm)
    text(state, is: "已保持连接")
    checkpoint("cancelled")
    tap("remote-host-connection-reconnect-poc-b")
    tap(confirm)
    gone(confirm)
    _ = wait("remote-host-connection-disconnect-poc-b")
    settleUI(0.8)
    checkpoint("reconnected")
    tap("remote-host-connection-disconnect-poc-b")
    tap(confirm)
    text(state, is: "未建立保持连接")
    checkpoint("disconnected")
}

func keys() {
    tap("remote-workflow-management")
    tap("remote-management-keys")
    _ = wait("key-details-shared-key")
    let prefix = "key-locate-host-shared-key-item-"
    _ = wait(prefix + "poc-manual")
    _ = wait(prefix + "poc-b")
    ensureAbsent(prefix + "poc")
    guard attribute(wait("key-delete-shared-key"), kAXEnabledAttribute) as? Bool == false else {
        fail("Referenced key was deletable")
    }
    tap(prefix + "poc-b")
    gone("key-details-shared-key")
    tap("remote-workflow-execution")
    text("exec-single-target", is: "poc-b")
    _ = wait("remote-workflow-execution-source")
}

setbuf(stdout, nil)
AXUIElementSetMessagingTimeout(app, 1.5)
_ = wait("host-row-poc")
settleUI(0.65)
if !phase.hasPrefix("webdav") && phase != "scope" { usePeer() }
switch phase {
case "control":
    manageConnections()
case "scope":
    tap("remote-workflow-picker")
    tap("remote-workflow-select-restricted")
    _ = wait("remote-workflow-host-poc")
    ensureAbsent("remote-workflow-host-poc-b")
    text("remote-workflow-host-status-poc", is: "状态未知")
    if let button = byID("remote-host-connection-connect-poc"),
       attribute(button, kAXEnabledAttribute) as? Bool == true { fail("Scoped service allowed control") }
case "keys":
    keys()
case "ping-form":
    tool("ssh_ping poc-b")
    _ = wait("exec-ping-run")
    text("exec-ping-selected", is: "已选 1 台")
    ensureAbsent("exec-ping-results")
case "stat", "advanced":
    let toolID = phase == "stat" ? "ssh_sftp_stat" : "ssh_sftp_file"
    tool(toolID + " poc-b /fixtures/Read Me.txt")
    _ = wait("sftp-ordered-batch-operation-0")
    text("sftp-ordered-batch-path-0", is: "/fixtures/Read Me.txt")
    _ = wait("sftp-ordered-batch-preview")
case "read":
    tool("ssh_sftp_read poc-b /fixtures/Read Me.txt")
    text("binary-file-path", is: "/fixtures/Read Me.txt")
    _ = wait("binary-file-read")
case "batch":
    tool("ssh_sftp_batch poc-b")
    _ = wait("sftp-ordered-batch-preview")
case "playbook":
    tool("ssh_playbook_list")
    _ = wait("playbook-row-Review M14")
case "playbook-edit", "playbook-preview":
    tool((phase == "playbook-edit" ? "ssh_playbook_save" : "ssh_playbook_dry_run") + " Review M14")
    _ = wait("playbook-row-Review M14")
    _ = wait(phase == "playbook-edit" ? "playbook-save" : "playbook-dry-run")
    ensureAbsent("playbook-dry-run-step-0")
case "playbook-history":
    tool("ssh_playbook_status")
    _ = wait("remote-palette-playbook-runs")
case "task":
    tool("ssh_task_start poc-b")
    text("exec-single-target", is: "poc-b")
    _ = wait("exec-single-background")
case "playbook-run":
    tool("ssh_playbook_run Review M14")
    _ = wait("playbook-run")
    ensureAbsent("playbook-run-outcome")
    ensureAbsent("playbook-run-confirm")
case "sessions":
    tool("ssh_session_open poc-b")
    _ = wait("session-create-target")
    _ = wait("session-create-preview")
    ensureAbsent("session-create-confirm")
case "session-read", "resident-close":
    let id = try String(contentsOf: bundle.deletingLastPathComponent().appending(path: "session-id"), encoding: .utf8)
    if phase == "session-read" {
        tool("ssh_session_read " + id)
        _ = wait("session-row-" + id)
        _ = wait("session-read-once")
        ensureAbsent("session-read-output")
    } else {
        tool("resident_session_close " + id)
        _ = wait("resident-row-" + id)
        _ = wait("resident-close")
    }
    ensureAbsent("session-operation-confirm")
case "resident":
    tool("resident_session_open local")
    _ = wait("session-create-target")
    _ = wait("session-create-preview")
    ensureAbsent("session-create-confirm")
case "webdav", "webdav-changed":
    func begin() {
        key(35, [.maskCommand, .maskShift])
        setText("palette-search", "Sync now")
        let item = wait("palette-row-tool:webdav-sync")
        settleUI(0.5)
        click(item)
        gone("palette-search")
        settleUI(0.6)
    }
    begin()
    if phase == "webdav" {
        labeled("取消")
        checkpoint("cancelled")
        bringMainForward()
        begin()
    } else {
        checkpoint("target-change")
    }
    labeled("上传备份")
    _ = wait(phase == "webdav" ? "webdav-notice" : "webdav-error")
default:
    fail("Unknown phase")
}
ensureAbsent("terminal")
print("PASS", phase)
