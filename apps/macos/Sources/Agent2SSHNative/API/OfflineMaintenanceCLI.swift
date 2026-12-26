import Foundation

struct OfflineMaintenanceCLI: Sendable {
    enum CompletionShell: String, CaseIterable, Identifiable, Sendable {
        case bash, zsh, fish, powershell

        var id: Self { self }
        var title: String {
            switch self {
            case .bash: "Bash"
            case .zsh: "Zsh"
            case .fish: "fish"
            case .powershell: "PowerShell"
            }
        }

        var filename: String {
            switch self {
            case .bash: "agent2ssh.bash"
            case .zsh: "_agent2ssh"
            case .fish: "agent2ssh.fish"
            case .powershell: "agent2ssh.ps1"
            }
        }
    }

    struct RetagPreview: Decodable, Sendable {
        struct Reference: Decodable, Sendable { let resolvable: Bool }

        let revision: String?
        let legacyEntries: [String]
        let bareRefs: [Reference]
        let upgradableRefs: Int

        var unresolved: Int { bareRefs.count(where: { !$0.resolvable }) }
    }

    enum Issue: LocalizedError, Equatable {
        case missingHelper, unsupported, changed, unknown, outputExists, backupAuthentication, backupIO
        case noCredentialStore, locked, previewUnavailable, exportUnavailable

        var errorDescription: String? {
            switch self {
            case .missingHelper: L("找不到随应用提供的 Agent2SSH 命令行工具。")
            case .unsupported: L("此版本的 Agent2SSH 命令行工具不支持此维护操作。")
            case .changed: L("本地服务记录已变化，请重新核对。")
            case .unknown: L("无法确认维护操作的结果。请刷新并核对本机数据。")
            case .outputExists: L("目标文件已存在。请选择新文件名。")
            case .backupAuthentication: L("无法验证此备份。请核对加密口令和备份文件。")
            case .backupIO: L("无法读取备份或保存解密文件。请检查文件和目录权限。")
            case .locked: L("凭据库仍锁定。请重新检查并填写旧库主密码。")
            case .noCredentialStore: L("此配置目录没有需要检查的凭据库。")
            case .previewUnavailable: L("无法读取旧凭据迁移预览。请核对配置和凭据库。")
            case .exportUnavailable: L("无法导出命令补全脚本。请检查保存位置和权限。")
            }
        }
    }

    let helper: DaemonManagementCLI

    func clearStale(_ expected: LocalDaemonStatus) async throws {
        guard expected.state == .stale, let pid = expected.pid, pid > 0,
              try await helper.localStatus() == expected else { throw Issue.changed }
        var arguments = ["daemon", "clear-stale", "--expect-pid", String(pid)]
        if let instance = expected.staleInstance { arguments += ["--expect-instance", instance] }
        // The CLI verifies the same PID/instance again under its publication
        // lock and never stops a process.
        let result = try await run(arguments, timeout: 15)
        guard let after = try? await helper.localStatus() else { throw Issue.unknown }
        guard result.exitStatus == 0 else {
            throw after == expected ? Issue.changed : Issue.unknown
        }
        guard after.pid != expected.pid || after.state != .stale else { throw Issue.unknown }
    }

    func decryptBackup(input: URL, output: URL, password: String) async throws {
        guard !password.isEmpty else { throw Issue.backupAuthentication }
        let variable = "AGENT2SSH_OFFLINE_BACKUP_PASSWORD"
        let result = try await run(["webdav", "decrypt", input.path, output.path, "--sync-password-env", variable],
                                   secret: (variable, password), timeout: 120)
        switch result.exitStatus {
        case 0: return
        case 1:
            let detail = String(decoding: result.stderr, as: UTF8.self)
            if detail.contains("failed to decrypt backup") { throw Issue.backupAuthentication }
            if detail.contains("failed to create new output file"), Self.pathExists(output) {
                throw Issue.outputExists
            }
            throw Issue.backupIO
        default: throw Issue.unknown
        }
    }

    func retagPreview() async throws -> RetagPreview {
        let result = try await run(["secrets", "retag", "--json"], timeout: 15)
        guard result.exitStatus == 0 else {
            let detail = String(decoding: result.stderr, as: UTF8.self)
            if detail.contains("no credential store exists") { throw Issue.noCredentialStore }
            throw Issue.previewUnavailable
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let preview = try? decoder.decode(RetagPreview.self, from: result.stdout) else {
            throw Issue.unsupported
        }
        return preview
    }

    func applyRetag(_ plan: RetagPreview, legacyPassword: String = "") async throws {
        guard let revision = plan.revision, !revision.isEmpty, plan.legacyEntries.count + plan.upgradableRefs > 0 else {
            throw Issue.unsupported
        }
        struct Receipt: Decodable { let applied: Bool }
        // The confirmation runs in a fresh CLI process. Respect the profile's
        // normal auto-unlock preference. Only use stdin for manual legacy stores.
        let input = legacyPassword.isEmpty ? nil : Data(legacyPassword.utf8)
        var arguments = ["secrets", "retag", "--confirm", "--expected-revision", revision, "--json"]
        if input != nil { arguments.append("--password-stdin") }
        let result = try await run(arguments, confirmedRetag: true, input: input, timeout: 45)
        guard result.exitStatus == 0 else {
            let reason = String(decoding: result.stderr, as: UTF8.self)
            if reason.contains("changed since preview") { throw Issue.changed }
            if reason.contains("is locked") { throw Issue.locked }
            throw Issue.unknown
        }
        guard (try? JSONDecoder().decode(Receipt.self, from: result.stdout))?.applied == true else { throw Issue.unknown }
    }

    func exportCompletions(_ shell: CompletionShell, to output: URL) async throws {
        guard !Self.pathExists(output) else { throw Issue.outputExists }
        let result = try await run(["completions", shell.rawValue], timeout: 15)
        guard result.exitStatus == 0, !result.stdout.isEmpty,
              String(data: result.stdout, encoding: .utf8) != nil else { throw Issue.exportUnavailable }
        try await Task.detached(priority: .userInitiated) {
            do {
                try result.stdout.write(to: output, options: .withoutOverwriting)
            } catch {
                throw Self.pathExists(output) ? Issue.outputExists : Issue.exportUnavailable
            }
        }.value
    }

    static func pathExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private func run(_ arguments: [String], secret: (String, String)? = nil,
                     confirmedRetag: Bool = false, input: Data? = nil, timeout: TimeInterval) async throws -> RemoteDaemonProcessResult {
        try await Task.detached(priority: .userInitiated) {
            var environment = helper.environment
            // Routine offline commands must not trigger startup migration of
            // unrelated plaintext entries through automatic or env unlock.
            environment.removeValue(forKey: "AGENT2SSH_MASTER_PASSWORD")
            environment.removeValue(forKey: "AGENT2SSH_SYNC_PASSWORD")
            if !confirmedRetag || input != nil { environment["AGENT2SSH_AUTO_UNLOCK"] = "0" }
            if let (name, value) = secret { environment[name] = value }

            let result: RemoteDaemonProcessResult
            do {
                result = try helper.runner.run(helper.settings.cli, arguments, environment, timeout, input: input)
            } catch RemoteDaemonIssue.missingHelper {
                throw Issue.missingHelper
            } catch {
                throw Issue.unknown
            }
            if result.exitStatus == 2 { throw Issue.unsupported }
            return result
        }.value
    }
}
