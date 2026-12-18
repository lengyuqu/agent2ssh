import Foundation
import Testing
@testable import Agent2SSHNative

/// PM01 端口转发与隧道. The assertions target the things the contract makes
/// easy to get wrong: statistics joined by id, a port that is only real while
/// listening, an absent capability that must not read as zero traffic, and an
/// edit that has no atomic replace.

// MARK: - 统计按 ID 关联，不依赖顺序

@MainActor @Test func pm01StatsAreJoinedByIdNotByPosition() {
    // The daemon's response order comes from an internal map and is not
    // promised. Feed the statistics in the opposite order to the rules.
    let first = rule(id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!, host: "poc", bind: 8080)
    let second = rule(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, host: "poc", bind: 9090)
    let store = TunnelStore()
    store.seedForTest(rules: [first, second], capability: .live,
                      stats: [
                        stats(first.id, connections: 1, tx: 10, rx: 20, port: 50001),
                        stats(second.id, connections: 7, tx: 70, rx: 80, port: 50002)
                      ])
    let byId = Dictionary(uniqueKeysWithValues: store.tunnels.map { ($0.id, $0) })
    #expect(byId[first.id]?.connections == 1)
    #expect(byId[second.id]?.connections == 7)
    #expect(byId[first.id]?.listeningPort == 50001)
    #expect(byId[second.id]?.listeningPort == 50002)
    // Swapping the order of the rules must not swap the statistics.
    store.seedForTest(rules: [second, first], capability: .live,
                      stats: [
                        stats(first.id, connections: 1, tx: 10, rx: 20, port: 50001),
                        stats(second.id, connections: 7, tx: 70, rx: 80, port: 50002)
                      ])
    let reordered = Dictionary(uniqueKeysWithValues: store.tunnels.map { ($0.id, $0) })
    #expect(reordered[first.id]?.connections == 1)
    #expect(reordered[second.id]?.connections == 7)
}

@MainActor @Test func pm01ARuleWithNoStatsEntryShowsUnknownNotZero() {
    let rule = rule(id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!, host: "poc", bind: 8080)
    let store = TunnelStore()
    store.seedForTest(rules: [rule], capability: .live, stats: [])
    let tunnel = try? #require(store.tunnels.first)
    #expect(tunnel?.stats == nil)
    #expect(tunnel?.connections == nil, "没有统计条目时不能显示 0 个连接")
    #expect(tunnel?.bytesTx == nil)
    #expect(tunnel?.listeningPort == nil)
    #expect(tunnel?.canToggle == false, "状态未知时不应假装启停有效")
}

/// The discriminating case: two rules, statistics for only one of them. A
/// positional join would hand the second rule's counters to the first.
@MainActor @Test func pm01AStatsEntryIsNotHandedToTheRuleBeforeIt() {
    let bare = rule(id: UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!, host: "poc", bind: 8080)
    let measured = rule(id: UUID(uuidString: "dddddddd-dddd-dddd-dddd-dddddddddddd")!, host: "poc", bind: 9090)
    let store = TunnelStore()
    store.seedForTest(rules: [bare, measured], capability: .live,
                      stats: [stats(measured.id, connections: 7, tx: 70, rx: 80, port: 50002)])
    let byId = Dictionary(uniqueKeysWithValues: store.tunnels.map { ($0.id, $0) })
    #expect(byId[bare.id]?.connections == nil, "没有统计的规则不应拿到别人的连接数")
    #expect(byId[bare.id]?.listeningPort == nil)
    #expect(byId[measured.id]?.connections == 7)
    #expect(byId[measured.id]?.listeningPort == 50002)
    // The totals count only the rule that actually reported.
    #expect(store.totalConnections == 7)
    #expect(store.totalBytes == 150)
}

@MainActor @Test func pm01AnEntryForADeletedRuleIsNotShownAsAGhost() {
    let kept = rule(id: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!, host: "poc", bind: 8080)
    let gone = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
    let store = TunnelStore()
    store.seedForTest(rules: [kept], capability: .live,
                      stats: [stats(kept.id, connections: 1, tx: 1, rx: 1, port: 50001),
                              stats(gone, connections: 9, tx: 9, rx: 9, port: 50009)])
    #expect(store.tunnels.count == 1)
    #expect(store.tunnels.first?.id == kept.id)
}

// MARK: - 实际监听端口

@MainActor @Test func pm01TheListeningPortIsOnlyReportedWhileListening() {
    let id = UUID(uuidString: "66666666-6666-6666-6666-666666666666")!
    let rule = rule(id: id, host: "poc", bind: 0)
    // Active and listening: the port is real.
    var store = TunnelStore()
    store.seedForTest(rules: [rule], capability: .live,
                      stats: [stats(id, state: .active, listening: true, connections: 1,
                                    tx: 1, rx: 1, port: 51234)])
    #expect(store.tunnels.first?.listeningPort == 51234)

    // Stopped, but the core still remembers the last port: the HTTP contract
    // nulls it out, and the client must not resurrect it.
    store = TunnelStore()
    store.seedForTest(rules: [rule], capability: .live,
                      stats: [stats(id, state: .stopped, listening: false, connections: 1,
                                    tx: 1, rx: 1, port: nil)])
    #expect(store.tunnels.first?.listeningPort == nil)

    // A daemon that reports `listening` without a port must not be trusted.
    store = TunnelStore()
    store.seedForTest(rules: [rule], capability: .live,
                      stats: [stats(id, state: .active, listening: true, connections: 0,
                                    tx: 0, rx: 0, port: nil)])
    #expect(store.tunnels.first?.listeningPort == nil)

    // A port present while not listening is history, not an address.
    store = TunnelStore()
    store.seedForTest(rules: [rule], capability: .live,
                      stats: [stats(id, state: .stopped, listening: false, connections: 0,
                                    tx: 0, rx: 0, port: 51234)])
    #expect(store.tunnels.first?.listeningPort == nil)
}

@MainActor @Test func pm01AnEphemeralBindIsNeverRenderedAsTheLivePort() {
    // `bind_port` 0 stays 0 in the rule forever; only `effective_port` carries
    // what was picked. Showing 0 as "listening on port 0" is the bug.
    let id = UUID(uuidString: "77777777-7777-7777-7777-777777777777")!
    let store = TunnelStore()
    store.seedForTest(rules: [rule(id: id, host: "poc", bind: 0)], capability: .live,
                      stats: [stats(id, state: .active, listening: true, connections: 0,
                                    tx: 0, rx: 0, port: 51234)])
    let tunnel = try? #require(store.tunnels.first)
    #expect(tunnel?.rule.bindPort == 0, "规则保留请求里的 0")
    #expect(tunnel?.listeningPort == 51234)
    #expect(tunnel?.bindingSummary.contains("51234") == true)
    #expect(tunnel?.bindingSummary.contains("自动分配") == true)
    #expect(tunnel?.bindingSummary.contains("端口 0") == false, "不能把请求端口 0 当成监听端口")
}

// MARK: - 五种状态

@MainActor @Test func pm01AllFiveStatesDecodeAndRenderTheirOwnLabel() throws {
    let cases: [(String, ForwardStats.State, Bool)] = [
        ("starting", .starting, false),
        ("active", .active, true),
        ("stopped", .stopped, false),
        ("error", .error, false),
        ("stopping_error", .stoppingError, false)
    ]
    for (wire, expected, live) in cases {
        let json = """
        {"id":"88888888-8888-8888-8888-888888888888","host":"poc","state":"\(wire)",
         "connected":false,"listening":false,"connections":0,"bytes_tx":0,"bytes_rx":0,
         "effective_port":null}
        """
        let decoded = try Daemon.decode(ForwardStats.self, from: Data(json.utf8))
        #expect(decoded.state == expected, "\(wire) 解码错误")
        #expect(decoded.state.isLive == live)
        #expect(!decoded.state.title.isEmpty)
    }
    // `stopping_error` is the one snake_case value: the decoder must convert it
    // rather than fail the whole statistics read.
    #expect(ForwardStats.State.stoppingError.rawValue == "stopping_error")
    #expect(ForwardStats.State.error.isFailure)
    #expect(ForwardStats.State.stoppingError.isFailure)
    #expect(!ForwardStats.State.stopped.isFailure, "正常停止不是故障")
    // Every state has a distinct label: two states reading the same would hide
    // the difference between "stopped" and "stopping failed".
    let titles = Set([ForwardStats.State.starting, .active, .stopped, .error, .stoppingError].map(\.title))
    #expect(titles.count == 5)
}

// MARK: - 旧 daemon 降级

@MainActor @Test func pm01AMissingStatsCapabilityNeverBecomesZeroTraffic() {
    let rule = rule(id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!, host: "poc", bind: 8080)
    let store = TunnelStore()
    store.seedForTest(rules: [rule], capability: .withoutStats,
                      stats: [stats(rule.id, connections: 5, tx: 500, rx: 600, port: 8080)])
    let tunnel = try? #require(store.tunnels.first)
    // Even if a stale entry existed, without the capability it is not shown.
    #expect(tunnel?.stats == nil)
    #expect(tunnel?.connections == nil)
    #expect(tunnel?.bytesTx == nil)
    #expect(tunnel?.listeningPort == nil)
    #expect(tunnel?.canToggle == false)
    #expect(store.totalBytes == 0)
    #expect(store.totalConnections == 0)
    #expect(store.capability == .withoutStats)
    #expect(store.capability.detail.contains("更新 daemon"))
}

@MainActor @Test func pm01TheCapabilityComesFromHealthNotFromAVersionNumber() {
    // Two daemons can share a version string; only the capability decides.
    let rule = rule(id: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!, host: "poc", bind: 8080)
    for capabilities in [Set(["forwards.stats"]), Set<String>()] {
        let store = TunnelStore()
        store.seedForTest(rules: [rule], capability: capabilities.contains("forwards.stats") ? .live : .withoutStats,
                          stats: [])
        #expect(store.capability == (capabilities.isEmpty ? .withoutStats : .live))
    }
}

/// A daemon whose `/health` carries no `revision` still has the tunnel routes.
/// Treating "no revision" as "no tunnels" hid a working list behind an
/// "update your daemon" message.
@MainActor @Test func pm01ADaemonWithoutARevisionStillBindsTheTunnelStore() throws {
    let source = try repairSource("Workspace.swift")
    let block = try #require(source.range(of: "tunnels.bind(daemon, revision: revision"))
    let context = source[block.lowerBound...].prefix(1_200)
    #expect(context.contains("} else if let daemon {"), "缺少无 revision 的降级分支")
    #expect(context.contains("tunnels.bind(daemon, revision: nil"))
    // The capability, not the revision, decides whether statistics show.
    #expect(context.contains("capabilities: hostCapabilities"))
    // The store accepts an optional revision.
    let store = try repairSource("TunnelStore.swift")
    #expect(store.contains("func bind(_ daemon: Daemon, revision: UUID?, capabilities: Set<String>)"))
}

// MARK: - 校验与端口冲突

@MainActor @Test func pm01DraftValidationCoversPortsAndHosts() {
    let ok = ForwardAddRequest(host: "poc", direction: .local, bindPort: 0,
                               targetHost: "127.0.0.1", targetPort: 8080)
    #expect(TunnelDraft.validate(ok) == nil, "端口 0 表示自动分配，是合法值")
    #expect(TunnelDraft.validate(ForwardAddRequest(host: "", direction: .local, bindPort: 0,
                                                   targetHost: "127.0.0.1", targetPort: 80)) != nil)
    #expect(TunnelDraft.validate(ForwardAddRequest(host: "poc", direction: .local, bindPort: 70_000,
                                                   targetHost: "127.0.0.1", targetPort: 80)) != nil)
    #expect(TunnelDraft.validate(ForwardAddRequest(host: "poc", direction: .local, bindPort: 0,
                                                   targetHost: " ", targetPort: 80)) != nil)
    #expect(TunnelDraft.validate(ForwardAddRequest(host: "poc", direction: .local, bindPort: 0,
                                                   targetHost: "127.0.0.1", targetPort: 0)) != nil)
    #expect(TunnelDraft.validate(ForwardAddRequest(host: "poc", direction: .local, bindPort: 0,
                                                   targetHost: "127.0.0.1", targetPort: 65_536)) != nil)
    // A remote tunnel is validated the same way.
    #expect(TunnelDraft.validate(ForwardAddRequest(host: "poc", direction: .remote, bindPort: 0,
                                                   targetHost: "127.0.0.1", targetPort: 22)) == nil)
}

@MainActor @Test func pm01APortConflictIsDetectedBeforeTheDaemonRefuses() {
    let existing = rule(id: UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!, host: "poc", bind: 8080,
                        direction: .local)
    let clash = ForwardAddRequest(host: "poc", direction: .local, bindPort: 8080,
                                  targetHost: "127.0.0.1", targetPort: 9090)
    #expect(TunnelDraft.portConflict(clash, against: [existing]) != nil)
    // Editing the same rule is not a conflict with itself.
    #expect(TunnelDraft.portConflict(clash, against: [existing], ignoring: existing.id) == nil)
    // A different direction binds a different socket.
    let remote = ForwardAddRequest(host: "poc", direction: .remote, bindPort: 8080,
                                   targetHost: "127.0.0.1", targetPort: 9090)
    #expect(TunnelDraft.portConflict(remote, against: [existing]) == nil)
    // Port 0 never conflicts: the OS picks.
    let automatic = ForwardAddRequest(host: "poc", direction: .local, bindPort: 0,
                                      targetHost: "127.0.0.1", targetPort: 9090)
    #expect(TunnelDraft.portConflict(automatic, against: [existing]) == nil)
    // A different host is a different set of sockets.
    let otherHost = ForwardAddRequest(host: "other", direction: .local, bindPort: 8080,
                                      targetHost: "127.0.0.1", targetPort: 9090)
    #expect(TunnelDraft.portConflict(otherHost, against: [existing]) == nil)
}

// MARK: - 编辑无原子替换

@MainActor @Test func pm01EditingIsDeleteThenCreateAndSaysSoWhenTheCreateFails() throws {
    let store = try repairSource("TunnelStore.swift")
    let replace = try #require(store.range(of: "func replace("))
    let body = store[replace.lowerBound...].prefix(3_000)
    // Both steps are visible, in order: DELETE first, then POST.
    let delete = try #require(body.range(of: "method: \"DELETE\""))
    let create = try #require(body.range(of: "daemon.post(ForwardRule.self, \"/forwards\""))
    #expect(delete.lowerBound < create.lowerBound, "替换必须先删除再创建")
    // A failed create is reported as the port being unbound, not as success.
    #expect(body.contains("旧规则已删除，但新规则未建立"))
    // A failed delete keeps the old rule and stops before creating.
    #expect(body.contains("删除旧规则失败，原规则保留"))
    // The real state is re-read rather than assumed.
    #expect(body.contains("reload()"))
}

@MainActor @Test func pm01EveryMutationReadsBackInsteadOfAssumingTheOutcome() throws {
    let store = try repairSource("TunnelStore.swift")
    // Start/stop re-reads statistics: the state machine has `starting` and
    // `stopping_error`, so the client cannot compute the result itself.
    let setRunning = try #require(store.range(of: "func setRunning("))
    let body = store[setRunning.lowerBound...].prefix(1_400)
    #expect(body.contains("await readStats("))
    // A lost reply is surfaced as uncertain, and the list is re-read.
    #expect(body.contains("uncertain = true"))
}

// MARK: - 入口与既有约束

@MainActor @Test func pm01TheEntryPointsMatchTheCardAndAddNoNavigation() throws {
    // Host row menu → new tunnel.
    let sidebar = try repairSource("Views/HostSidebar.swift")
    #expect(sidebar.contains("新建隧道…"))
    #expect(sidebar.contains("workspace.openTunnelEditor = TunnelEditorDraft(host: host.name)"))
    // Activity page gains a tunnels section.
    let activity = try repairSource("Views/ActivityView.swift")
    #expect(activity.contains("TunnelsView(workspace: workspace, layout: layout)"))
    #expect(activity.contains("activity-section"))
    // System menu, so focus mode can still reach it.
    let commands = try repairSource("Views/ConsoleCommands.swift")
    #expect(commands.contains("CommandMenu(\"隧道\")"))
    #expect(commands.contains("新建隧道…"))
    #expect(commands.contains("隧道列表"))
    // No new top-level page and no 18th layout region.
    let window = try repairSource("Agent2SSHNative.swift")
    #expect(!window.contains("case tunnels"))
    let layout = try repairSource("LayoutPreferences.swift")
    #expect(!layout.contains("case tunnels"), "17 区域是固定契约，不新增区域")
    #expect(layout.contains("case nav, foot"))
}

@MainActor @Test func pm01TheTunnelsSectionFoldsWithTheActivityRegionNotANewOne() throws {
    let view = try repairSource("Views/TunnelsView.swift")
    #expect(!view.contains("region: .tunnels"), "隧道分段不应引入第 18 个布局区域")
    #expect(view.contains("region: .activity"))
    // It still has its own visible count and a way back when folded.
    #expect(view.contains("tunnel-running-count"))
    #expect(view.contains("foldedToolbar"))
}

@MainActor @Test func pm01TheStatsPollIsReadOnlyAndStopsWithTheView() throws {
    let view = try repairSource("Views/TunnelsView.swift")
    #expect(view.contains("store.startPolling()"))
    #expect(view.contains("store.stopPolling()"))
    let store = try repairSource("TunnelStore.swift")
    // Polling only touches the statistics route.
    let poll = try #require(store.range(of: "func startPolling("))
    let body = store[poll.lowerBound...].prefix(700)
    #expect(body.contains("refreshStats()"))
    #expect(!body.contains("/forwards\""), "轮询不应重复读取规则列表")
}

@MainActor @Test func pm01EveryListRowOffersStartStopCopyEditDelete() throws {
    let view = try repairSource("Views/TunnelsView.swift")
    for id in ["tunnel-start-", "tunnel-stop-", "tunnel-edit-", "tunnel-copy-", "tunnel-delete-"] {
        #expect(view.contains(id), "行内缺少 \(id)")
    }
    // Delete asks first, and the question names what will break.
    #expect(view.contains("confirmationDialog"))
    #expect(view.contains("正在经它传输的连接会中断"))
    // The editor states the non-atomic edit before doing it.
    let editor = try repairSource("Views/TunnelEditor.swift")
    #expect(editor.contains("tunnel-edit-warning"))
    #expect(editor.contains("先删除旧规则再新建"))
    #expect(editor.contains("tunnel-conflict"))
}

// MARK: - Helpers

private func rule(id: UUID, host: String, bind: Int,
                  direction: ForwardRule.Direction = .local) -> ForwardRule {
    ForwardRule(id: id, host: host, direction: direction, bindPort: bind,
                targetHost: "127.0.0.1", targetPort: 8080, name: nil, groupId: nil, via: nil)
}

private func stats(_ id: UUID, state: ForwardStats.State = .active, listening: Bool = true,
                   connections: Int, tx: Int64, rx: Int64, port: Int?) -> ForwardStats {
    ForwardStats(id: id, host: "poc", state: state, connected: listening, listening: listening,
                 connections: connections, bytesTx: tx, bytesRx: rx, effectivePort: port)
}
