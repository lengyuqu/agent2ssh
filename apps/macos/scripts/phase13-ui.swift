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
    tap("palette-row-" + id)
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
        if remote { tap("remote-workflow-tunnels") } else { key(26, [.maskCommand, .maskControl]) }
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
let remote = phase.hasPrefix("remote-") || ["state", "palette", "snippet", "mcp-files"].contains(phase)
if remote { usePeer() }

switch phase {
case "tunnels", "remote-tunnels", "tunnels-locate", "remote-tunnels-locate":
    tunnelCases(remote, locate: phase.hasSuffix("-locate"))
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
case "key", "remote-key":
    if remote {
        tap("remote-workflow-management")
        tap("remote-management-keys")
    } else { chooseSetting("keys") }
    _ = wait("key-details-fixture-key")
default:
    fail("Unknown case")
}
print("PASS", phase)
