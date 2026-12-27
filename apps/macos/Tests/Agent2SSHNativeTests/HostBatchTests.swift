import Foundation
import Testing
@testable import Agent2SSHNative

/// PM04 主机批量选择与批量删除.
///
/// The rules that matter here are the ones a naive implementation gets wrong:
/// selection is by stable alias rather than position, a jump reference held by a
/// *hidden* host still blocks a deletion, and the result of a batch is per-host
/// — never "all succeeded".

@MainActor
@Suite("PM04 Host Batch")
struct HostBatchTests {

    // MARK: Planning

    @Test("A jump host is skipped even when its dependents are also selected")
    func jumpHostSkippedEvenWhenDependentsSelected() {
        // The daemon checks references against the configuration as it exists at
        // that moment, so deleting the referrer first would only sometimes work.
        let hosts = [host("c", jump: nil), host("d", jump: "c")]
        let plan = HostBatchPlanner.plan(selected: ["c", "d"], hosts: hosts,
                                         visible: ["c", "d"], retained: [], connecting: [],
                                         canWrite: true)
        // `c` is referenced by `d`; `d` itself is fine.
        #expect(plan.skips.map(\.host.name) == ["c"])
        #expect(plan.skips.first?.reason == .referencedBy(["d"]))
        #expect(plan.targets.map(\.host.name) == ["d"])
        #expect(plan.summary.contains("将删除 1 台"))
        #expect(plan.summary.contains("跳过 1 台"))
    }

    @Test("A reference held by a host the filter hides still blocks the deletion")
    func hiddenReferentStillBlocks() {
        // `d` is not visible under the current filter, but it still names `c`.
        let hosts = [host("c", jump: nil), host("d", jump: "c")]
        let plan = HostBatchPlanner.plan(selected: ["c"], hosts: hosts,
                                         visible: ["c"], retained: [], connecting: [],
                                         canWrite: true)
        #expect(plan.targets.isEmpty, "完整清单里的引用必须仍然生效")
        #expect(plan.skips.first?.reason == .referencedBy(["d"]))
        // The hidden-selection warning is a separate fact from the reference.
        #expect(plan.hidden.isEmpty)
    }

    @Test("Retained connections and in-flight requests are skipped, not deleted")
    func retainedAndConnectingAreSkipped() {
        let hosts = [host("a"), host("b"), host("c")]
        let plan = HostBatchPlanner.plan(selected: ["a", "b", "c"], hosts: hosts,
                                         visible: ["a", "b", "c"],
                                         retained: ["b"], connecting: ["c"], canWrite: true)
        #expect(plan.targets.map(\.host.name) == ["a"])
        let byName = Dictionary(uniqueKeysWithValues: plan.skips.map { ($0.host.name, $0.reason) })
        #expect(byName["b"] == .retained)
        #expect(byName["c"] == .connecting)
        // The reasons are sentences, not codes.
        #expect(byName["b"]?.text.contains("保持连接") == true)
        #expect(byName["c"]?.text.contains("正在连接") == true)
    }

    @Test("Route-conflicting aliases and a missing write capability are refused")
    func routeConflictsAndCapability() {
        // `import` and `..` would address another route if sent as a path segment.
        let hosts = [host("import"), host(".."), host("ok")]
        let plan = HostBatchPlanner.plan(selected: ["import", "..", "ok"], hosts: hosts,
                                         visible: ["import", "..", "ok"], retained: [],
                                         connecting: [], canWrite: true)
        #expect(plan.targets.map(\.host.name) == ["ok"])
        #expect(plan.skips.count == 2)
        #expect(plan.skips.allSatisfy { $0.reason == .routeConflict })

        let capable = HostBatchPlanner.plan(selected: ["import", "..", "ok"], hosts: hosts,
                                             visible: ["import", "..", "ok"], retained: ["import"],
                                             connecting: [], canWrite: true, canRemoveByName: true)
        #expect(capable.targets.map(\.host.name) == ["..", "ok"])
        #expect(capable.skips.first?.reason == .retained)

        // Without hosts.write nothing is attempted, and each host says why.
        let noWrite = HostBatchPlanner.plan(selected: ["ok"], hosts: hosts,
                                            visible: ["ok"], retained: [], connecting: [],
                                            canWrite: false)
        #expect(noWrite.targets.isEmpty)
        #expect(noWrite.skips.first?.reason == .notWritable)
    }

    @Test("A host that disappeared is reported, not silently dropped")
    func vanishedHostIsReported() {
        let plan = HostBatchPlanner.plan(selected: ["gone"], hosts: [host("a")],
                                         visible: ["gone"], retained: [], connecting: [],
                                         canWrite: true)
        #expect(plan.targets.isEmpty)
        #expect(plan.skips.first?.reason == .missing)
        #expect(plan.skips.first?.host.name == "gone")
    }

    @Test("Selection is by alias, so re-sorting and filtering cannot retarget it")
    func selectionSurvivesReordering() {
        let hosts = [host("a"), host("b"), host("c")]
        let first = HostBatchPlanner.plan(selected: ["b"], hosts: hosts,
                                          visible: ["a", "b", "c"], retained: [],
                                          connecting: [], canWrite: true)
        // The same set against a differently-ordered list picks the same host.
        let reordered = HostBatchPlanner.plan(selected: ["b"], hosts: hosts.reversed(),
                                              visible: ["a", "b", "c"], retained: [],
                                              connecting: [], canWrite: true)
        #expect(first.targets.map(\.host.name) == ["b"])
        #expect(reordered.targets.map(\.host.name) == ["b"])
    }

    @Test("Hidden selected hosts are counted and named so a filtered batch is honest")
    func hiddenSelectionIsReported() {
        let hosts = [host("a"), host("b"), host("c")]
        let plan = HostBatchPlanner.plan(selected: ["a", "c"], hosts: hosts,
                                         visible: ["a"], retained: [], connecting: [],
                                         canWrite: true)
        #expect(plan.hidden == ["c"])
        #expect(plan.targets.map(\.host.name) == ["a", "c"], "隐藏项仍在删除范围内")
        #expect(plan.summary.contains("将删除 2 台"))
    }

    @Test("A host edited since selection is skipped instead of deleted blind")
    func changedHostIsSkipped() {
        let plan = HostBatchPlanner.plan(selected: ["a"], hosts: [host("a")],
                                         visible: ["a"], retained: [], connecting: [],
                                         canWrite: true, changed: ["a"])
        #expect(plan.targets.isEmpty)
        #expect(plan.skips.first?.reason == .changed)
        #expect(plan.skips.first?.reason.text.contains("外部修改") == true)
    }

    @Test("The single-host and batch paths share one set of protection rules")
    func singleAndBatchAgree() {
        // The same host, judged by the planner's rule, must produce the reason
        // the single-host sheet would show.
        let host = host("c")
        #expect(HostBatchPlanner.block(host: host, referencedBy: ["d"], retained: [],
                                       connecting: [], canWrite: true) == .referencedBy(["d"]))
        #expect(HostBatchPlanner.block(host: host, referencedBy: [], retained: ["c"],
                                       connecting: [], canWrite: true) == .retained)
        #expect(HostBatchPlanner.block(host: host, referencedBy: [], retained: [],
                                       connecting: [], canWrite: true) == nil)
    }

    // MARK: Reporting

    @Test("A batch report never claims the run was atomic or all-successful")
    func reportIsHonestAboutPartials() {
        let a = host("a"), b = host("b"), c = host("c"), d = host("d")
        let report = HostBatchReport(outcomes: [
            HostBatchOutcome(host: a, result: .deleted),
            HostBatchOutcome(host: b, result: .skipped(.retained)),
            HostBatchOutcome(host: c, result: .failed("被跳板引用", status: 409)),
            HostBatchOutcome(host: d, result: .unknown("回复丢失")),
        ], stoppedEarly: false)
        #expect(report.deleted.count == 1)
        #expect(report.skipped.count == 1)
        #expect(report.failed.count == 1)
        #expect(report.unknown.count == 1)
        // The summary names every bucket, and calls the unknown one unknown.
        #expect(report.summary.contains("已删除 1 台"))
        #expect(report.summary.contains("跳过 1 台"))
        #expect(report.summary.contains("失败 1 台"))
        #expect(report.summary.contains("结果待确认 1 台"))
        #expect(report.summary.contains("未自动重试"))
        #expect(!report.summary.contains("全部成功"))
        // A lost reply must never be rendered as a failure.
        #expect(report.detail.contains("? d — 结果待确认"))
        #expect(!report.detail.contains("✗ d"))
    }

    @Test("An interrupted batch says the rest were not attempted")
    func stoppedEarlyIsReported() {
        let report = HostBatchReport(outcomes: [
            HostBatchOutcome(host: host("a"), result: .deleted),
            HostBatchOutcome(host: host("b"), result: .notAttempted("本地服务实例已变化")),
        ], stoppedEarly: true)
        #expect(report.notAttempted.count == 1)
        #expect(report.summary.contains("本地服务实例已变化"))
        #expect(report.detail.contains("未执行"))
    }

    // MARK: Workspace wiring

    @Test("The workspace plans from the full list, not the filtered one")
    func workspacePlansFromFullList() async throws {
        let service = MockHostService()
        let workspace = Workspace(daemon: nil)
        _ = service
        // The planner is the only decision point; the workspace passes the full
        // `hosts` array and the visible set separately.
        let source = try repairSource("Workspace.swift")
        let fn = try #require(source.range(of: "func planBatchDelete("))
        let body = source[fn.lowerBound...].prefix(700)
        #expect(body.contains("hosts: hosts"), "引用检查必须用完整主机清单")
        #expect(body.contains("visible: visible"), "可见集只用于报告隐藏项")
        #expect(body.contains("retained: retainedHosts"))
        #expect(body.contains("connecting: connectionRequests"))
    }

    @Test("Deletion is one DELETE per host, frozen, and never retried")
    func deletionIsSequentialAndNotRetried() throws {
        let source = try repairSource("Workspace.swift")
        let fn = try #require(source.range(of: "func deleteHosts("))
        let body = source[fn.lowerBound...].prefix(4_500)
        // One path per host, built from the frozen plan.
        #expect(body.contains("for (index, target) in plan.targets.enumerated()"))
        #expect(body.contains("deleteOne(target.host"))
        // A changed instance stops the rest instead of deleting into it.
        #expect(body.contains("guard self.revision == revision"))
        #expect(body.contains("stoppedEarly = true"))
        // An unknown result stops the batch; it does not retry or continue.
        #expect(body.contains("if case .unknown = result"))
        #expect(!body.contains("retry"), "批量删除不得重试")
        // PM04-R1: the confirmed snapshot is re-read before every write, and a
        // host that changed is skipped rather than deleted.
        #expect(body.contains("snapshotForDeletion(from: daemon, revision: revision)"),
                "每个目标写入前必须重新读取主机与连接状态")
        #expect(body.contains("current.revalidation(for: expected)"),
                "必须用复核结果决定是否删除")
        #expect(body.contains("confirmed.host(target.host.name)"),
                "复核基准必须是确认时冻结的那一份")

        // The single DELETE call, with an encoded path segment.
        let one = try #require(source.range(of: "private func deleteOne("))
        let oneBody = source[one.lowerBound...].prefix(2_400)
        #expect(oneBody.contains("submitHostRemoval(host, daemon: daemon, revision: revision)"))
        let submit = try #require(source.range(of: "private func submitHostRemoval("))
        let removal = source[submit.lowerBound..<one.lowerBound]
        #expect(removal.contains("DaemonSettings.pathSegment(host.name)"))
        #expect(removal.contains("method: \"DELETE\""))
        #expect(removal.contains("canRemoveByName"))
        #expect(removal.contains("\"/host-removals\""))
        #expect(removal.contains("expected: host, expectedInstance: instance"))
        // PM04-R2: a 404 is no longer success. It is classified by re-reading
        // the configuration, because it can mean "never there", "the write
        // failed" or "removed but the credentials were not cleared".
        #expect(!oneBody.contains("if error.status == 404 { return .deleted }"),
                "404 不得直接判为已删除")
        #expect(oneBody.contains("classifyNotFound("), "404 必须经过分类")
        #expect(try repairSource("HostBatch.swift").contains("case partial("),
                "部分完成必须能被表达")
    }

    @Test("The sidebar disables double-click connect while picking")
    func sidebarDisablesConnectWhileSelecting() throws {
        let source = try repairSource("Views/HostSidebar.swift")
        #expect(source.contains("if selecting { toggle(host) } else { open(host.name, false) }"))
        // The batch bar replaces the single-host panel while picking.
        #expect(source.contains("if selecting {"))
        #expect(source.contains("batchBar(results)"))
        // Selection is a set of aliases, never indices.
        #expect(source.contains("private var selection = Set<String>()"))
        // Shift-click extends through the rendered section only.
        #expect(source.contains("HostDirectory.range(from: anchor, through: host.name, in: section)"))
        #expect(source.contains("selection.formUnion(names)"))
        let displayed = ["db10", "db2", "db1"].map { Host(name: $0, host: "127.0.0.1") }
        #expect(HostDirectory.range(from: "db1", through: "db10", in: displayed) == ["db10", "db2", "db1"])
        #expect(HostDirectory.range(from: "hidden", through: "db1", in: displayed) == nil)
        // The confirmation is a sheet with a default-cancel action.
        #expect(source.contains("HostBatchDeleteSheet("))
    }

    /// Found in a real window: the row's accessibility default action browsed
    /// instead of ticking, so a VoiceOver user could not select hosts at all.
    @Test("The row's accessibility action follows the selection mode")
    func rowAccessibilityActionFollowsMode() throws {
        let source = try repairSource("Views/HostSidebar.swift")
        let action = try #require(source.range(of: ".accessibilityAction(.default)"))
        let body = source[action.lowerBound...].prefix(200)
        #expect(body.contains("if selecting { toggle(host) } else { workspace.selected = host.name }"),
                "多选模式下无障碍默认动作必须是切换勾选，而不是浏览")
    }

    @Test("The confirmation offers cancel as the default action and lists skips")
    func confirmationDefaultsToCancel() throws {
        let sheet = try repairSource("Views/HostBatchDeleteSheet.swift")
        #expect(sheet.contains(".keyboardShortcut(.cancelAction)"))
        // Both halves are listed: what goes and what is skipped with its reason.
        #expect(sheet.contains("ForEach(plan.targets)"))
        #expect(sheet.contains("ForEach(plan.skips)"))
        #expect(sheet.contains("skip.reason.text"))
        // Progress is per host.
        #expect(sheet.contains("正在删除 \\(progress.done) / \\(progress.total)"))
        // A second click cannot start a second pass.
        #expect(sheet.contains("guard !started else { return }"))
    }
}

// MARK: - Helpers

private func host(_ name: String, jump: String? = nil) -> Agent2SSHNative.Host {
    Agent2SSHNative.Host(name: name, host: "127.0.0.1", user: "tester", port: 22,
         keyPath: nil, jumpHost: jump, proxyId: nil, riskOverride: nil,
         tags: nil, group: "default", env: nil, role: nil, owner: nil,
         initCommand: nil, aiAllowed: nil)
}

/// Placeholder so the suite compiles without a daemon; the planning tests are
/// pure and the workspace wiring is asserted structurally.
private final class MockHostService {}
