import Foundation
import Testing
@testable import Agent2SSHNative

/// PM05 Netcatty 备份导入.
///
/// The rules a wrong implementation still passes a "does it import" test with:
/// a preview must be a real dry run, a confirm must never fire without a current
/// preview, `passwordsSealed == 0` must not be read as "no passwords", and the
/// entry must vanish on a daemon that does not declare the capability.

@MainActor
@Suite("PM05 Netcatty Import")
struct ImportTests {

    // MARK: Request shape

    @Test("A preview is an explicit dry run; a confirm is an explicit write")
    func requestsCarryDryRunExplicitly() throws {
        let options = NetcattyImportOptions(path: "/tmp/backup.nc", service: "default",
                                            skipCredentials: false)
        // The daemon defaults to a real write when `dryRun` is absent, so the
        // field is always present and its value is asserted.
        let preview = try encodeKeys(options.request)
        #expect(preview["dryRun"] as? Bool == true)
        #expect(preview["path"] as? String == "/tmp/backup.nc")
        #expect(preview["service"] as? String == "default")
        #expect(preview["skipCredentials"] as? Bool == false)

        let confirm = try encodeKeys(options.confirmRequest)
        #expect(confirm["dryRun"] as? Bool == false)
        #expect(confirm["path"] as? String == "/tmp/backup.nc")
        // The two requests differ only in dryRun: a confirm imports exactly what
        // was previewed.
        var previewCopy = preview
        previewCopy["dryRun"] = false
        #expect(NSDictionary(dictionary: previewCopy) == NSDictionary(dictionary: confirm))
    }

    @Test("The body uses the daemon's camelCase field names")
    func bodyFieldNames() throws {
        // `NetcattyImportBody` renames with serde; sending snake_case would be
        // silently ignored and default to a write.
        let keys = try encodeKeys(NetcattyImportOptions(path: "/a", service: nil,
                                                        skipCredentials: true).request)
        // `service` is optional and correctly omitted when nil; the three
        // required keys are always present.
        #expect(keys.keys.sorted() == ["dryRun", "path", "skipCredentials"],
                "实际字段：\(keys.keys.sorted())")
        let withService = try encodeKeys(NetcattyImportOptions(path: "/a", service: "s",
                                                               skipCredentials: false).request)
        #expect(withService["service"] as? String == "s")
    }

    // MARK: Report decoding

    @Test("A report decodes the daemon's fields, including renamed pairs as arrays")
    func reportDecodes() throws {
        let json = """
        {"dryRun":true,"hostsPlanned":5,"hostsImported":["a","b"],
         "hostsSkippedExisting":["c"],"hostsRenamed":[["d","d-2"]],
         "keysWritten":["k1"],"keysSkippedExisting":["k2"],"passwordsSealed":0,
         "groupsCreated":["g1"],"snippetsImported":["s1"],"snippetsSkippedExisting":[],
         "jumpHostsLinked":2,"warnings":["dropped field x"],
         "forwardsNotImported":["agent2ssh forward start -L 8080:host:80"]}
        """
        let report = try Daemon.decode(NetcattyImportReport.self, from: Data(json.utf8))
        #expect(report.dryRun)
        #expect(report.hostsPlanned == 5)
        #expect(report.hostsImported == ["a", "b"])
        #expect(report.hostsRenamed.first?.from == "d")
        #expect(report.hostsRenamed.first?.to == "d-2")
        #expect(report.jumpHostsLinked == 2)
        #expect(report.forwardsNotImported.count == 1)
    }

    @Test("hostsPlanned is the backup's total, never read as the number added")
    func plannedIsNotImported() throws {
        let json = """
        {"dryRun":true,"hostsPlanned":9,"hostsImported":["a"],"hostsSkippedExisting":["b","c"],
         "hostsRenamed":[],"keysWritten":[],"keysSkippedExisting":[],"passwordsSealed":0,
         "groupsCreated":[],"snippetsImported":[],"snippetsSkippedExisting":[],
         "jumpHostsLinked":0,"warnings":[],"forwardsNotImported":[]}
        """
        let report = try Daemon.decode(NetcattyImportReport.self, from: Data(json.utf8))
        #expect(report.hostsPlanned == 9)
        #expect(report.hostsImported.count == 1)
        // The headline must not equate the two.
        #expect(report.headline.contains("备份含 9 台"))
        #expect(report.headline.contains("预计新增 1 台"))
        #expect(!report.headline.contains("新增 9 台"))
    }

    @Test("A dry run is labelled as a plan, a real import as a result")
    func previewAndResultAreLabelledDifferently() throws {
        func report(_ dry: Bool) throws -> NetcattyImportReport {
            let json = """
            {"dryRun":\(dry),"hostsPlanned":2,"hostsImported":["a","b"],
             "hostsSkippedExisting":[],"hostsRenamed":[],"keysWritten":["k"],
             "keysSkippedExisting":[],"passwordsSealed":0,"groupsCreated":[],
             "snippetsImported":[],"snippetsSkippedExisting":[],"jumpHostsLinked":0,
             "warnings":[],"forwardsNotImported":[]}
            """
            return try Daemon.decode(NetcattyImportReport.self, from: Data(json.utf8))
        }
        let preview = try report(true)
        let result = try report(false)
        #expect(preview.headline.hasPrefix("预览"))
        #expect(result.headline.hasPrefix("导入完成"))
        // The per-line wording follows the same distinction.
        #expect(preview.detailLines.contains { $0.contains("预计新增主机 2 台") })
        #expect(result.detailLines.contains { $0.contains("已新增主机 2 台") })
    }

    @Test("passwordsSealed == 0 is never reported as 'the backup had no passwords'")
    func zeroSealedIsNotEvidence() throws {
        // Verified independently: a backup with passwords reports 0 here on a
        // dry run, because a dry run seals nothing.
        let json = """
        {"dryRun":true,"hostsPlanned":1,"hostsImported":["a"],"hostsSkippedExisting":[],
         "hostsRenamed":[],"keysWritten":[],"keysSkippedExisting":[],"passwordsSealed":0,
         "groupsCreated":[],"snippetsImported":[],"snippetsSkippedExisting":[],
         "jumpHostsLinked":0,"warnings":[],"forwardsNotImported":[]}
        """
        let report = try Daemon.decode(NetcattyImportReport.self, from: Data(json.utf8))
        #expect(report.passwordsSealed == 0)
        // Nothing in what the sheet renders may claim the absence of passwords.
        let rendered = ([report.headline] + report.detailLines).joined(separator: "\n")
        #expect(!rendered.contains("没有密码"))
        #expect(!rendered.contains("无密码"))
        #expect(!rendered.contains("不含密码"))
    }

    @Test("Every reported bucket reaches the detail text")
    func detailCoversAllBuckets() throws {
        let json = """
        {"dryRun":false,"hostsPlanned":3,"hostsImported":["a"],
         "hostsSkippedExisting":["b"],"hostsRenamed":[["c","c-2"]],
         "keysWritten":["k1"],"keysSkippedExisting":["k2"],"passwordsSealed":1,
         "groupsCreated":["g1"],"snippetsImported":["s1"],"snippetsSkippedExisting":["s2"],
         "jumpHostsLinked":1,"warnings":["w1"],"forwardsNotImported":["f1"]}
        """
        let report = try Daemon.decode(NetcattyImportReport.self, from: Data(json.utf8))
        let text = report.detailLines.joined(separator: "\n")
        for needle in ["a", "b", "c → c-2", "k1", "k2", "g1", "s1", "s2", "跳板关联 1", "w1", "f1"] {
            #expect(text.contains(needle), "报告缺少 \(needle)，实际：\(text)")
        }
        // Forward rules are explicitly not created.
        #expect(text.contains("不会自动创建"))
    }

    // MARK: Stage machine

    @Test("A confirm is refused unless a current preview exists")
    func confirmRequiresCurrentPreview() throws {
        // The stage itself encodes it: only `.previewed` has a plan.
        #expect(!NetcattyImportStage.choosing.hasPlan)
        #expect(!NetcattyImportStage.options.hasPlan)
        #expect(!NetcattyImportStage.previewing.hasPlan)
        #expect(!NetcattyImportStage.importing.hasPlan)
        #expect(NetcattyImportStage.previewing.isBusy)
        #expect(NetcattyImportStage.importing.isBusy)

        let sheet = try repairSource("Views/NetcattyImportSheet.swift")
        // A changed input drops the plan.
        #expect(sheet.contains("private func invalidatePreview()"))
        #expect(sheet.contains("previewed = nil"))
        // The button is disabled without a current plan, and the handler
        // re-checks it rather than trusting `disabled`.
        #expect(sheet.contains(".disabled(!previewIsCurrent || stage.isBusy)"))
        // The handler re-checks options *and* the content digest before writing.
        #expect(sheet.contains("guard previewIsCurrent, let plan = previewed, plan.options == options else"))
        #expect(sheet.contains("selectedPreviewRequest == selectionPreviewRequest()"))
        #expect(sheet.contains("if confirmedOptions.incremental != nil"))
        #expect(sheet.contains("plan.matches(options: confirmedOptions, digest: content.digest"))
        // Changing path, service or skipCredentials invalidates.
        #expect(sheet.contains(".onChange(of: service) { _, _ in invalidatePreview() }"))
        #expect(sheet.contains(".onChange(of: skipCredentials) { _, _ in invalidatePreview() }"))
    }

    @Test("A locked store offers an unlock and requires a fresh preview")
    func lockedStoreRecovery() throws {
        let sheet = try repairSource("Views/NetcattyImportSheet.swift")
        // A 409 may instead be a stale import plan; only a credential refusal
        // should offer unlock.
        #expect(NetcattyImportOptions.isCredentialConflict(DaemonError(
            message: "credential store is locked", status: 409, kind: .response)))
        #expect(!NetcattyImportOptions.isCredentialConflict(DaemonError(
            message: "import changed since preview", status: 409, kind: .response, code: "import_plan_changed")))
        #expect(sheet.contains("NetcattyImportOptions.isCredentialConflict(error)"))
        #expect(sheet.contains("Button(L(\"解锁凭据库…\"))"))
        // After the unlock sheet closes, the plan is dropped rather than reused.
        #expect(sheet.contains("message = L(\"凭据库状态可能已变化，请重新预览后再确认导入。\")"))
        // And the write is never retried automatically.
        #expect(!sheet.contains("retry"))
    }

    @Test("The client never decodes a backup itself")
    func clientDoesNotDecrypt() throws {
        let sheet = try repairSource("Views/NetcattyImportSheet.swift")
        let api = try repairSource("API/Import.swift")
        let workspace = try repairSource("Workspace.swift")
        // The comments *mention* those mechanisms to explain why the client does
        // not implement them, so the check is on code, not prose: no crypto
        // primitive, no key derivation, no decoding of the vault.
        for source in [sheet, api, workspace] {
            let code = stripComments(source)
            // `CommonCrypto` is excluded from this list on purpose: it hashes the
            // backup file so a preview can be bound to its contents, which is the
            // opposite of decoding it. What must never appear is any primitive
            // that *unseals* the vault.
            for needle in ["safeStorage", "OSCrypt", "AES", "SecKeyDecrypt", "PBKDF2",
                           "decrypt"] {
                #expect(!code.contains(needle), "客户端不应实现备份解密：\(needle)")
            }
        }
        // The one route used is the daemon's importer.
        let fn = try #require(workspace.range(of: "func importNetcatty("))
        let body = workspace[fn.lowerBound...].prefix(1_200)
        #expect(body.contains("/hosts/import-netcatty"))
    }

    @Test("The entry appears only when this daemon declares netcatty.import")
    func capabilityGatesTheEntry() throws {
        let workspace = try repairSource("Workspace.swift")
        #expect(workspace.contains("hostCapabilities.contains(\"netcatty.import\")"))
        // Its own capability, not the OpenSSH importer's.
        let fn = try #require(workspace.range(of: "var canImportNetcatty"))
        let line = workspace[fn.lowerBound...].prefix(120)
        #expect(!line.contains("hosts.import_path"))

        let window = try repairSource("Agent2SSHNative.swift")
        #expect(window.contains("case .netcatty:\n            return workspace.canImportNetcatty")
                || window.contains("if workspace.canImportNetcatty {"))
        // The OpenSSH entry keeps its own, independent check.
        let sidebar = try repairSource("Views/HostSidebar.swift")
        #expect(sidebar.contains("if workspace.canImportHosts {"))
        #expect(sidebar.contains("if workspace.canImportNetcatty {"))
    }

    @Test("An import refreshes hosts, groups, keys and snippets without connecting")
    func importRefreshesWithoutConnecting() throws {
        let workspace = try repairSource("Workspace.swift")
        let fn = try #require(workspace.range(of: "func importNetcatty("))
        let body = workspace[fn.lowerBound...].prefix(1_600)
        // Only a real import refreshes; a dry run must not touch anything.
        #expect(body.contains("if !request.dryRun {"))
        #expect(body.contains("snippets.reload()"))
        #expect(body.contains("refresh([.hosts, .groups])"))
        // No connection is opened by importing.
        #expect(!body.contains("openTerminal"))
        #expect(!body.contains("retain("))
        // No forward is recreated.
        #expect(!body.contains("forward"))
    }

    @Test("A lost import reply is reported unknown and not retried")
    func lostReplyIsUnknown() throws {
        let workspace = try repairSource("Workspace.swift")
        let fn = try #require(workspace.range(of: "func importNetcatty("))
        let body = workspace[fn.lowerBound...].prefix(1_600)
        #expect(body.contains("case .resultUnknown") || body.contains("kind == .resultUnknown"))
        #expect(!body.contains("retry"))
    }
}

/// The request as the daemon will see it: snake_case-free, because the body's
/// field names are the contract (`dryRun`, not `dry_run`).
private func encodeKeys<T: Encodable>(_ value: T) throws -> [String: Any] {
    let encoder = JSONEncoder()
    let data = try encoder.encode(value)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// The source with `//` and `///` comment lines removed, so a test can assert
/// about behaviour without matching an explanation of what is *not* done.
private func stripComments(_ source: String) -> String {
    source.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
