import Foundation
import Observation

struct SftpAdvancedScope: Equatable {
    let terminal: UUID
    let revision: UUID
    let instance: UUID
    let host: String
    let directory: Data
    let selection: Set<Data>
    let route: RemoteEditorRoutePayload
}

struct SftpAdvancedMetadata: Decodable, Identifiable, Sendable {
    let path: String
    let name: String
    let fileType: String
    let mode: UInt32?
    let permissions: String
    let linkTarget: String?
    let linkDangling: Bool?
    let linkError: String?

    var id: Data { Data(path.utf8) }

    var browseLocation: (directory: String, name: Data)? {
        guard path.hasPrefix("/"), FilePath.validName(name) else { return nil }
        let directory = FilePath.parent(path)
        guard FilePath.join(directory, name).utf8.elementsEqual(path.utf8) else { return nil }
        return (directory, Data(name.utf8))
    }
}

struct SftpModeTarget: Codable, Sendable {
    let path: String
    let canonicalPath: String
    let fileType: String
    let mode: UInt32
    let size: UInt64?
    let uid: UInt32?
    let gid: UInt32?
    let modifiedUnix: UInt64?
}

struct SftpAdvancedStat: Decodable, Identifiable, Sendable {
    let metadata: SftpAdvancedMetadata
    let target: SftpModeTarget?
    var id: Data { metadata.id }
}

struct SftpAdvancedRequest: Encodable, Sendable {
    enum Operation: String, Encodable, Sendable {
        case stat, search, readlink, resolve
        case prepareChmod = "prepare_chmod"
        case commitChmod = "commit_chmod"
    }

    let operation: Operation
    var path: String? = nil
    var paths: [String]? = nil
    var pattern: String? = nil
    var targets: [SftpModeTarget]? = nil
    var mode: UInt32? = nil
    var grant: UUID? = nil
    var expectedRoute: RemoteEditorRoutePayload? = nil
}

struct SftpStatReply: Decodable, Sendable { let entries: [SftpAdvancedStat] }
struct SftpSearchReply: Decodable, Sendable {
    let path: String
    let pattern: String
    let truncated: Bool
    let entries: [SftpAdvancedMetadata]
}
struct SftpResolveReply: Decodable, Sendable { let path: String }
struct SftpModeGrant: Decodable, Sendable { let grant: UUID }
struct SftpModeReply: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        let path: String
        let metadata: SftpAdvancedMetadata?
        let verified: Bool
        let problem: String?
    }

    let items: [Item]

    func verifies(_ targets: [SftpModeTarget], mode: UInt32) -> Bool {
        items.count == targets.count && zip(items, targets).allSatisfy { item, target in
            item.verified && item.metadata?.mode == mode
                && item.path.utf8.elementsEqual(target.path.utf8)
                && item.metadata?.path.utf8.elementsEqual(target.canonicalPath.utf8) == true
        }
    }
}

@MainActor @Observable
final class AdvancedSftpController {
    enum Panel: Equatable { case permissions, search, link, resolved }

    private(set) var scope: SftpAdvancedScope?
    private(set) var panel: Panel?
    private(set) var busy = false
    private(set) var notice: String?
    private(set) var stats: [SftpAdvancedStat] = []
    private(set) var searchResults: SftpSearchReply?
    private(set) var link: SftpAdvancedMetadata?
    private(set) var resolvedPath: String?
    var mode = ""
    var pattern = ""
    private var attempt = UUID()

    var targets: [SftpModeTarget] { stats.compactMap(\.target) }
    var requestedMode: UInt32? { Self.parseMode(mode) }
    var canSubmit: Bool {
        guard let mode = requestedMode, !targets.isEmpty, targets.count == stats.count else { return false }
        return !busy && targets.contains { $0.mode != mode }
    }

    static func parseMode(_ text: String) -> UInt32? {
        let digits = Array(text.utf8)
        guard (3...4).contains(digits.count), digits.allSatisfy({ (48...55).contains($0) }) else { return nil }
        return UInt32(text, radix: 8)
    }

    static func modeText(_ mode: UInt32) -> String { String(format: "%04o", mode) }

    func open(_ panel: Panel, scope: SftpAdvancedScope) {
        close()
        self.scope = scope
        self.panel = panel
        mode = ""
        pattern = ""
        stats = []
        searchResults = nil
        link = nil
        resolvedPath = nil
    }

    func close() {
        attempt = UUID()
        scope = nil
        panel = nil
        busy = false
        notice = nil
    }

    func readPermissions(paths: [String],
                         perform: (SftpAdvancedRequest) async throws -> SftpStatReply) async {
        await read {
            let reply = try await perform(.init(operation: .stat, paths: paths))
            guard reply.entries.map(\.id) == paths.map({ Data($0.utf8) }) else {
                throw DaemonError(message: L("返回的路径与所选文件不一致。"))
            }
            return reply.entries
        } apply: { stats = $0 }
    }

    func search(directory: String, perform: (SftpAdvancedRequest) async throws -> SftpSearchReply) async {
        let query = pattern
        searchResults = nil
        await read {
            try await perform(.init(operation: .search, path: directory, pattern: query))
        } apply: { searchResults = $0 }
    }

    func readLink(path: String, perform: (SftpAdvancedRequest) async throws -> SftpAdvancedMetadata) async {
        await read {
            let result = try await perform(.init(operation: .readlink, path: path))
            guard result.path.utf8.elementsEqual(path.utf8) else {
                throw DaemonError(message: L("返回的路径与所选文件不一致。"))
            }
            return result
        } apply: { link = $0 }
    }

    func resolve(path: String, perform: (SftpAdvancedRequest) async throws -> SftpResolveReply) async {
        await read {
            let reply = try await perform(.init(operation: .resolve, path: path))
            return reply.path
        } apply: { resolvedPath = $0 }
    }

    private func read<Value>(_ load: () async throws -> Value, apply: (Value) -> Void) async {
        guard !busy, scope != nil else { return }
        let id = attempt
        busy = true
        notice = nil
        defer { if id == attempt { busy = false } }
        do {
            let value = try await load()
            if id == attempt, !Task.isCancelled { apply(value) }
        } catch {
            if id == attempt, !Task.isCancelled { notice = error.localizedDescription }
        }
    }

    func changeMode(current: () -> SftpAdvancedScope?,
                    prepare: (SftpAdvancedRequest) async throws -> SftpModeGrant,
                    commit: (SftpAdvancedRequest) async throws -> SftpModeReply,
                    report: (String, Bool) -> Void) async {
        guard canSubmit, let scope, scope == current(), let mode = requestedMode else { return }
        let targets = targets
        let id = attempt
        busy = true
        notice = L("正在核对并等待权限变更授权…")
        defer { if id == attempt { busy = false } }
        var submitted = false
        do {
            let approval = try await prepare(.init(operation: .prepareChmod, targets: targets, mode: mode))
            guard id == attempt, scope == current(), !Task.isCancelled else {
                report(L("文件目标或选区已变化，未提交权限变更。"), false)
                return
            }
            // Consume this plan locally before sending. A lost or partial reply
            // requires a new read and a new user confirmation, even on 429.
            stats = []
            submitted = true
            let receipt = try await commit(.init(operation: .commitChmod, grant: approval.grant))
            let verified = receipt.verifies(targets, mode: mode)
            let message = verified ? L("已验证 \(targets.count) 项权限变更。")
                : L("权限变更未全部验证，请刷新后逐项核对。")
            if id == attempt { notice = message }
            report(message, verified)
        } catch {
            let message: String
            if submitted, (error as? DaemonError)?.kind == .resultUnknown || error is CancellationError {
                message = L("权限变更结果待确认，请刷新后核对。")
            } else {
                message = error.localizedDescription
            }
            if id == attempt { notice = message }
            if submitted || id == attempt { report(message, false) }
        }
    }
}
