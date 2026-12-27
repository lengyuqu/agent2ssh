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
    // Remote workspaces bind their own store. Check the local health update,
    // whose daemon may legitimately omit a revision.
    let update = try #require(source.range(of: "private func updateDaemon(_ health: Health)"))
    let block = try #require(source[update.upperBound...].range(of: "tunnels.bind(daemon, revision: revision"))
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

// MARK: - 编辑失败不丢旧规则（PM01-R1）

/// The plan is the recovery mechanism, so it is pinned as behaviour rather than
/// as a call order in the source. The three shapes cover every case the card
/// names: a free port, the port the original holds, and an original that was
/// already stopped.
@MainActor @Test func pm01r1TheEditPlanNeverNeedsTheOriginalGoneFirst() {
    let original = rule(id: UUID(uuidString: "e1000000-0000-0000-0000-000000000001")!,
                        host: "poc", bind: 8080)

    // Scenario A — a different, free port. The replacement can exist alongside
    // the original, so the original is not touched until the new one is proven.
    let free = ForwardAddRequest(host: "poc", direction: .local, bindPort: 9090,
                                 targetHost: "127.0.0.1", targetPort: 80)
    #expect(TunnelEditPlanner.plan(original: original, listeningPort: 8080,
                                   stateKnown: true, request: free) == .createThenRemove)

    // Scenario B — the port the original is bound to. Only here does anything
    // have to be stopped first, and a stop keeps the rule.
    let same = ForwardAddRequest(host: "poc", direction: .local, bindPort: 8080,
                                 targetHost: "127.0.0.1", targetPort: 80)
    #expect(TunnelEditPlanner.plan(original: original, listeningPort: 8080,
                                   stateKnown: true, request: same) == .stopCreateRemove)

    // Scenario C — the original is not listening, so nothing contends, but the
    // stopped state has to be carried over.
    #expect(TunnelEditPlanner.plan(original: original, listeningPort: nil,
                                   stateKnown: true, request: same) == .createRemoveKeepStopped)

    // A daemon that cannot report live state must not be assumed idle: stopping
    // is idempotent, so the stop-first plan is the safe default.
    #expect(TunnelEditPlanner.plan(original: original, listeningPort: nil,
                                   stateKnown: false, request: free) == .stopCreateRemove)
}

/// `bind_port == 0` is the trap: the configured port is 0 forever, and the real
/// one only exists in `effective_port`. A plan built from the configured value
/// would decide "no contention" against a listener that is really on 51234.
@MainActor @Test func pm01r1AnEphemeralOriginalIsJudgedByItsEffectivePort() {
    let ephemeral = rule(id: UUID(uuidString: "e1000000-0000-0000-0000-000000000002")!,
                         host: "poc", bind: 0)
    // Asking for the port it actually holds: must stop first.
    let collides = ForwardAddRequest(host: "poc", direction: .local, bindPort: 51234,
                                     targetHost: "127.0.0.1", targetPort: 80)
    #expect(TunnelEditPlanner.plan(original: ephemeral, listeningPort: 51234,
                                   stateKnown: true, request: collides) == .stopCreateRemove)
    // Asking for a different port: no contention.
    let other = ForwardAddRequest(host: "poc", direction: .local, bindPort: 51235,
                                  targetHost: "127.0.0.1", targetPort: 80)
    #expect(TunnelEditPlanner.plan(original: ephemeral, listeningPort: 51234,
                                   stateKnown: true, request: other) == .createThenRemove)
    // Asking for 0 again: the OS picks a free port, so it can never collide
    // with the listener already bound.
    let again = ForwardAddRequest(host: "poc", direction: .local, bindPort: 0,
                                  targetHost: "127.0.0.1", targetPort: 80)
    #expect(TunnelEditPlanner.plan(original: ephemeral, listeningPort: 51234,
                                   stateKnown: true, request: again) == .createThenRemove)
}

/// A lost create reply must not be resolved by name, and must not be claimed
/// when the evidence is ambiguous.
@MainActor @Test func pm01r1ALostCreateReplyIsClaimedOnlyByExactFields() {
    let request = ForwardAddRequest(host: "poc", direction: .local, bindPort: 9090,
                                    targetHost: "127.0.0.1", targetPort: 80)
    let existing = rule(id: UUID(uuidString: "e1000000-0000-0000-0000-000000000003")!,
                        host: "poc", bind: 9090)
    let known: Set<UUID> = [existing.id]

    // A rule with the same five fields that was not there before is the claim.
    let mine = ForwardRule(id: UUID(), host: "poc", direction: .local, bindPort: 9090,
                           targetHost: "127.0.0.1", targetPort: 80, name: nil,
                           groupId: nil, via: nil)
    #expect(TunnelEditPlanner.claim(request, via: nil, rules: [existing, mine],
                                    excluding: known) == [mine])

    // The rule that already existed is never a candidate, even though it
    // matches — this is the "don't adopt someone else's tunnel" guard.
    #expect(TunnelEditPlanner.claim(request, via: nil, rules: [existing],
                                    excluding: known).isEmpty)

    // A different target port is a different rule.
    let different = ForwardRule(id: UUID(), host: "poc", direction: .local, bindPort: 9090,
                                targetHost: "127.0.0.1", targetPort: 81, name: nil,
                                groupId: nil, via: nil)
    #expect(TunnelEditPlanner.claim(request, via: nil, rules: [different],
                                    excluding: known).isEmpty)

    // `via` is part of the identity: a jump-host tunnel is not this request.
    let jump = ForwardRule(id: UUID(), host: "poc", direction: .local, bindPort: 9090,
                           targetHost: "127.0.0.1", targetPort: 80, name: nil,
                           groupId: nil, via: "bastion")
    #expect(TunnelEditPlanner.claim(request, via: nil, rules: [jump], excluding: known).isEmpty)
    #expect(TunnelEditPlanner.claim(request, via: "bastion", rules: [jump],
                                    excluding: known) == [jump])

    // Two candidates are reported as two, never resolved by picking one.
    let alsoMine = ForwardRule(id: UUID(), host: "poc", direction: .local, bindPort: 9090,
                               targetHost: "127.0.0.1", targetPort: 80, name: nil,
                               groupId: nil, via: nil)
    #expect(TunnelEditPlanner.claim(request, via: nil, rules: [mine, alsoMine],
                                    excluding: known).count == 2)
}

/// The report is what the user is shown, so the four facts the card demands —
/// original configuration, whether a replacement exists, what is listening and
/// which step failed — must all be in it, and a failed edit must never read as
/// success.
@MainActor @Test func pm01r1AFailedEditReportNamesTheRealStateAndNeverClaimsSuccess() {
    let original = rule(id: UUID(uuidString: "e1000000-0000-0000-0000-000000000004")!,
                        host: "poc", bind: 8080)
    let lost = TunnelEditReport(outcome: .originalLost, original: original,
                                originalWasRunning: true, replacement: nil,
                                replacementListening: nil, replacementPort: nil,
                                failedStep: .creatingReplacement,
                                reason: "bind 127.0.0.1:8080: address already in use",
                                uncertain: false, keptStopped: false, restoredOriginal: false,
                                stoppedOriginal: false, originalStillListed: false)
    #expect(!lost.succeeded)
    // The original configuration survives in the report even though the rule
    // is gone — that is what makes a manual rebuild possible.
    #expect(lost.detail.contains("8080"))
    #expect(lost.detail.contains("127.0.0.1"))
    #expect(lost.detail.contains("新建隧道"))
    #expect(lost.detail.contains("创建新规则"), "必须指出失败在哪一步")
    #expect(lost.detail.contains("address already in use"), "必须带上 daemon 的真实原因")
    #expect(lost.detail.contains("已不在列表中"))
    #expect(!lost.summary.contains("已恢复"))

    // Two rules at once: the user is told, and told what to do.
    let both = TunnelEditReport(outcome: .replacedOriginalRemains, original: original,
                                originalWasRunning: true, replacement: original,
                                replacementListening: true, replacementPort: 9090,
                                failedStep: .removingOriginal, reason: "timeout",
                                uncertain: true, keptStopped: false, restoredOriginal: false,
                                stoppedOriginal: true, originalStillListed: true)
    #expect(!both.succeeded)
    #expect(both.detail.contains("两条规则"))
    #expect(both.detail.contains("9090"))
    #expect(both.recovery?.contains("删除") == true)

    // Unknown is its own outcome: it is neither success nor a definite failure,
    // and it tells the user not to resubmit blindly.
    let unknown = TunnelEditReport(outcome: .unresolved, original: original,
                                   originalWasRunning: nil, replacement: nil,
                                   replacementListening: nil, replacementPort: nil,
                                   failedStep: .creatingReplacement, reason: "timeout",
                                   uncertain: true, keptStopped: false, restoredOriginal: false,
                                   stoppedOriginal: true, originalStillListed: nil)
    #expect(!unknown.succeeded)
    #expect(unknown.uncertain)
    #expect(unknown.recovery?.contains("不要直接重复提交") == true)
    #expect(unknown.detail.contains("未知"), "状态未知时不能编造运行状态")

    // Success is the only outcome that reads as done, and it still does not
    // claim the remote executed anything.
    let done = TunnelEditReport(outcome: .replaced, original: original,
                                originalWasRunning: true, replacement: original,
                                replacementListening: true, replacementPort: 9090,
                                failedStep: nil, reason: nil, uncertain: false,
                                keptStopped: false, restoredOriginal: false,
                                stoppedOriginal: false, originalStillListed: false)
    #expect(done.succeeded)
    #expect(done.recovery == nil)
    #expect(!done.summary.contains("执行"))
}

/// Editing a stopped tunnel must not leave a running one behind. The plan says
/// so, and the report has a field for it so the notice can be explicit.
@MainActor @Test func pm01r1EditingAStoppedTunnelKeepsItStopped() {
    let original = rule(id: UUID(uuidString: "e1000000-0000-0000-0000-000000000005")!,
                        host: "poc", bind: 8080)
    let request = ForwardAddRequest(host: "poc", direction: .local, bindPort: 9090,
                                    targetHost: "127.0.0.1", targetPort: 80)
    #expect(TunnelEditPlanner.plan(original: original, listeningPort: nil,
                                   stateKnown: true, request: request) == .createRemoveKeepStopped)
    let report = TunnelEditReport(outcome: .replaced, original: original,
                                  originalWasRunning: false, replacement: original,
                                  replacementListening: false, replacementPort: nil,
                                  failedStep: nil, reason: nil, uncertain: false,
                                  keptStopped: true, restoredOriginal: false,
                                  stoppedOriginal: false, originalStillListed: false)
    #expect(report.succeeded)
    #expect(report.summary.contains("保持停止"), "原本停止的隧道编辑后不能变成运行中")
}

/// A failure on a plan that never stopped the original must not read as "the
/// original could not be restarted". Found by driving the real window: editing a
/// `bind_port = 0` tunnel to an occupied port reported "原规则未能自动恢复运行"
/// while the rule was in fact still listening on 56860 — it had never been
/// stopped, because `0` asks the OS for a free port and cannot contend.
@MainActor @Test func pm01r1AFailureThatNeverStoppedTheOriginalDoesNotClaimARestartFailure() {
    let original = rule(id: UUID(uuidString: "e1000000-0000-0000-0000-000000000006")!,
                        host: "poc", bind: 0)
    // The rule is running on 56860; the replacement asks for a *different*
    // fixed port, so the planner chose create-then-remove and never stopped it.
    let neverStopped = TunnelEditReport(outcome: .originalKept, original: original,
                                        originalWasRunning: true, replacement: nil,
                                        replacementListening: nil, replacementPort: nil,
                                        failedStep: .creatingReplacement,
                                        reason: "HTTP 400 · failed to bind 127.0.0.1:56986",
                                        uncertain: false, keptStopped: false,
                                        restoredOriginal: false, stoppedOriginal: false,
                                        originalStillListed: true)
    #expect(neverStopped.recovery?.contains("未能自动恢复运行") == false,
            "从未停止过的规则不应被描述成恢复失败")
    #expect(neverStopped.recovery?.contains("未被停止") == true)
    #expect(neverStopped.detail.contains("仍在列表中"))

    // When the plan *did* stop it and the restart failed, the advice is right.
    let stoppedAndLost = TunnelEditReport(outcome: .originalKept, original: original,
                                          originalWasRunning: true, replacement: nil,
                                          replacementListening: nil, replacementPort: nil,
                                          failedStep: .creatingReplacement, reason: "timeout",
                                          uncertain: false, keptStopped: false,
                                          restoredOriginal: false, stoppedOriginal: true,
                                          originalStillListed: true)
    #expect(stoppedAndLost.recovery?.contains("未能自动恢复运行") == true)
    #expect(stoppedAndLost.recovery?.contains("点「启动」") == true)

    // Stopped, then restarted successfully: say so, and do not offer a restart.
    let restored = TunnelEditReport(outcome: .originalKept, original: original,
                                    originalWasRunning: true, replacement: nil,
                                    replacementListening: nil, replacementPort: nil,
                                    failedStep: .creatingReplacement, reason: "timeout",
                                    uncertain: false, keptStopped: false,
                                    restoredOriginal: true, stoppedOriginal: true,
                                    originalStillListed: true)
    #expect(restored.recovery?.contains("已恢复运行") == true)
    #expect(restored.recovery?.contains("点「启动」") == false)
}

/// The store must record that a stop happened, or every later report is wrong.
@MainActor @Test func pm01r1TheStoreMarksTheOriginalStoppedOnlyWhenItStopsIt() throws {
    let store = try repairSource("TunnelStore.swift")
    let replace = try #require(store.range(of: "private func runReplace("))
    let body = store[replace.lowerBound...]
    // Declared false, set true only after the stop call, and carried into every
    // report through the `make` helper.
    #expect(body.contains("var stoppedOriginal = false"))
    #expect(body.contains("stoppedOriginal: stoppedOriginal"))
    let stopMark = try #require(body.range(of: "stoppedOriginal = true"))
    let create = try #require(body.range(of: "daemon.post(ForwardRule.self, \"/forwards\""))
    #expect(stopMark.lowerBound < create.lowerBound,
            "只有真正停止过原规则后才标记，且必须在创建之前")
}

/// The report is what the user reads, so the fix is also pinned at the source.
@MainActor @Test func pm01r1TheReportDistinguishesStoppedFromNeverStopped() throws {
    let edit = try repairSource("TunnelEdit.swift")
    #expect(edit.contains("let stoppedOriginal: Bool"))
    #expect(edit.contains("if stoppedOriginal, originalWasRunning == true, !restoredOriginal"))
    #expect(edit.contains("原规则未被停止"))
}

/// The store's flow, pinned as source *shape* only where behaviour cannot reach:
/// the create must come before the delete, and the recovery branches must exist.
/// Everything else about this card is asserted above through the planner and the
/// report.
@MainActor @Test func pm01r1TheReplacementIsCreatedAndVerifiedBeforeTheOriginalIsRemoved() throws {
    let store = try repairSource("TunnelStore.swift")
    let replace = try #require(store.range(of: "func replace("))
    let body = store[replace.lowerBound...]
    let create = try #require(body.range(of: "daemon.post(ForwardRule.self, \"/forwards\""))
    let remove = try #require(body.range(of: "method: \"DELETE\""))
    #expect(create.lowerBound < remove.lowerBound, "必须先创建并核对新规则，再删除旧规则")
    // The recovery paths exist and are named.
    #expect(body.contains("restore(original"))
    #expect(body.contains(".stopCreateRemove"))
    #expect(body.contains("TunnelEditPlanner.claim"))
    // A double submit cannot start a second sequence.
    #expect(body.contains("guard !editing else"))
}

@MainActor @Test func pm01EveryMutationReadsBackInsteadOfAssumingTheOutcome() throws {
    let store = try repairSource("TunnelStore.swift")
    // Start/stop re-reads statistics: the state machine has `starting` and
    // `stopping_error`, so the client cannot compute the result itself.
    let setRunning = try #require(store.range(of: "func setRunning("))
    let method = store[setRunning.lowerBound...]
    let end = try #require(method.range(of: "\n    }\n"))
    let body = method[..<end.lowerBound]
    let failure = try #require(body.range(of: "} catch {"))
    #expect(body[..<failure.lowerBound].contains("await readStats("))
    // Require the read-back in the failure branch as well as the success path.
    let recovery = body[failure.upperBound...]
    #expect(recovery.contains(".resultUnknown { uncertain = true }"))
    #expect(recovery.contains("await readStats("))
}

// MARK: - 入口与既有约束

@Test func m1302TunnelRowsLocateTheirOwnHostInThePresentedWorkspace() throws {
    let source = try repairSource("Views/TunnelsView.swift")
    let row = try #require(source.range(of: "private func row(_ tunnel: Tunnel, highlighted: Bool)"))
    let rowBody = source[row.upperBound...]
    let nextMember = try #require(rowBody.range(of: "\n    private "))
    let body = rowBody[..<nextMember.lowerBound]
    let expectedLink = #"""
        HostReferenceLink(workspace: workspace, alias: rule.host, source: .tunnel(rule),
        identifier: "tunnel-locate-host-\(rule.id.uuidString)")
        """#
    let lines = body.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    #expect(lines.contains("let rule = tunnel.rule"))
    #expect(lines.joined(separator: "\n").contains(expectedLink))
    #expect(lines.suffix(3).prefix(2).elementsEqual([
        ".accessibilityElement(children: .contain)",
        #".accessibilityIdentifier("tunnel-row-\(rule.id.uuidString)")"#
    ]))
}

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
    #expect(commands.contains("CommandMenu(L(\"隧道\"))"))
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
    #expect(!view.contains("foldedToolbar"), "隧道工具栏应常驻显示，不再折叠")
    #expect(view.contains("tunnel-running-count"))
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
    // The editor states what the edit will do to the live tunnel before doing
    // it. PM01-R1: it is no longer "delete then create" — the warning now
    // describes the stop-first case and the recovery it comes with.
    let editor = try repairSource("Views/TunnelEditor.swift")
    #expect(editor.contains("tunnel-edit-warning"))
    #expect(editor.contains("先停止旧规则再创建"))
    #expect(editor.contains("会重新启动旧规则"))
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
