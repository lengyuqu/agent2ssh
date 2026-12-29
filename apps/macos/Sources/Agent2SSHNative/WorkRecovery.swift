import CryptoKit
import Foundation
import Observation

struct WorkRecoveryRecord: NativeRecoveryRecord, Equatable {
    enum Kind: String, CaseIterable, Hashable, Sendable {
        case playbook, snippet, single, batch, terminal, approvalPolicy

        var title: String {
            switch self {
            case .playbook: L("剧本草稿")
            case .snippet: L("命令片段草稿")
            case .single: L("单机执行")
            case .batch: L("批量执行")
            case .terminal: L("终端标签与布局")
            case .approvalPolicy: L("审批策略草稿")
            }
        }
    }

    enum Payload: Codable, Equatable, Sendable {
        case playbook(PlaybookWorkDraft)
        case snippet(SnippetWorkDraft)
        case single(SingleWorkDraft)
        case batch(BatchWorkDraft)
        case terminal(TerminalWorkDraft)
        case approvalPolicy(ApprovalPolicyWorkDraft)

        var kind: Kind {
            switch self {
            case .playbook: .playbook
            case .snippet: .snippet
            case .single: .single
            case .batch: .batch
            case .terminal: .terminal
            case .approvalPolicy: .approvalPolicy
            }
        }
    }

    let id: UUID
    let source: String
    let updatedAt: Date
    let payload: Payload

    func validated() throws -> Self {
        guard updatedAt.timeIntervalSinceReferenceDate.isFinite,
              source == "local" || source.hasPrefix("remote-") else {
            throw FileDraftRecoveryError.corrupt
        }
        switch payload {
        case .terminal(let state): try state.validate()
        case .approvalPolicy(let draft):
            guard (source == "local") == (draft.remoteOrigin == nil) else {
                throw FileDraftRecoveryError.corrupt
            }
            try draft.validate()
        default: break
        }
        return self
    }
}

struct ApprovalPolicyWorkDraft: Codable, Equatable, Sendable {
    let directory: String
    let snapshot: ApprovalPolicySnapshot
    let rows: [ApprovalPolicyRow]
    let selected: UUID?
    let editor: ApprovalPolicyEditorDraft?
    var remoteOrigin: String? = nil

    func validate() throws {
        let ids = Set(rows.map(\.id))
        guard !directory.isEmpty, snapshot.revision?.isEmpty == false, ids.count == rows.count,
              remoteOrigin.map({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) ?? true,
              selected.map(ids.contains) ?? true, editor?.rowID.map(ids.contains) ?? true,
              editor.map({ $0.source == snapshot.source }) ?? true else {
            throw FileDraftRecoveryError.corrupt
        }
    }
}

struct PlaybookWorkDraft: Codable, Equatable, Sendable {
    var draft: PlaybookDraft
    var loadedName: String?
    var yamlMode: Bool
    var yamlText: String
    var yamlBaseline: String
    var yamlError: String?
    var yamlErrorLine: Int?
    var yamlSourceDocument: PlaybookDocument? = nil
}

struct SnippetWorkDraft: Codable, Equatable, Sendable {
    var name: String
    var command: String
    var detail: String
    var favorite: Bool?
    var parameters: [SnippetParameter]?
}

struct SingleWorkDraft: Codable, Equatable, Sendable {
    var command: String
    var targetHint: String?
    var timeout: String
    var maxOutputMiB: String
    var maxOutputBytes: String? = nil
}

struct BatchWorkDraft: Codable, Equatable, Sendable {
    var command: String
    var targetHints: [String]
    var timeout: String
    var concurrency: String
    var maxFailures: String
    var batchSize: String
    var pause: String
}

/// Pure layout and route identity. No live terminal, process ID, launch input,
/// working directory, socket, authorization, or screen contents crosses disk.
struct TerminalWorkDraft: Codable, Equatable, Sendable {
    struct Pane: Codable, Equatable, Sendable {
        var host: String
        var number: Int
        var route: String?
        var remoteInstance: String?
        var localShell: Bool? = nil
    }

    indirect enum Tree: Codable, Equatable, Sendable {
        case pane(Int)
        case split(right: Bool, fraction: Double, first: Tree, second: Tree)

        func validatedIndices(depth: Int = 0) throws -> [Int] {
            guard depth <= 48 else { throw FileDraftRecoveryError.corrupt }
            switch self {
            case .pane(let index): return [index]
            case .split(_, let fraction, let left, let right):
                guard (0...1).contains(fraction) else { throw FileDraftRecoveryError.corrupt }
                return try left.validatedIndices(depth: depth + 1) + right.validatedIndices(depth: depth + 1)
            }
        }
    }

    struct Tab: Codable, Equatable, Sendable {
        var nickname: String
        var originHost: String
        var originNumber: Int
        var panes: [Pane]
        var tree: Tree
        var active: Int
        var preset: String?
        var slots: [Int?]
        var presetRatios: [String: [Double]]

        func validate() throws {
            let indices = try tree.validatedIndices()
            let assigned = slots.compactMap { $0 }
            guard !panes.isEmpty, panes.count <= 48, Set(indices) == Set(panes.indices),
                  indices.count == panes.count, panes.indices.contains(active),
                  panes.allSatisfy({ !$0.host.isEmpty && (1...1_000_000).contains($0.number)
                      && ($0.localShell != true || (LocalEnvironment.isTerminalID($0.host)
                          && $0.route == nil && $0.remoteInstance == nil)) }),
                  (1...1_000_000).contains(originNumber), nickname.utf8.count <= 4096,
                  assigned.allSatisfy(panes.indices.contains), Set(assigned).count == assigned.count,
                  presetRatios.values.allSatisfy({ $0.count <= 3 && $0.allSatisfy { (0...1).contains($0) } }) else {
                throw FileDraftRecoveryError.corrupt
            }
            if let preset {
                guard let capacity = ["single": 1, "sideBySide": 2, "stacked": 2, "grid": 4][preset],
                      slots.count == capacity, assigned.contains(active) else { throw FileDraftRecoveryError.corrupt }
            } else if !slots.isEmpty { throw FileDraftRecoveryError.corrupt }
        }
    }

    var tabs: [Tab]
    var active: Int

    func validate() throws {
        guard (1...48).contains(tabs.count), tabs.indices.contains(active) else {
            throw FileDraftRecoveryError.corrupt
        }
        for tab in tabs { try tab.validate() }
    }
}

@MainActor @Observable
final class WorkRecovery {
    private(set) var profile: URL?
    private(set) var records: [WorkRecoveryRecord] = []
    private(set) var unreadable = 0
    private(set) var issue: String?
    private(set) var activeKinds: Set<WorkRecoveryRecord.Kind> = []
    var presented = false

    @ObservationIgnored private var writer: NativeRecoveryWriter<WorkRecoveryRecord>?
    @ObservationIgnored private var source = "local"
    @ObservationIgnored private var approvalOrigin: String?
    @ObservationIgnored private var bindings: [WorkRecoveryRecord.Kind: Binding] = [:]
    @ObservationIgnored private var active: [WorkRecoveryRecord.Kind: WorkRecoveryRecord] = [:]
    @ObservationIgnored private var failures: [UUID: String] = [:]
    @ObservationIgnored private var readIssue: String?
    @ObservationIgnored private let now: () -> Date

    private struct Binding {
        let token = UUID()
        let snapshot: () -> WorkRecoveryRecord.Payload?
    }

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    func configure(profile: URL?, remoteKey: String? = nil, approvalOrigin: String? = nil) {
        guard writer == nil, let profile else { return }
        self.profile = profile.resolvingSymlinksInPath()
        self.approvalOrigin = approvalOrigin
        if let remoteKey {
            let digest = SHA256.hash(data: Data(remoteKey.utf8))
            source = "remote-" + digest.map { String(format: "%02x", $0) }.joined()
        }
        let disk = NativeRecoveryDisk<WorkRecoveryRecord>(
            profile: profile, folder: "native-work-recovery-" + source, maxEnvelope: 1024 * 1024, maxRecords: 24)
        let writer = NativeRecoveryWriter(disk: disk)
        self.writer = writer
        writer.read { [weak self] result in
            Task { @MainActor [weak self] in self?.accept(result) }
        }
        for kind in bindings.keys { watch(kind) }
    }

    private func accept(_ result: Result<NativeRecoveryDisk<WorkRecoveryRecord>.Contents, FileDraftRecoveryError>) {
        switch result {
        case .success(let contents):
            let activeIDs = Set(active.values.map(\.id))
            records = contents.records.filter { record in
                guard record.source == source, !activeIDs.contains(record.id) else { return false }
                if case .approvalPolicy(let draft) = record.payload { return draft.remoteOrigin == approvalOrigin }
                return true
            }
            unreadable = contents.unreadable + contents.records.filter { $0.source != source }.count
        case .failure:
            readIssue = L("无法读取工作草稿恢复副本。")
            updateIssue()
        }
    }

    /// Uses the checkpoints for the current work, excluding parked recovery items
    /// and payload versions the writer could not persist.
    var retainedExitPayloads: [WorkRecoveryRecord.Payload] {
        active.values.filter { failures[$0.id] == nil }.map(\.payload)
    }

    /// Re-arm after each change, including changes to nested observable models.
    /// A model may have no active payload until the user starts editing.
    func observe(_ kind: WorkRecoveryRecord.Kind, snapshot: @escaping () -> WorkRecoveryRecord.Payload?) {
        bindings[kind] = Binding(snapshot: snapshot)
        watch(kind)
    }

    private func watch(_ kind: WorkRecoveryRecord.Kind) {
        guard writer != nil, let binding = bindings[kind] else { return }
        let token = binding.token
        let payload = withObservationTracking { binding.snapshot() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, bindings[kind]?.token == token else { return }
                watch(kind)
            }
        }
        checkpoint(payload, kind: kind)
    }

    func checkpoint(_ payload: WorkRecoveryRecord.Payload?, kind: WorkRecoveryRecord.Kind) {
        guard let writer else { return }
        guard let payload else { clear(kind); return }
        guard payload != active[kind]?.payload else { return }
        let record = WorkRecoveryRecord(id: active[kind]?.id ?? UUID(), source: source,
                                        updatedAt: now(), payload: payload)
        active[kind] = record
        activeKinds.insert(kind)
        writer.schedule(record) { [weak self] failure in
            Task { @MainActor [weak self] in
                guard let self, active[kind] == record else { return }
                failures[record.id] = failure
                updateIssue()
            }
        }
    }

    /// Run after a confirmed save or discard. Queue ordering makes a pending
    /// checkpoint land before its deletion, even when the app exits immediately.
    func clear(_ kind: WorkRecoveryRecord.Kind) {
        guard let record = active[kind], let writer else { return }
        if writer.remove(record.id) != nil {
            failures[record.id] = L("无法清除工作草稿恢复副本。")
            updateIssue()
            return
        }
        active.removeValue(forKey: kind)
        activeKinds.remove(kind)
        failures.removeValue(forKey: record.id)
        updateIssue()
    }

    func discard(_ record: WorkRecoveryRecord) {
        guard records.contains(record), let writer else { return }
        if writer.remove(record.id) != nil {
            failures[record.id] = L("无法清除工作草稿恢复副本。")
        } else {
            records.removeAll { $0.id == record.id }
            failures.removeValue(forKey: record.id)
        }
        updateIssue()
    }

    /// Transfer ownership of the same checkpoint, so restoring and later saving
    /// or discarding it cannot leave a second copy to reappear at next launch.
    func activate(_ record: WorkRecoveryRecord) -> Bool {
        let kind = record.payload.kind
        guard records.contains(record), active[kind] == nil else { return false }
        records.removeAll { $0.id == record.id }
        active[kind] = record
        activeKinds.insert(kind)
        return true
    }

    /// Retire a live editor without discarding its checkpoint. Used when
    /// an interrupted service binding invalidates the editor itself.
    func park(_ kind: WorkRecoveryRecord.Kind) {
        guard let record = active[kind], let writer else { return }
        guard writer.write(record) == nil else {
            failures[record.id] = L("工作草稿过大或无法写入。")
            updateIssue()
            return
        }
        active.removeValue(forKey: kind)
        activeKinds.remove(kind)
        records.insert(record, at: 0)
    }

    @discardableResult
    func flush() -> Bool {
        for (kind, binding) in bindings { checkpoint(binding.snapshot(), kind: kind) }
        guard let writer else { return true }
        for record in active.values {
            failures[record.id] = writer.write(record).map { _ in L("工作草稿过大或无法写入。") }
        }
        updateIssue()
        return failures.isEmpty
    }

    func prepareExit(keep: Bool) -> Bool {
        if keep { return flush() }
        for kind in Array(active.keys) { clear(kind) }
        return active.isEmpty
    }

    private func updateIssue() {
        issue = failures.values.first ?? readIssue
    }
}
