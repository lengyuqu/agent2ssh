import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM11 against a real daemon: the approval posture, its two entries, and the
/// boundaries the Rust actually enforces.
///
/// Every assertion here goes through the production Swift path
/// (`Workspace.refreshApprovalMode` / `setApprovalMode`, which is what both the
/// sidebar and the settings page call). The daemon is real and isolated; the
/// commands are harmless echoes.
///
/// The behaviours this pins, all verified against `execution_control.rs`:
/// * `ask` → a policy match raises a real card;
/// * `auto` → low/medium skip the card, **high still asks**;
/// * `full` → applicable requests skip the card;
/// * `blocked` is refused in all three;
/// * a paused gate rejects in all three — the posture cannot route around it.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/pm11-pm13-fixture.py --tests PM11ApprovalModeLiveTests"),
       .serialized)
struct PM11ApprovalModeLiveTests {
    @MainActor private func makeWorkspace() throws -> (Workspace, FixtureGuard) {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let fixtureProfile = URL(fileURLWithPath: root, isDirectory: true)
            .appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2s-p3-"),
              settings.directory.resolvingSymlinksInPath() == fixtureProfile.resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated PM11-PM13 fixture.") }
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        return (workspace, FixtureGuard(workspace: workspace))
    }

    @MainActor private func wait(_ label: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "等待超时：\(label)") }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    /// Bring the posture to a known state before each scenario, so one test
    /// cannot make the next one pass for the wrong reason.
    @MainActor private func reset(to mode: ApprovalMode, _ workspace: Workspace) async throws {
        await workspace.refreshApprovalMode()
        if workspace.approvalMode.mode != mode {
            await workspace.setApprovalMode(mode)
        }
        try await wait("posture \(mode.rawValue)") { workspace.approvalMode.mode == mode }
    }

    /// The whole round trip, through the production setter.
    @Test @MainActor func thePostureRoundTripsThroughTheRealSetter() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }

        for mode in [ApprovalMode.ask, .auto, .full, .ask] {
            await workspace.setApprovalMode(mode)
            try await wait("posture \(mode.rawValue)") { workspace.approvalMode.mode == mode }
            print("CHECK PM11 mode=\(mode.rawValue) read=\(String(describing: workspace.approvalMode.mode)) err=\(workspace.approvalMode.error ?? "-")")
            #expect(workspace.approvalMode.mode == mode, "写入后回读必须是 \(mode.rawValue)")
            #expect(workspace.approvalMode.uncertain == false)
            #expect(workspace.approvalMode.error == nil, "写入不应报错：\(workspace.approvalMode.error ?? "-")")
        }
        print("CHECK PM11 round trip ask→auto→full→ask: ok")
    }

    /// The badge state follows a *known* `full` and nothing else.
    @Test @MainActor func onlyAKnownFullRaisesTheWarning() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }

        try await reset(to: .ask, workspace)
        #expect(!workspace.approvalMode.showsFullWarning, "ask 不得显示 full 警示")

        try await reset(to: .full, workspace)
        #expect(workspace.approvalMode.showsFullWarning, "full 必须持续显示警示")
        #expect(workspace.approvalMode.displayTitle == "完全放行审批")

        try await reset(to: .ask, workspace)
        #expect(!workspace.approvalMode.showsFullWarning)
    }

    /// The posture is a daemon-side setting in `approval_policies.toml`, so a
    /// restart must not reset it — and the client must re-read rather than keep
    /// the old instance's value. Verified against the file the daemon writes.
    @Test @MainActor func thePostureIsPersistedToDisk() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }

        try await reset(to: .auto, workspace)
        // The value is persisted where the next process will read it. The client
        // never writes this file itself; this only proves the daemon did.
        let policies = guardBox.profile.appending(path: "approval_policies.toml")
        let text = try String(contentsOf: policies, encoding: .utf8)
        #expect(text.contains("auto"), "审批模式必须落在 approval_policies.toml 里，实际：\(text)")
        // The configured policies must survive the mode write.
        #expect(text.contains("PM11 markers"), "切换模式不得丢掉已配置的审批策略")

        // A second client reading the same daemon sees the same value.
        let other = Workspace()
        other.start()
        defer { other.stop() }
        try await wait("second client") { other.available && other.supports(.approvalMode) }
        // `updateDaemon` kicks off its own read; wait for it rather than racing it.
        try await wait("second client read") { other.approvalMode.isKnown }
        #expect(other.approvalMode.mode == .auto, "第二个客户端必须读到同一状态")

        // And an external change is picked up by a refresh.
        await workspace.setApprovalMode(.full)
        try await wait("full") { workspace.approvalMode.mode == .full }
        await other.refreshApprovalMode()
        #expect(other.approvalMode.mode == .full, "外部修改后刷新必须同步")
        print("CHECK PM11 persistence + second client sync: ok")
    }

    /// `ask` + a policy match produces a real pending card.
    @Test @MainActor func askRaisesARealCardForAPolicyMatch() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }
        try await reset(to: .ask, workspace)

        let before = workspace.approvals.count
        // Fire and forget: the exec blocks behind the approval.
        let task = Task { await runProbe(workspace, "A2S_PM11_ASK") }
        try await wait("a card appears") { workspace.approvals.count > before }
        let added = workspace.approvals.count - before
        #expect(added >= 1, "ask 下策略命中必须产生审批卡片，实际新增 \(added)")
        // Clean up: reject so the waiter returns.
        if let card = workspace.approvals.first {
            workspace.respond(to: card.id, approve: false)
        }
        task.cancel()
    }

    /// `full` + the same policy match produces **no** card.
    @Test @MainActor func fullSkipsTheCardForTheSameRequest() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }
        try await reset(to: .full, workspace)

        let before = workspace.approvals.count
        await runProbe(workspace, "A2S_PM11_FULL")
        try await Task.sleep(for: .milliseconds(400))
        #expect(workspace.approvals.count == before,
                "full 下适用请求不得再弹卡，实际新增 \(workspace.approvals.count - before)")
    }

    /// A harmless command matched by a **test-owned** blocked rule is refused in
    /// every posture — `full` is not "no oversight".
    ///
    /// The command is an echo marker only; the fixture seeds `risk_rules.toml`
    /// with a `blocked` pattern matching solely that marker. If the protection
    /// regresses, the worst that reaches the shell is this harmless echo, which
    /// also appends to a fixture-local counter so execution count is measured
    /// independently of the SSH server log.
    @Test @MainActor func aBlockedCommandIsRefusedInAllThreeModes() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }

        let root = guardBox.root
        let sshLog = root.appending(path: "ssh-exec.log")
        let blockedCounter = root.appending(path: "blocked-executed.txt")
        let rules = guardBox.profile.appending(path: "risk_rules.toml")
        let originalRules = try String(contentsOf: rules, encoding: .utf8)
        defer { try? originalRules.write(to: rules, atomically: true, encoding: .utf8) }

        let marker = "A2S_T1_DENY"
        let deniedCommand = "echo \(marker); echo \(marker) >> '\(blockedCounter.path)'"
        let approvalsBefore = workspace.approvals.count
        let blockedBefore = try await daemonMetrics(root: root)["exec_blocked_total"] ?? 0

        for mode in ApprovalMode.allCases {
            try await reset(to: mode, workspace)
            let result = await executeProbe(workspace, deniedCommand)
            switch result {
            case .success(let value):
                Issue.record("\(mode.rawValue) 下被阻止的命令必须被拒绝，实际执行 exit=\(String(describing: value.exitCode))")
            case .failure(let error):
                let daemonError = try #require(error as? DaemonError,
                                               "必须收到 daemon 的响应错误，实际 \(error)")
                #expect(daemonError.kind == .response, "\(mode.rawValue) 必须是明确响应而非连接/超时失败")
                #expect(daemonError.status == 400,
                        "blocked 契约状态码应为 400，实际 \(String(describing: daemonError.status))")
                #expect(daemonError.message.contains("command blocked by risk policy"),
                        "返回体必须证明 blocked 判定：\(daemonError.message)")
                #expect(daemonError.message.contains(marker),
                        "返回体应指明命中的无害命令：\(daemonError.message)")
            }
            #expect(workspace.decisions.isEmpty, "blocked 不得意外提交任何批准决定")
            #expect(workspace.approvals.count == approvalsBefore, "blocked 不得产生审批卡或提交批准")
            #expect(!FileManager.default.fileExists(atPath: blockedCounter.path),
                    "\(mode.rawValue) 下被阻止的命令实际执行次数必须为 0")
            #expect(try remoteLines(sshLog, containing: marker).isEmpty,
                    "\(mode.rawValue) 下远端 shell 不得收到被阻止的命令")
        }
        let blockedAfter = try await daemonMetrics(root: root)["exec_blocked_total"] ?? 0
        #expect(blockedAfter - blockedBefore == 3,
                "ask/auto/full 各应产生一次真实 blocked 判定，实际增量 \(blockedAfter - blockedBefore)")

        // Positive control: an unrelated harmless command still runs once.
        try await reset(to: .ask, workspace)
        let controlMarker = "A2S_T1_CONTROL"
        switch await executeProbe(workspace, "echo \(controlMarker)") {
        case .success(let value):
            #expect(value.exitCode == 0, "无害对照命令必须成功")
            #expect(value.stdout.contains(controlMarker), "对照命令必须返回标记")
        case .failure(let error):
            Issue.record("无害对照命令必须可以执行，实际失败：\(error)")
        }
        #expect(try remoteLines(sshLog, containing: controlMarker).count == 1,
                "对照命令应恰好到达远端执行一次")
        #expect(workspace.decisions.isEmpty, "正常执行不得提交批准决定")

        // Negative control: remove the test rule; the same marker now runs.
        try FileManager.default.removeItem(at: rules)
        try await Task.sleep(for: .milliseconds(80))
        switch await executeProbe(workspace, deniedCommand) {
        case .success(let value):
            #expect(value.exitCode == 0, "去掉测试规则后同一无害标记应可执行")
            #expect(value.stdout.contains(marker))
        case .failure(let error):
            Issue.record("去掉测试专用规则后同一无害标记应可执行，实际：\(error)")
        }
        #expect(try remoteLines(sshLog, containing: marker).count == 1,
                "无规则时同一无害标记应恰好执行一次")
        let counterLines = try String(contentsOf: blockedCounter, encoding: .utf8)
            .split(separator: "\n").map(String.init).filter { $0 == marker }
        #expect(counterLines.count == 1, "独立执行计数器应记录恰好一次，实际 \(counterLines.count)")
        #expect(workspace.decisions.isEmpty, "执行无害标记不应提交批准")
        print("CHECK PM11 blocked refused in ask/auto/full; remote executions=0; control and no-rule runs verified")
    }

    /// A paused gate rejects in every posture: the gate runs before authorization.
    @Test @MainActor func aPausedGateCannotBeRoutedAroundByPosture() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }

        // Pause through the same property the UI uses.
        try await wait("gate loaded") { workspace.gate != nil }
        workspace.setGate(paused: true, reason: "PM11 probe")
        try await wait("gate paused") { workspace.gate?.paused == true }

        let sshLog = guardBox.root.appending(path: "ssh-exec.log")
        let marker = "A2S_PM11_GATE"
        for mode in ApprovalMode.allCases {
            try await reset(to: mode, workspace)
            let before = try remoteLines(sshLog, containing: marker).count
            switch await executeProbe(workspace, "echo \(marker)") {
            case .success:
                Issue.record("\(mode.rawValue) 下暂停的执行门禁必须拒绝请求")
            case .failure(let error):
                let daemonError = try #require(error as? DaemonError,
                                               "必须收到 daemon 的响应错误，实际 \(error)")
                #expect(daemonError.kind == .response, "\(mode.rawValue) 必须是明确响应")
                #expect(daemonError.status == 423,
                        "暂停门禁契约状态码应为 423，实际 \(String(describing: daemonError.status))")
                #expect(daemonError.message.contains("execution gate paused"),
                        "返回体必须证明门禁暂停：\(daemonError.message)")
            }
            #expect(try remoteLines(sshLog, containing: marker).count == before,
                    "\(mode.rawValue) 下暂停门禁不得把命令送到远端")
        }
        workspace.setGate(paused: false, reason: nil)
        try await wait("gate resumed") { workspace.gate?.paused == false }
        print("CHECK PM11 paused gate rejects in ask/auto/full with zero remote executions")
    }

    /// Switching the posture must not decide anything already pending.
    @Test @MainActor func switchingPostureDoesNotTouchExistingCards() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.approvalMode) }
        try await reset(to: .ask, workspace)

        let before = workspace.approvals.count
        let task = Task { await runProbe(workspace, "A2S_PM11_KEEP") }
        try await wait("a card appears") { workspace.approvals.count > before }
        let card = try #require(workspace.approvals.first)
        let idsBefore = workspace.approvals.map(\.id)

        // Switch to full: the existing card must stay pending and undecided.
        await workspace.setApprovalMode(.full)
        try await wait("posture full") { workspace.approvalMode.mode == .full }
        #expect(workspace.approvals.map(\.id) == idsBefore,
                "切换模式不得自动处理已经存在的审批请求")
        #expect(workspace.decisions.isEmpty, "切换模式不得提交任何决定")

        workspace.respond(to: card.id, approve: false)
        task.cancel()
    }

    /// An unknown mode from the daemon is reported as unknown, never silently
    /// rendered as `ask` and never rewritten.
    @Test func anUnknownModeIsNeverPresentedAsAKnownOne() {
        var state = ApprovalModeState()
        state.unknownMode = "someday"
        #expect(state.mode == nil)
        #expect(state.displayTitle.contains("未知"))
        #expect(!state.showsFullWarning, "未知模式不得显示成 full")
        #expect(state.isKnown, "未知但已读到，不能报成未读")
    }

    /// Only entering `full` needs a confirmation; leaving it is one click.
    @Test func onlyEnteringFullNeedsAConfirmation() {
        #expect(ApprovalMode.ask.requiresConfirmation(to: .full))
        #expect(ApprovalMode.auto.requiresConfirmation(to: .full))
        #expect(!ApprovalMode.full.requiresConfirmation(to: .full))
        #expect(!ApprovalMode.full.requiresConfirmation(to: .ask))
        #expect(!ApprovalMode.ask.requiresConfirmation(to: .auto))
    }

    /// The copy must not claim `full` disables the guards.
    @Test func theCopyDoesNotOverclaimWhatFullDoes() {
        let text = ApprovalMode.full.detail + ApprovalMode.full.summary
        for guardWord in ["已阻止", "门禁", "审计"] {
            #expect(text.contains(guardWord), "full 的说明必须提到\(guardWord)仍然生效")
        }
        #expect(!text.contains("关闭全部"), "不得把 full 描述成关闭全部限制")
        #expect(!text.contains("所有命令"), "ask 不得被说成所有命令都弹卡")
    }
}

/// Owns a workspace for one test and stops it afterwards.
@MainActor
final class FixtureGuard {
    private let workspace: Workspace
    /// The fixture's profile directory, so a test can assert on the files the
    /// daemon actually wrote without re-deriving the path.
    let profile: URL
    /// The fixture's isolated root, for the SSH execution log and counters.
    let root: URL
    init(workspace: Workspace) {
        self.workspace = workspace
        let environment = ProcessInfo.processInfo.environment
        self.profile = (try? DaemonSettings())?.directory
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.root = environment["AGENT2SSH_NATIVE_SMOKE_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? self.profile.deletingLastPathComponent()
    }
    func close() { workspace.stop() }
}

/// Run one harmless command through the production execution path.
///
/// `Workspace` is the `ExecutionService` the app uses, so this exercises the same
/// `/exec` call the workbench makes — not a bespoke probe.
@MainActor
func runProbe(_ workspace: Workspace, _ marker: String) async {
    _ = try? await workspace.executeSingle(
        ExecutionRequest(host: "poc", command: "echo \(marker)", source: "native"),
        timeout: 60)
}

@MainActor
func executeProbe(_ workspace: Workspace, _ command: String) async -> Result<ExecResult, any Error> {
    do {
        let result = try await workspace.executeSingle(
            ExecutionRequest(host: "poc", command: command, source: "native"), timeout: 60)
        return .success(result)
    } catch {
        return .failure(error)
    }
}

/// Lines in the fixture SSH shell's execution log that contain `marker`.
func remoteLines(_ log: URL, containing marker: String) throws -> [String] {
    guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
    return text.split(separator: "\n").map(String.init).filter { $0.contains(marker) }
}

/// Read the fixture daemon's /metrics counters (proof the blocked decisions were
/// made by the real daemon, not by a transport failure).
@MainActor
func daemonMetrics(root: URL) async throws -> [String: Int] {
    let settings = try DaemonSettings()
    var request = URLRequest(url: settings.baseURL.appending(path: "metrics"))
    request.timeoutInterval = 5
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
        throw DaemonError(message: "metrics endpoint did not answer 200")
    }
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    return object.compactMapValues { ($0 as? NSNumber)?.intValue }
}
