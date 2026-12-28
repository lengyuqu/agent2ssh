func dragTab(_ source: AXUIElement, to destination: AXUIElement) {
    let start = fixtureCenter(source), end = fixtureCenter(destination)
    func post(_ type: CGEventType, _ point: CGPoint) {
        foreground()
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point,
                mouseButton: .left)?.post(tap: .cghidEventTap)
        settleUI(0.045)
    }
    post(.mouseMoved, start)
    post(.leftMouseDown, start)
    for i in 1...20 {
        let progress = CGFloat(i) / 20
        post(.leftMouseDragged, CGPoint(x: start.x + progress * (end.x - start.x),
                                        y: start.y + progress * (end.y - start.y)))
    }
    settleUI()
    post(.leftMouseUp, end)
    settleUI(0.5)
}

func shell(_ label: String) {
    _ = until(label, timeout: 15) {
        byID("terminal").map(readText)?.contains("PTY-" + label) == true ? true : nil
    }
}

func reorderTabs(peer: Bool) {
    func open(_ name: String) {
        if peer { tap("remote-workflow-host-" + name) }
        else { tap("host-row-" + name); tap("open-terminal") }
    }
    open("poc-b")
    shell(peer ? "remote-beta" : "beta")
    open("poc")
    shell(peer ? "peer" : "local")
    let first = "tab-poc-b-1", second = "tab-poc-1"
    guard fixtureCenter(wait(first)).x < fixtureCenter(wait(second)).x else { fail("Initial order") }
    dragTab(wait(second), to: wait(first))
    _ = until("moved tab") {
        fixtureCenter(wait(second)).x < fixtureCenter(wait(first)).x ? true : nil
    }
    shell(peer ? "peer" : "local")
    tap(first)
    shell(peer ? "remote-beta" : "beta")
}

func selectRows(_ ids: [String]) {
    let rows: [AXUIElement] = ids.map { id in
        var row = wait(id)
        for _ in 0..<8 {
            if attribute(row, kAXRoleAttribute) as? String == kAXRowRole { return row }
            guard let parent = attribute(row, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID()
            else { break }
            row = parent as! AXUIElement
        }
        fail("No file row for " + id)
    }
    guard let table = attribute(rows[0], kAXParentAttribute),
          AXUIElementSetAttributeValue(table as! AXUIElement, kAXSelectedRowsAttribute as CFString, rows as CFArray) == .success
    else { fail("Cannot select file rows") }
    settleUI()
}

func typeInto(_ id: String, _ value: String) {
    let field = wait(id)
    click(field)
    settleUI()
    guard attribute(field, kAXFocusedAttribute) as? Bool == true else { fail("Cannot focus " + id) }
    key(0, [.maskCommand])
    key(0, text: value)
    text(id, is: value)
}

func files() {
    let base = bundle.deletingLastPathComponent()
    let upload = phase == "peer-upload"
    tap("remote-workflow-host-terminal-poc-b")
    shell("remote-beta")
    if byID("file-local-path") == nil { tap("toggle-terminal-files") }
    guard let physical = realpath(base.path, nil) else { fail("Fixture root") }
    defer { free(physical) }
    let path = String(cString: physical)
    let paths = ["local": path + "/local/home/exchange", "remote": path + "/remote-beta/files/exchange"]
    for side in ["local", "remote"] {
        typeInto("file-" + side + "-path", paths[side]!)
        tap("file-" + side + "-go")
    }
    let names = ["first.bin", "second.bin"]
    let source = upload ? "local" : "remote"
    let ids = names.map { "file-" + source + "-entry-" + $0 }
    selectRows(ids)
    tap("file-shared-operations")
    if phase == "peer-batch" {
        tap("file-selected-remote-batch")
        for (index, name) in names.enumerated() {
            text("sftp-ordered-batch-path-" + String(index), is: paths["remote"]! + "/" + name)
        }
        _ = wait("sftp-ordered-batch-preview")
        ensureAbsent("sftp-ordered-batch-confirm")
        return
    }
    tap("file-parallel-toggle")
    settleUI(0.7)
    if byID("file-background-upload") == nil { tap("file-shared-operations") }
    tap(upload ? "file-background-upload" : "file-background-download")
    _ = wait("file-background-queue")
    _ = wait("file-directory-preview")
    checkpoint("preview")
    tap("file-directory-confirm")
    checkpoint("copied")
    ensureAbsent("file-background-error")
}

func webdav() {
    func begin() {
        key(35, [.maskCommand, .maskShift])
        setText("palette-search", "Sync now")
        let item = wait("palette-row-tool:webdav-sync")
        settleUI(0.4)
        click(item)
        gone("palette-search")
        _ = wait("remote-service-settings-content-webdav")
        settleUI(0.6)
    }
    begin()
    if phase == "peer-dav" {
        labeled("取消")
        checkpoint("cancelled")
        bringMainForward()
        begin()
    } else {
        checkpoint("target-change")
    }
    labeled("上传备份")
    _ = wait(phase == "peer-dav" ? "webdav-notice" : "webdav-error")
}

setbuf(stdout, nil)
AXUIElementSetMessagingTimeout(app, 1.5)
_ = wait("host-row-poc")
settleUI(0.65)
if phase != "tab-order" && phase != "peer-scope" { usePeer() }
switch phase {
case "tab-order", "peer-tab-order":
    reorderTabs(peer: phase.hasPrefix("peer-"))
case "mcp-usage":
    tool("ssh_session_usage")
    text("session-occupancy-count", is: "当前占用 1 个会话")
case "mcp-connect":
    tool("ssh_connect poc-b")
    _ = wait("remote-mcp-connection-form")
    _ = wait("remote-mcp-connection-action")
case "mcp-remove":
    tool("ssh_remove_host poc-b")
    _ = wait("remote-mcp-host-remove")
    ensureAbsent("remote-mcp-host-remove-confirm")
case "mcp-import":
    tool("ssh_import_config")
    _ = wait("remote-management-import-path")
    tap("remote-management-import-cancel")
    gone("remote-management-import-path")
case "mcp-batch":
    tool("ssh_exec_multi poc-b")
    text("remote-workflow-execution-source", is: "远程服务 · qa-peer")
    _ = wait("exec-batch-target-count")
    _ = wait("exec-batch-run")
case "mcp-write":
    tool("ssh_sftp_write poc-b /fixtures/文件 A.txt")
    text("binary-file-path", is: "/fixtures/文件 A.txt")
    _ = wait("binary-file-write-mode")
    ensureAbsent("binary-file-confirm")
case "mcp-mkdir":
    tool("ssh_sftp_mkdir poc-b /fixtures/Directory A")
    text("sftp-ordered-batch-path-0", is: "/fixtures/Directory A")
    ensureAbsent("sftp-ordered-batch-confirm")
case "mcp-monitor":
    tool("ssh_metrics")
    _ = wait("remote-mcp-monitor-form")
    let expected = try String(contentsOf: bundle.deletingLastPathComponent().appending(path: "selected-pid"), encoding: .utf8)
    _ = wait("monitor-result-remote-qa-peer")
    _ = until("selected daemon PID") {
        find { node in attribute(node, kAXValueAttribute) as? String == expected }
    }
    ensureAbsent("monitor-result-local")
case "mcp-rules":
    tool("ssh_algo_prefs_get")
    _ = wait("remote-service-settings-content-algorithms")
case "mcp-audit":
    tool("ssh_audit_export")
    _ = wait("remote-mcp-audit-export-form")
case "peer-filters":
    let prefix = "remote-workflow-host-"
    typeInto(prefix + "search", "worker secondary")
    _ = wait(prefix + "poc-b")
    ensureAbsent(prefix + "poc")
    tap(prefix + "clear")
    _ = wait(prefix + "poc")
    tap(prefix + "filter-toggle")
    tap(prefix + "filter-env")
    tap(prefix + "filter-env-value-lab")
    _ = wait(prefix + "poc-b")
    ensureAbsent(prefix + "poc")
    tap(prefix + "clear")
    _ = wait(prefix + "poc")
    tap(prefix + "group-default")
    gone(prefix + "poc-b")
    tap(prefix + "group-default")
    _ = wait(prefix + "poc-b")
    ensureAbsent("terminal")
case "peer-upload", "peer-download", "peer-batch":
    files()
case "peer-dav", "peer-dav-changed":
    webdav()
case "peer-oneshot":
    tool("resident_session_exec")
    tap("remote-resident-one-shot")
    text("remote-workflow-execution-source", is: "远程服务 · qa-peer")
    text("exec-single-target", is: "登记服务（local）")
case "peer-topology", "peer-topology-tunnel", "peer-topology-proxy":
    tap("remote-workflow-activity-menu"); tap("remote-workflow-topology")
    _ = wait("topology-list-daemon")
    if phase == "peer-topology" {
        tap("topology-list-host:poc-b")
        tap("topology-prefill-execution")
        text("remote-workflow-execution-source", is: "远程服务 · qa-peer")
        text("exec-single-target", is: "poc-b")
    } else if phase == "peer-topology-tunnel" {
        tap("topology-list-endpoint:127.0.0.1:8222")
        tap("topology-open-endpoint-tunnels")
        _ = wait("topology-tunnel-reveal")
    } else {
        tap("topology-list-proxy:fixture-proxy")
        tap("topology-open-proxy-management")
        _ = wait("remote-management-proxy-reveal")
    }
case "peer-overview":
    key(19, [.maskCommand, .maskControl])
    _ = wait("overview-value-hosts")
    tap("overview-refresh")
    _ = wait("remote-workflow-dashboard-page")
    text("overview-connection", is: "登记服务 qa-peer 在线")
case "peer-events":
    key(25, [.maskCommand, .maskControl])
    _ = wait("remote-activity-stream-online")
    checkpoint("listening")
    _ = wait("activity-gate_changed")
    tap("activity-filter-toggle")
    typeInto("activity-search", "broker-only")
    _ = wait("activity-no-match")
    typeInto("activity-search", "selected-only")
    _ = wait("activity-gate_changed")
case "peer-scope":
    tap("remote-workflow-picker")
    tap("remote-workflow-select-restricted")
    _ = wait("remote-workflow-host-poc")
    ensureAbsent("remote-workflow-host-poc-b")
    key(25, [.maskCommand, .maskControl])
    _ = wait("remote-activity-unavailable")
    ensureAbsent("activity-gate_changed")
default:
    fail("Unknown phase")
}
print("PASS", phase)
