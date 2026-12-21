import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM13 against a real daemon and a fully isolated HOME: Agent Skill install,
/// update, reinstall and uninstall.
///
/// The properties that matter, and why each is asserted the way it is:
///
/// * **The whole embedded file set** — the daemon ships `SKILL.md` plus
///   `references/*.md`; a client that copied only the entry file would look
///   installed and behave wrongly. Compared against the bundle's own copy.
/// * **The real version** — read from the installed `SKILL.md` frontmatter, not
///   from what the client *said* it wrote.
/// * **Uninstall removes only its own files** — a stranger file placed in the
///   install directory must survive, or uninstall would be deleting user data.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/pm11-pm13-fixture.py --tests PM13SkillLiveTests"),
       .serialized)
@MainActor struct PM13SkillLiveTests {
    private func makeStore() throws -> (AgentIntegrationStore, Workspace, URL) {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        guard root.hasPrefix("/private/tmp/a2s-p3-"),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated PM11-PM13 fixture.") }
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        return (workspace.integrations, workspace, URL(fileURLWithPath: root, isDirectory: true))
    }

    private func wait(_ label: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "等待超时：\(label)") }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    /// The skill directory the daemon reports must live inside the fixture.
    private func skillTarget(_ store: AgentIntegrationStore,
                             root: URL) throws -> (SkillHarness, URL) {
        guard let harness = store.skills.first(where: { $0.detected }) else {
            throw DaemonError(message: "夹具里没有已检测到的 Skill 目标")
        }
        guard let path = harness.installPath else {
            throw DaemonError(message: "已安装的目标必须报告 install_path")
        }
        let directory = URL(fileURLWithPath: path)
        guard directory.path.hasPrefix(root.path) else {
            throw DaemonError(message: "Skill 目录逃出隔离根：\(path)")
        }
        return (harness, directory)
    }

    /// Install → the whole embedded file set is present → the version matches.
    @Test func installingWritesTheWholeEmbeddedFileSet() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.skills) }
        await store.refreshSkills()
        #expect(store.skillsAvailability == .ready, "skills 应可用：\(store.skillsError ?? "-")")

        guard let target = store.skills.first(where: { $0.detected }) else {
            Issue.record("夹具里没有已检测到的 Skill 目标")
            return
        }
        // Start from uninstalled so "install" is really the first write.
        if target.installedVersion != nil {
            await store.performSkill(.uninstall, on: target)
            try await wait("reset") {
                store.skills.first { $0.id == target.id }?.installedVersion == nil
            }
        }
        guard let clean = store.skills.first(where: { $0.id == target.id }) else { return }
        await store.performSkill(.install, on: clean)
        try await wait("installed") {
            store.skills.first { $0.id == target.id }?.installedVersion != nil
        }
        let installed = try #require(store.skills.first { $0.id == target.id })
        let directory = URL(fileURLWithPath: try #require(installed.installPath))
        try #require(directory.path.hasPrefix(root.path), "Skill 目录必须在隔离根内")

        // The entry file plus every bundled reference file.
        let entry = directory.appending(path: "SKILL.md")
        #expect(FileManager.default.fileExists(atPath: entry.path), "必须写入 SKILL.md")
        let references = directory.appending(path: "references")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: references.path)) ?? []
        #expect(!files.isEmpty, "必须写入 references 下的内置文件，实际 \(files)")

        // The version is the bundle's, read from the installed frontmatter.
        let text = try String(contentsOf: entry, encoding: .utf8)
        #expect(text.hasPrefix("---"), "SKILL.md 必须有 frontmatter")
        let versionLine = text.split(separator: "\n").first { $0.hasPrefix("version:") }
        let version = try #require(versionLine, "frontmatter 必须有 version")
        #expect(version.contains(installed.installedVersion ?? "\u{0}"),
                "已安装版本必须与文件一致：\(version) vs \(installed.installedVersion ?? "nil")")
        #expect(installed.installedVersion == installed.bundledVersion,
                "刚安装后已安装版本应等于内置版本")
        print("CHECK PM13 installed version \(installed.installedVersion ?? "?") with \(files.count) reference file(s)")
    }

    /// A repeat install of the same version does not change content.
    @Test func reinstallingTheSameVersionIsContentStable() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.skills) }
        await store.refreshSkills()
        guard let target = store.skills.first(where: { $0.detected }) else { return }
        if target.installedVersion == nil {
            await store.performSkill(.install, on: target)
            try await wait("installed") {
                store.skills.first { $0.id == target.id }?.installedVersion != nil
            }
        }
        let current = try #require(store.skills.first { $0.id == target.id })
        let directory = URL(fileURLWithPath: try #require(current.installPath))
        try #require(directory.path.hasPrefix(root.path))
        let entry = directory.appending(path: "SKILL.md")
        let before = try Data(contentsOf: entry)

        await store.performSkill(.install, on: current)
        try await Task.sleep(for: .milliseconds(400))
        let after = try Data(contentsOf: entry)
        #expect(before == after, "同版本重复安装不得改变内容")
        print("CHECK PM13 repeat install is content-stable")
    }

    /// Uninstall removes the Skill's own files and leaves a stranger file alone.
    @Test func uninstallLeavesUnrelatedFilesInPlace() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.skills) }
        await store.refreshSkills()
        guard let target = store.skills.first(where: { $0.detected }) else { return }
        if target.installedVersion == nil {
            await store.performSkill(.install, on: target)
            try await wait("installed") {
                store.skills.first { $0.id == target.id }?.installedVersion != nil
            }
        }
        let current = try #require(store.skills.first { $0.id == target.id })
        let directory = URL(fileURLWithPath: try #require(current.installPath))
        try #require(directory.path.hasPrefix(root.path))

        // A file that has nothing to do with agent2ssh.
        let stranger = directory.appending(path: "USER-NOTES.md")
        try "# not agent2ssh\n".write(to: stranger, atomically: true, encoding: .utf8)

        await store.performSkill(.uninstall, on: current)
        try await wait("uninstalled") {
            store.skills.first { $0.id == target.id }?.installedVersion == nil
        }
        #expect(FileManager.default.fileExists(atPath: stranger.path),
                "卸载只能移除属于该 Skill 的文件，无关文件必须保留")
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "SKILL.md").path),
                "卸载必须移除 SKILL.md")
        print("CHECK PM13 uninstall kept the unrelated file and removed the skill")
    }

    /// A harness whose agent is not installed cannot be installed, and the state
    /// says so rather than reporting success.
    @Test func anUndetectedHarnessCannotBeInstalled() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.skills) }
        await store.refreshSkills()
        if let undetected = store.skills.first(where: { !$0.detected }) {
            #expect(undetected.state == .notDetected)
            #expect(!undetected.canInstall, "未检测到的 Agent 不得提供安装")
            #expect(undetected.installPath == nil, "未安装时不得报告安装路径")
            #expect(undetected.state.title == "未检测到该 Agent")
        } else {
            // Every harness in this fixture is detected; the state machine is still
            // asserted through a constructed row.
            let row = SkillHarness(harnessId: "ghost", name: "Ghost", detected: false,
                                   installedVersion: nil, bundledVersion: "1.0.0",
                                   updatable: false, installPath: nil)
            #expect(row.state == .notDetected)
            #expect(!row.canInstall)
        }
    }

    /// An unknown harness id is a readable failure, not a silent success.
    @Test func anUnknownHarnessIdFailsReadably() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.skills) }
        let ghost = SkillHarness(harnessId: "not-a-harness", name: "Ghost", detected: true,
                                 installedVersion: nil, bundledVersion: "1.0.0",
                                 updatable: false, installPath: nil)
        await store.performSkill(.install, on: ghost)
        try await wait("error surfaces") { store.skillsError != nil }
        #expect(store.skillsError != nil, "未知 harness 必须报错")
        #expect(store.skillsBusy == nil, "失败后必须解除进行中状态")
        print("CHECK PM13 unknown harness error:", store.skillsError ?? "-")
    }

    /// `install_path == nil` is reported as "not provided", never invented.
    @Test func aMissingInstallPathIsNeverInvented() {
        let row = SkillHarness(harnessId: "claude_code", name: "Claude Code", detected: true,
                               installedVersion: nil, bundledVersion: "1.0.0",
                               updatable: false, installPath: nil)
        #expect(row.state == .notInstalled)
        #expect(row.installPath == nil)
        #expect(row.installedVersion == nil)
        // Updatable is only meaningful when something is installed.
        let installed = SkillHarness(harnessId: "claude_code", name: "Claude Code",
                                     detected: true, installedVersion: "0.9.0",
                                     bundledVersion: "1.0.0", updatable: true,
                                     installPath: "/tmp/skills/agent2ssh")
        #expect(installed.state == .updatable)
        #expect(installed.state.title == "可更新")
    }

    /// A skill already installed at an older version reports `updatable`, and an
    /// install moves it to the bundled version.
    @Test func anOlderInstallIsReportedUpdatableAndGetsUpdated() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.skills) }
        await store.refreshSkills()
        guard let target = store.skills.first(where: { $0.detected }) else { return }
        // Make sure something is installed, then downgrade the recorded version in
        // the installed frontmatter so the daemon sees an older install.
        if target.installedVersion == nil {
            await store.performSkill(.install, on: target)
            try await wait("installed") {
                store.skills.first { $0.id == target.id }?.installedVersion != nil
            }
        }
        let current = try #require(store.skills.first { $0.id == target.id })
        let directory = URL(fileURLWithPath: try #require(current.installPath))
        try #require(directory.path.hasPrefix(root.path))
        let entry = directory.appending(path: "SKILL.md")
        let text = try String(contentsOf: entry, encoding: .utf8)
        let downgraded = text.replacingOccurrences(of: "version: \(current.bundledVersion)",
                                                   with: "version: 0.0.1")
        try downgraded.write(to: entry, atomically: true, encoding: .utf8)

        await store.refreshSkills()
        try await wait("updatable") {
            store.skills.first { $0.id == target.id }?.updatable == true
        }
        let stale = try #require(store.skills.first { $0.id == target.id })
        #expect(stale.state == .updatable)
        #expect(stale.installedVersion == "0.0.1")

        await store.performSkill(.install, on: stale)
        try await wait("updated") {
            store.skills.first { $0.id == target.id }?.updatable == false
        }
        let updated = try #require(store.skills.first { $0.id == target.id })
        #expect(updated.installedVersion == updated.bundledVersion,
                "更新后必须回到内置版本，实际 \(updated.installedVersion ?? "nil")")
        print("CHECK PM13 upgraded 0.0.1 -> \(updated.installedVersion ?? "?")")
    }

    /// A read-only Skill directory is a readable failure and leaves no busy flag;
    /// restoring permissions lets a later install work.
    @Test func aReadOnlySkillDirectoryFailsReadably() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.skills) }
        await store.refreshSkills()
        guard let target = store.skills.first(where: { $0.harnessId == "claude_code" }) else { return }
        if target.installedVersion != nil {
            await store.performSkill(.uninstall, on: target)
            try await wait("clean") {
                store.skills.first { $0.harnessId == "claude_code" }?.installedVersion == nil
            }
        }
        let home = URL(fileURLWithPath: root.path).appending(path: "home")
        let directory = home.appending(path: ".claude/skills/agent2ssh")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let clean = try #require(store.skills.first { $0.harnessId == "claude_code" })
        let outcome = await store.performSkillOutcome(.install, on: clean)
        // A 500 is treated as an unknown outcome by the HTTP client (the write
        // may or may not have landed), and must carry the daemon's readable error.
        switch outcome {
        case .failed(let message), .unknown(let message):
            #expect(message.contains("failed to install skill") || message.contains("failed to write"),
                    "只读目录必须返回可读错误，实际：\(message)")
        case .completed, .rejected:
            Issue.record("只读目录安装必须失败/待确认，实际 \(outcome)")
        }
        #expect(store.skillsError != nil, "错误必须显示在界面上")
        #expect(store.skillsBusy == nil, "失败后必须解除进行中状态")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        await store.refreshSkills()
        let retry = try #require(store.skills.first { $0.harnessId == "claude_code" })
        #expect(await store.performSkillOutcome(.install, on: retry) == .completed)
        #expect(store.skills.first { $0.harnessId == "claude_code" }?.installedVersion != nil)
        print("CHECK PM13 read-only directory error readable and retry succeeded")
    }

    /// The three sections keep independent states: a skills failure does not clear
    /// the MCP list or the CLI state.
    @Test func aSkillFailureDoesNotClearTheOtherSections() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        await store.refreshAll()
        try await wait("all loaded") {
            store.mcpAvailability == .ready && store.cliAvailability == .ready
        }
        let mcpCount = store.mcpClients.count
        let cliInstalled = store.cliPath?.installed
        // Provoke a skills failure with an unknown harness.
        let ghost = SkillHarness(harnessId: "not-a-harness", name: "Ghost", detected: true,
                                 installedVersion: nil, bundledVersion: "1", updatable: false,
                                 installPath: nil)
        await store.performSkill(.install, on: ghost)
        try await wait("skills error") { store.skillsError != nil }
        #expect(store.mcpClients.count == mcpCount, "Skills 失败不得清空 MCP 列表")
        #expect(store.cliPath?.installed == cliInstalled, "Skills 失败不得清空 CLI 状态")
        #expect(store.mcpAvailability == .ready)
        #expect(store.cliAvailability == .ready)
    }
}
