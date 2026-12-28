func chooseSetting(_ name: String) {
    key(43, .maskCommand)
    var row = wait("settings-nav-" + name)
    for _ in 0..<6 {
        if attribute(row, kAXRoleAttribute) as? String == kAXRowRole { break }
        guard let parent = attribute(row, kAXParentAttribute) else { fail("Settings row missing") }
        row = parent as! AXUIElement
    }
    guard AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else {
        fail("Cannot select settings row")
    }
    settleUI()
}

func palette(_ query: String, _ id: String) {
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", query)
    _ = wait("palette-row-" + id)
    settleUI(0.45)
    print("Choose palette row", id)
    let target = wait("palette-row-" + id)
    if id.hasPrefix("mcp:") {
        key(36)
    } else {
        click(target)
    }
    gone("palette-search")
}

func checkedHost(_ alias: String, remote: Bool) {
    if remote {
        _ = wait("remote-workflow-host-" + alias)
        tap("remote-workflow-execution")
        _ = wait("remote-workflow-execution-source")
        text("exec-single-target", is: alias)
        key(13, .maskCommand)
        gone("execution-window")
    } else {
        text("selected-host", is: alias)
    }
    ensureAbsent("terminal")
    print("PASS reached", remote ? "registered" : "local", alias, "without a terminal")
}

func stateOrder(_ expected: String) {
    _ = until("first row " + expected) {
        find { item in
            guard let name = attribute(item, kAXIdentifierAttribute) as? String else { return false }
            return name.hasPrefix("remote-workflow-host-poc")
        }.flatMap { item in
            attribute(item, kAXIdentifierAttribute) as? String == "remote-workflow-host-" + expected ? true : nil
        }
    }
}

func tunnelCases(_ remote: Bool, locate: Bool) {
    func open() {
        if remote { tap("remote-workflow-activity-menu"); tap("remote-workflow-tunnels") } else { key(26, [.maskCommand, .maskControl]) }
        _ = wait("tunnel-list")
    }
    open()
    text("tunnel-filter-count", is: "显示 3 条规则")
    tap("tunnel-host-filter")
    labeled("poc-b")
    text("tunnel-filter-count", is: "显示 2 条规则")
    let fixture = bundle.deletingLastPathComponent()
    struct Rule: Decodable { let id: UUID; let host: String }
    guard let data = try? Data(contentsOf: fixture.appending(path: "rules.json")),
          let rules = try? JSONDecoder().decode([Rule].self, from: data), rules.count == 3,
          let first = rules.first(where: { $0.host == "poc-b" }) else { fail("Missing tunnel rules") }
    for rule in rules {
        let row = "tunnel-row-" + rule.id.uuidString
        if rule.host == "poc-b" { _ = wait(row) } else { gone(row) }
    }
    if phase.hasSuffix("-batch") {
        tap("tunnel-batch")
        labeled("全选可见规则")
        settleUI(0.65)
        tap("tunnel-batch")
        labeled("停止所选")
        print("Confirm visible batch")
        settleUI(0.6)
        labeled("停止所选")
        _ = until("two listeners stopped") { byID("tunnel-running-count").map(readText)?.contains("0 个监听中") == true ? true : nil }
    }
    if locate {
        tap("tunnel-locate-host-" + first.id.uuidString)
        checkedHost("poc-b", remote: remote)
        open()
        text("tunnel-filter-count", is: "显示 2 条规则")
    }
    tap("tunnel-host-filter")
    labeled("全部主机")
    text("tunnel-filter-count", is: "显示 3 条规则")
}

setbuf(stdout, nil)
AXUIElementSetMessagingTimeout(app, 1.5)
_ = wait("host-row-poc")
settleUI(0.6)
let remote = phase.hasPrefix("remote-") || ["state", "offline", "tabs", "transition", "palette", "snippet", "mcp-files", "approval", "task", "mcp-exec"].contains(phase)
if remote { usePeer() }

switch phase {
case "tunnels-batch", "remote-tunnels-batch", "tunnels", "remote-tunnels", "tunnels-locate", "remote-tunnels-locate":
    tunnelCases(remote, locate: phase.hasSuffix("-locate"))
case "scope":
    tap("remote-workflow-picker")
    tap("remote-workflow-select-scoped")
    _ = wait("remote-workflow-host-poc")
    _ = wait("remote-workflow-host-status-summary")
    text("remote-workflow-host-status-poc", is: "状态未知")
    ensureAbsent("remote-workflow-host-poc-b")
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", "poc-b")
    ensureAbsent("palette-row-host-locate:poc-b")
    key(53)
    tap("remote-workflow-local")
    _ = wait("host-row-poc-b")
case "approval":
    let id = try String(contentsOf: bundle.deletingLastPathComponent().appending(path: "approval-id"), encoding: .utf8)
    palette(id, "approval:" + id)
    _ = wait("approval-card-" + id)
    ensureAbsent("approval-notification-confirm")
case "task":
    let id = try String(contentsOf: bundle.deletingLastPathComponent().appending(path: "task-id"), encoding: .utf8)
    palette(">ssh_task_status " + id, "mcp:ssh_task_status")
    _ = wait("shared-task-" + id)
    _ = wait("shared-task-output")
case "mcp-exec":
    palette(">ssh_exec poc-b", "mcp:ssh_exec")
    text("exec-single-target", is: "poc-b")
    _ = wait("remote-workflow-execution-source")
    setText("exec-command", "echo UNSENT >> events")
    bringMainForward()
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", "poc exec")
    let other = wait("palette-row-host-execution:poc")
    settleUI()
    click(other)
    _ = wait("palette-notice")
    key(53)
    key(53)
    gone("palette-search")
    text("exec-command", is: "echo UNSENT >> events")
    text("exec-single-target", is: "poc-b")
case "offline":
    let interrupted = bundle.deletingLastPathComponent().appending(path: "pause-http")
    text("remote-workflow-host-status-poc-b", is: "已保持连接")
    try Data().write(to: interrupted)
    _ = until("lost connection status", timeout: 24) {
        byID("remote-workflow-host-status-poc-b").map(readText) == "状态未知" ? true : nil
    }
    try FileManager.default.removeItem(at: interrupted)
    _ = until("original peer status resumed", timeout: 25) {
        byID("remote-workflow-host-status-poc-b").map(readText) == "已保持连接" ? true : nil
    }
    text("remote-workflow-host-status-poc", is: "未建立保持连接")
case "transition":
    text("remote-workflow-host-status-poc-b", is: "已保持连接")
    text("remote-workflow-host-status-poc", is: "未建立保持连接")
    try Data().write(to: bundle.deletingLastPathComponent().appending(path: "read-status"))
    text("remote-workflow-host-status-poc", is: "已保持连接")
    text("remote-workflow-host-status-poc-b", is: "未建立保持连接")
    print("PASS service refresh observed the real disconnect and connect")
case "tabs":
    func shell(_ label: String) {
        _ = until(label, timeout: 15) {
            byID("terminal").map(readText)?.contains(label) == true ? true : nil
        }
    }
    tap("remote-workflow-host-terminal-poc-b")
    shell("PTY-remote-beta")
    tap("remote-workflow-host-terminal-poc")
    shell("PTY-peer")
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", "terminal poc-b")
    let tab = until("existing tab") {
        find { item in
            (attribute(item, kAXIdentifierAttribute) as? String)?.hasPrefix("palette-row-tab:") == true
        }
    }
    press(tab)
    gone("palette-search")
    shell("PTY-remote-beta")
case "state":
    text("remote-workflow-host-status-poc-b", is: "已保持连接")
    text("remote-workflow-host-status-poc", is: "未建立保持连接")
    tap("remote-workflow-host-sort-menu")
    labeled("连接状态降序")
    stateOrder("poc-b")
    tap("remote-workflow-refresh-current")
    text("remote-workflow-host-status-poc-b", is: "已保持连接")
    tap("remote-workflow-host-sort-menu")
    labeled("连接状态升序")
    stateOrder("poc")
case "palette":
    palette("poc-b", "host-locate:poc-b")
    checkedHost("poc-b", remote: true)
    palette("poc-b exec", "host-execution:poc-b")
    text("exec-single-target", is: "poc-b")
    _ = wait("remote-workflow-execution-source")
    key(13, .maskCommand)
    gone("execution-window")
    palette("poc-b files", "host-files:poc-b")
    fileTarget("poc-b", "remote-beta")
case "mcp-files":
    palette(">ssh_sftp_ls poc-b", "mcp:ssh_sftp_ls")
    fileTarget("poc-b", "remote-beta")
case "snippet":
    palette("fetch-demo", "snippet:fetch-demo")
    _ = wait("snippet-run-sheet")
case "proxy", "remote-proxy":
    if remote {
        tap("remote-workflow-management")
        labeled("代理", in: wait("remote-management-section"))
    } else { chooseSetting("proxies") }
    _ = wait("proxy-edit-fixture-proxy")
    let group = "proxy-locate-host-fixture-proxy-"
    _ = wait("proxy-locate-host-different-item-poc")
    ensureAbsent(group + "item-poc")
    ensureAbsent(group + "item-z6")
    tap(group + "expand")
    _ = wait(group + "item-z6")
    tap(group + "expand")
    gone(group + "item-z6")
    tap(group + "item-poc-b")
    checkedHost("poc-b", remote: remote)
case "key", "remote-key":
    if remote {
        tap("remote-workflow-management")
        tap("remote-management-keys")
    } else { chooseSetting("keys") }
    _ = wait("key-details-fixture-key")
    ensureAbsent("key-locate-host-fixture-key-item-poc")
    tap("key-locate-host-fixture-key-item-poc-b")
    checkedHost("poc-b", remote: remote)
default:
    fail("Unknown case")
}
print("PASS", phase)
