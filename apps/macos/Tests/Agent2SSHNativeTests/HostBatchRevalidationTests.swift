import Foundation
import Testing
@testable import Agent2SSHNative

/// PM04-R1 / PM04-R2 的纯模型回归。
///
/// 这些测试只跑在客户端状态上，不碰 daemon：判定「能不能删」和「删完算什么」
/// 的规则必须能在没有网络的地方被固定下来，否则真实环境里跑一次绿了也不知道
/// 是哪条规则在起作用。真实 daemon 的端到端验证在 `P1IntegrationTests`。
@Suite struct HostBatchRevalidationTests {
    private func host(_ name: String, address: String = "127.0.0.1", port: Int = 22,
                      jump: String? = nil) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: address, port: port, jumpHost: jump)
    }

    private func snapshot(_ hosts: [Agent2SSHNative.Host], retained: Set<String> = [],
                          connecting: Set<String> = [], canWrite: Bool = true,
                          revision: UUID = UUID()) -> HostBatchSnapshot {
        HostBatchSnapshot(revision: revision, hosts: hosts, retained: retained,
                          connecting: connecting, canWrite: canWrite)
    }

    // MARK: - R1：确认后的事实变化必须阻止删除

    @Test func aConnectionEstablishedAfterConfirmationBlocksTheDeletion() {
        let target = host("alpha")
        // 确认时的快照：无保持连接。
        let confirmed = snapshot([target])
        #expect(confirmed.revalidation(for: target) == nil, "前提：确认时它可删")

        // 执行时的事实：多了一条保持连接。
        let current = snapshot([target], retained: ["alpha"])
        #expect(current.revalidation(for: target) == .retained,
                "确认后建立的保持连接必须阻止删除，而不是照旧执行")
    }

    @Test func aConnectionStillBeingEstablishedBlocksTheDeletion() {
        let target = host("alpha")
        #expect(snapshot([target], connecting: ["alpha"]).revalidation(for: target) == .connecting)
    }

    @Test func aJumpReferenceAddedAfterConfirmationBlocksTheDeletion() {
        let target = host("alpha")
        let confirmed = snapshot([target])
        #expect(confirmed.revalidation(for: target) == nil)

        // 外部新增一台引用它的主机。
        let current = snapshot([target, host("worker", jump: "alpha")])
        #expect(current.revalidation(for: target) == .referencedBy(["worker"]),
                "外部新增的跳板引用必须阻止删除")
    }

    @Test func aRenamedHostIsNotTheHostTheUserConfirmed() {
        let confirmedHost = host("alpha", port: 22)
        let confirmed = snapshot([confirmedHost])
        #expect(confirmed.revalidation(for: confirmedHost) == nil)

        // 同一别名换了地址：名字还在，但它已经不是用户确认的那台。
        let current = snapshot([host("alpha", port: 2222)])
        #expect(current.revalidation(for: confirmedHost) == .changed,
                "同名换地址必须被判为配置已变")
    }

    @Test func aHostThatDisappearedIsReportedMissingNotDeleted() {
        let target = host("alpha")
        let current = snapshot([])
        #expect(current.revalidation(for: target) == .missing,
                "主机已不在列表中时，不能当作可删")
    }

    @Test func losingWriteCapabilityStopsEverything() {
        let target = host("alpha")
        #expect(snapshot([target], canWrite: false).revalidation(for: target) == .notWritable)
    }

    @Test func aRouteCollidingAliasIsRefusedAtRevalidationToo() {
        // 单点规则的第二个入口：即使规划时漏了，复核也不能放行。
        let target = Agent2SSHNative.Host(name: "import-netcatty", host: "127.0.0.1")
        #expect(snapshot([target]).revalidation(for: target) == .routeConflict)
    }

    @Test func anUnchangedHostStillDeletes() {
        // 反向断言：复核不能把所有情况都判成跳过，否则这条规则就是死规则。
        let target = host("alpha")
        let current = snapshot([target])
        #expect(current.revalidation(for: target) == nil)
    }

    @Test func referencesComeFromTheCompleteListNotTheVisibleOne() {
        // 引用方被筛选隐藏时仍然计数——复核读的是完整快照。
        let target = host("alpha")
        let current = snapshot([target, host("hidden-worker", jump: "alpha")])
        #expect(current.revalidation(for: target) == .referencedBy(["hidden-worker"]))
    }

    @Test func aHostThatReferencesItselfDoesNotBlockItsOwnDeletion() {
        // 自引用是配置噪声，不该让主机永远删不掉。
        let target = host("alpha", jump: "alpha")
        let current = snapshot([target])
        #expect(current.revalidation(for: target) == nil)
    }
}

/// PM04-R2：404 的三种含义必须能被区分。
@Suite struct HostDeletionOutcomeTests {
    private func outcome(_ result: HostBatchOutcome.Result) -> HostBatchOutcome {
        HostBatchOutcome(host: Agent2SSHNative.Host(name: "alpha", host: "127.0.0.1"), result: result)
    }

    @Test func aPartialDeletionIsNotACleanSuccess() {
        let partial = outcome(.partial("主机已从配置移除，但凭据可能仍保留在凭据库中"))
        #expect(!partial.result.isDeleted, "部分完成不能被算成已删除")
        #expect(partial.result != .deleted)
    }

    @Test func aPartialDeletionIsNotAFailureEither() {
        // 主机确实走了，说「失败」会让用户重复删除一个已经不存在的目标。
        let partial = outcome(.partial("凭据残留"))
        #expect(partial.result != .failed("凭据残留", status: 404))
    }

    @Test func theReportCountsPartialSeparatelyFromEverythingElse() {
        let report = HostBatchReport(outcomes: [
            outcome(.deleted),
            outcome(.partial("凭据残留")),
            outcome(.failed("拒绝", status: 409)),
            outcome(.unknown("回复丢失")),
        ], stoppedEarly: false)
        #expect(report.deleted.count == 1)
        #expect(report.partial.count == 1)
        #expect(report.failed.count == 1)
        #expect(report.unknown.count == 1)
    }

    @Test func theSummaryNeverFoldsPartialIntoDeleted() {
        let report = HostBatchReport(outcomes: [outcome(.partial("凭据残留"))], stoppedEarly: false)
        #expect(report.summary.contains("部分完成"), "摘要必须单列部分完成：\(report.summary)")
        #expect(!report.summary.contains("已删除 1 台"),
                "部分完成不能出现在「已删除」计数里：\(report.summary)")
    }

    @Test func theDetailLineMarksPartialWithItsOwnSymbol() {
        let report = HostBatchReport(outcomes: [outcome(.partial("凭据残留"))], stoppedEarly: false)
        #expect(report.detail.contains("△"))
        #expect(report.detail.contains("部分完成"))
    }

    @Test func onlyRemovedIsDeleted() {
        // `isDeleted` 是报告里唯一被判为成功的值，它必须只对应「已从配置移除」。
        #expect(HostBatchOutcome.Result.deleted.isDeleted)
        #expect(!HostBatchOutcome.Result.partial("x").isDeleted)
        #expect(!HostBatchOutcome.Result.unknown("x").isDeleted)
        #expect(!HostBatchOutcome.Result.notAttempted("x").isDeleted)
        #expect(!HostBatchOutcome.Result.skipped(.retained).isDeleted)
    }
}

/// PM05-R1：预览必须绑定到文件内容。
@Suite struct NetcattyPreviewBindingTests {
    private func options(_ path: String, service: String? = nil,
                         skip: Bool = false) -> NetcattyImportOptions {
        NetcattyImportOptions(path: path, service: service, skipCredentials: skip)
    }

    private func preview(_ path: String, digest: String, bytes: UInt64,
                         revision: UUID = UUID()) -> NetcattyImportPreview {
        NetcattyImportPreview(options: options(path), contentDigest: digest,
                              contentBytes: bytes, revision: revision)
    }

    @Test func theSameContentStillMatches() {
        let revision = UUID()
        let plan = NetcattyImportPreview(options: options("/tmp/b.json"), contentDigest: "abc",
                                         contentBytes: 10, revision: revision)
        #expect(plan.matches(options: options("/tmp/b.json"), digest: "abc",
                             bytes: 10, revision: revision))
    }

    @Test func rewrittenContentInvalidatesThePreview() {
        // 核心断言：同一路径、同样选项、内容变了 → 不能确认。
        let revision = UUID()
        let plan = NetcattyImportPreview(options: options("/tmp/b.json"), contentDigest: "abc",
                                         contentBytes: 10, revision: revision)
        #expect(!plan.matches(options: options("/tmp/b.json"), digest: "def",
                              bytes: 10, revision: revision),
                "内容变化必须让预览失效，即使大小相同")
    }

    @Test func aSameSizeReplacementIsCaught() {
        // 只比大小会漏掉的形状：字节数一样，内容不同。
        let revision = UUID()
        let plan = NetcattyImportPreview(options: options("/tmp/b.json"), contentDigest: "aaaa",
                                         contentBytes: 512, revision: revision)
        #expect(!plan.matches(options: options("/tmp/b.json"), digest: "bbbb",
                              bytes: 512, revision: revision))
    }

    @Test func changedOptionsInvalidateThePreview() {
        let revision = UUID()
        let plan = NetcattyImportPreview(options: options("/tmp/b.json"), contentDigest: "abc",
                                         contentBytes: 10, revision: revision)
        #expect(!plan.matches(options: options("/tmp/b.json", service: "svc"), digest: "abc",
                              bytes: 10, revision: revision))
        #expect(!plan.matches(options: options("/tmp/b.json", skip: true), digest: "abc",
                              bytes: 10, revision: revision))
    }

    @Test func aDifferentDaemonInstanceInvalidatesThePreview() {
        // 换代后的实例可能读到不同配置，预览必须重做。
        let plan = NetcattyImportPreview(options: options("/tmp/b.json"), contentDigest: "abc",
                                         contentBytes: 10, revision: UUID())
        #expect(!plan.matches(options: options("/tmp/b.json"), digest: "abc",
                              bytes: 10, revision: UUID()))
    }

    @Test func aDeletedFileCannotBeJudgedSoItDoesNotMatch() {
        let revision = UUID()
        let plan = NetcattyImportPreview(options: options("/tmp/b.json"), contentDigest: "abc",
                                         contentBytes: 10, revision: revision)
        // 读不到文件时调用方传 nil，任何一项为 nil 都不匹配。
        #expect(!plan.matches(options: options("/tmp/b.json"), digest: nil,
                              bytes: nil, revision: revision))
    }

    @Test func theDigestIsOverTheBytesAndStable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("a2s-digest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("backup.json")
        try #"{"hosts":["one"]}"#.write(to: file, atomically: true, encoding: .utf8)
        let first = try await NetcattyContentDigest.read(path: file.path)
        let again = try await NetcattyContentDigest.read(path: file.path)
        #expect(first.digest == again.digest, "同一份内容必须得到同一个摘要")
        #expect(first.bytes == UInt64(try Data(contentsOf: file).count))

        // 换成同样长度的不同内容。
        try #"{"hosts":["two"]}"#.write(to: file, atomically: true, encoding: .utf8)
        let changed = try await NetcattyContentDigest.read(path: file.path)
        #expect(changed.digest != first.digest, "同长度替换必须改变摘要")
        #expect(changed.bytes == first.bytes)
    }

    @Test func aMissingFileIsRefusedRatherThanDigestedAsEmpty() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("a2s-missing-\(UUID().uuidString).json")
        await #expect(throws: NetcattyContentDigest.Failure.self) {
            _ = try await NetcattyContentDigest.read(path: missing.path)
        }
    }

    @Test func aDirectoryIsNotAValidBackup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("a2s-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: NetcattyContentDigest.Failure.self) {
            _ = try await NetcattyContentDigest.read(path: root.path)
        }
    }
}
