func exerciseYAML() {
    tap("host-row-poc-b")
    tap("host-more-poc-b")
    labeled("运行剧本…")
    tap("playbooks-new")
    labeled("YAML", in: wait("playbook-editor-mode"))
    let invalid = "name: phase12\nsteps: [*missing]"
    for rejected in [invalid, "name: phase12\nsteps: &recursive [*recursive]"] {
        setText("playbook-yaml", rejected)
        tap("playbook-yaml-apply")
        _ = wait("playbook-yaml-error")
        text("playbook-yaml", is: rejected)
    }
    let yaml = "name: phase12\n# keep this comment\nx_phase: &stamp preserved\ndescription: *stamp\nx_map: &meta {number: 12, retained: true}\nx_copy: {<<: *meta, number: 13}\nx_commands: &list [&cmd echo ALIAS >> events, *cmd]\nsteps: *list"
    setText("playbook-yaml", yaml)
    tap("playbook-yaml-apply")
    _ = wait("playbook-step-1")
    labeled("YAML", in: wait("playbook-editor-mode"))
    text("playbook-yaml", is: yaml)
    tap("playbook-save")
    _ = wait("playbook-row-phase12")
    text("playbook-yaml", is: yaml)
    tap("playbook-dry-run")
    _ = wait("playbook-dry-run-step-1")
    tap("playbook-run")
    _ = wait("playbook-run-confirm")
    let root = bundle.deletingLastPathComponent()
    for name in ["local", "beta", "peer", "remote-beta"] {
        guard !FileManager.default.fileExists(atPath: root.appending(path: name + "/files/events").path)
        else { fail("An unconfirmed playbook already ran") }
    }
    tap("playbook-run-confirm")
    _ = wait("playbook-run-outcome")
    print("PASS alias expansion, source retention, invalid alias refusal, save and preview")
}

setbuf(stdout, nil)
AXUIElementSetMessagingTimeout(app, 1.5)
_ = wait("host-row-poc")
settleUI(0.7)
switch phase {
case "files":
    tap("host-row-poc-b")
    tap("open-independent-files")
    fileTarget("poc-b", "beta")
    bringMainForward()
    tap("host-more-poc")
    labeled("打开文件管理")
    fileTarget("poc", "local")
    bringMainForward()
    tap("host-row-poc-b")
    tap("open-independent-files")
    fileTarget("poc", "local")
    bringMainForward()
    tap("selected-host-open-files-poc-b")
    fileTarget("poc-b", "beta")
case "peer-files":
    usePeer()
    tap("remote-host-open-files-poc-b")
    fileTarget("poc-b", "remote-beta")
case "yaml":
    exerciseYAML()
case "ping", "peer-ping":
    if phase == "peer-ping" {
        usePeer()
        tap("remote-workflow-execution")
    } else {
        setText("host-search", "poc-manual")
        key(14, [.maskCommand, .maskShift])
    }
    labeled("连通性", in: wait("exec-mode"))
    tap("exec-ping-all")
    _ = wait("exec-ping-latency-poc-b")
    tap("m12-ping-locate-poc-b")
    if phase == "ping" { _ = wait("selected-host-open-files-poc-b") }
    else { _ = wait("remote-workflow-host-poc-b") }
    ensureAbsent("terminal")
    let fixture = bundle.deletingLastPathComponent()
    for name in ["local", "beta", "peer", "remote-beta"] {
        if FileManager.default.fileExists(atPath: fixture.appending(path: name + "/files/shell-opened").path) {
            fail("Locate unexpectedly started a shell")
        }
    }
    print("PASS locate did not launch any PTY")
    tap("m12-ping-terminal-poc-b")
    let terminal = wait("terminal")
    let expected = phase == "ping" ? "PTY-beta" : "PTY-remote-beta"
    _ = until("SSH Shell " + expected, timeout: 16) { readText(terminal).contains(expected) ? true : nil }
case "peer-nav":
    usePeer()
    tap("remote-host-open-files-poc-b")
    fileTarget("poc-b", "remote-beta")
    key(13, .maskCommand)
    gone("independent-files")
    key(22, [.maskCommand, .maskControl])
    fileTarget("poc-b", "remote-beta")
case "navigation":
    tap("host-row-poc-b")
    for (code, expected) in [(18, "approval-count"), (19, "overview"), (20, "welcome-connect"),
                             (21, "execution-window"), (23, "host-search"), (22, "independent-files"),
                             (26, "tunnel-new"), (28, "audit-columns-menu"), (25, "activity-filter-toggle")] {
        key(CGKeyCode(code), [.maskCommand, .maskControl])
        _ = wait(expected)
        print("PASS navigation", expected)
        if expected == "execution-window" || expected == "independent-files" {
            key(13, .maskCommand)
            gone(expected)
        }
    }
    tap("page-audit")
    _ = wait("audit-columns-menu")
    tap("related-navigation")
    tap("related-navigation-hosts")
    _ = wait("host-search")
    tap("host-row-poc-b")
    tap("related-navigation")
    tap("related-navigation-files-sessions")
    fileTarget("poc-b", "beta")
case "sort", "peer-sort":
    let remote = phase == "peer-sort"
    if remote { usePeer() }
    let prefix = remote ? "remote-workflow-host-" : "host-row-"
    let menu = remote ? "remote-workflow-host-sort-menu" : "host-sort-menu"
    func rows(_ expected: [String]) {
        _ = until("host order " + expected.joined(separator: ", ")) {
            var result: [String] = []
            _ = find { node in
                if let id = attribute(node, kAXIdentifierAttribute) as? String,
                   id.hasPrefix(prefix + "poc") {
                    let name = String(id.dropFirst(prefix.count))
                    if !result.contains(name) { result.append(name) }
                }
                return false
            }
            return result == expected ? true : nil
        }
    }
    let aliases = ["poc", "poc-b", "poc-manual"]
    rows(aliases)
    if !remote { tap("host-row-poc-b") }
    tap(menu)
    labeled("别名降序")
    rows(aliases.reversed())
    if !remote { _ = wait("selected-host-open-files-poc-b") }
    let field = remote ? "remote-workflow-host-search" : "host-search"
    click(wait(field))
    settleUI()
    key(0, .maskCommand)
    key(0, text: "poc-b")
    text(field, is: "poc-b")
    rows(["poc-b"])
    key(0, .maskCommand)
    key(51)
    rows(aliases.reversed())
    tap(menu)
    labeled("默认顺序")
    rows(aliases)
    if !remote {
        tap("host-row-poc-b")
        tap("retain")
        tap(menu)
        labeled("连接状态降序")
        rows(["poc-b", "poc", "poc-manual"])
        text("selected-host", is: "poc-b")
        tap("retain")
        rows(aliases)
        tap(menu)
        labeled("默认顺序")
        print("PASS live connection-status ordering and selected host identity")
    }
case "probe", "topology", "topology-proxy", "topology-tunnel":
    key(35, [.maskCommand, .maskShift])
    setText("palette-search", "topology")
    tap("palette-row-tool:topology")
    _ = wait("topology-list-daemon")
    switch phase {
    case "topology":
        tap("topology-list-daemon")
        tap("topology-open-activity")
        _ = wait("activity-section")
    case "topology-proxy":
        tap("topology-list-proxy:fixture-proxy")
        tap("topology-open-proxy-management")
        _ = wait("topology-proxy-reveal")
    case "topology-tunnel":
        tap("topology-list-endpoint:127.0.0.1:8222")
        tap("topology-open-endpoint-tunnels")
        _ = wait("topology-tunnel-reveal")
    default:
        break
    }
default:
    fail("Unexpected phase")
}
print("PASS", phase)
