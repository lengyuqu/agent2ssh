import Foundation
import Observation

struct RecordingDeletePlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    let recording: RecordingInfo
    let epoch: UUID
}

/// PM20: terminal recording settings and the recording list.
///
/// The daemon has no `/health` capability marker for recordings — the routes
/// are gated by the unrestricted admin token (`require_recording_admin`).
/// Availability is therefore derived from the actual responses: 404 means an
/// older daemon without the route, 401/403 a token that may not use it, and a
/// transport failure is offline. None of those is shown as "no recordings".
@MainActor @Observable
final class RecordingStore {
    enum Busy: Equatable, Sendable {
        case toggle
        case delete(String)
    }

    @ObservationIgnored private var service: (any RecordingService)?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private(set) var revision: UUID?
    @ObservationIgnored private(set) var epoch = UUID()

    private(set) var state: P3SectionState = .unknown
    private(set) var config: RecordingConfig?
    private(set) var configLoading = false
    private(set) var configError: String?

    private(set) var list: [RecordingInfo] = []
    private(set) var listLoaded = false
    private(set) var listLoading = false
    private(set) var listError: String?

    private(set) var busy: Busy?
    private(set) var pendingDelete: RecordingDeletePlan?
    private(set) var notice: String?
    private(set) var actionError: String?

    /// Filter text; kept by the store so a refresh does not clear it.
    var searchText = ""

    var bound: Bool { service != nil }

    var filtered: [RecordingInfo] {
        let words = searchText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return list }
        return list.filter { recording in
            let fields = [recording.host, recording.targetLabel, recording.id, recording.createdAt]
            return words.allSatisfy { word in
                fields.contains { $0.localizedCaseInsensitiveContains(word) }
            }
        }
    }

    // MARK: Binding

    func bind(_ service: (any RecordingService)?, revision: UUID?) {
        guard let service, let revision else {
            if self.service != nil || self.revision != nil { clearInstanceState() }
            self.service = nil
            self.revision = nil
            return
        }
        if self.revision != revision || self.service == nil {
            clearInstanceState()
            self.revision = revision
        }
        self.service = service
    }

    func reset() {
        clearInstanceState()
        service = nil
        revision = nil
    }

    private func clearInstanceState() {
        refreshTask?.cancel()
        refreshTask = nil
        epoch = UUID()
        state = .unknown
        config = nil
        configLoading = false
        configError = nil
        list = []
        listLoaded = false
        listLoading = false
        listError = nil
        busy = nil
        pendingDelete = nil
        notice = nil
        actionError = nil
        searchText = ""
    }

    // MARK: Loading

    func loadIfNeeded() async {
        guard bound, state == .unknown || refreshTask != nil else { return }
        await refresh()
    }

    func refresh() async {
        // Workspace warm-up and the settings button may overlap. Both callers
        // must wait for the list, even when the config is already available.
        if let refreshTask {
            await refreshTask.value
            return
        }
        guard bound else { return }
        let current = epoch
        let task = Task {
            guard epoch == current else { return }
            defer { if epoch == current { refreshTask = nil } }
            await loadConfig()
            guard epoch == current, state == .ready else { return }
            await loadList(force: true)
        }
        refreshTask = task
        await task.value
    }

    func loadConfig() async {
        guard bound, let service, !configLoading else { return }
        let current = epoch
        configLoading = true
        defer { if current == epoch { configLoading = false } }
        do {
            let value = try await service.recordingConfig()
            guard current == epoch else { return }
            config = value
            state = .ready
            configError = nil
        } catch {
            guard current == epoch else { return }
            let classified = P3SectionState.classify(error, subject: L("终端录制"))
            if state != .ready { state = classified.state }
            configError = classified.message
        }
    }

    func loadList(force: Bool = false) async {
        guard bound, let service, state == .ready, !listLoading else { return }
        if listLoaded && !force { return }
        let current = epoch
        listLoading = true
        defer { if current == epoch { listLoading = false } }
        do {
            let rows = try await service.listRecordings()
            guard current == epoch else { return }
            list = rows
            listLoaded = true
            listError = nil
            if let plan = pendingDelete,
               !rows.contains(where: { $0.id == plan.recording.id }) {
                pendingDelete = nil
                actionError = L("录制列表已变化（目标已不存在），旧确认已失效，未发送请求。请刷新后重新选择。")
            }
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnsupported {
                listError = L("当前 daemon 没有录制接口（可能是旧版本）。")
            } else if failure.isPermission {
                listError = L("当前令牌无权读取录制列表：需要不受限的管理员令牌。")
            } else if case .offline = failure {
                listError = L("daemon 未连接，无法读取录制列表。")
            } else {
                listError = failure.message(context: L("读取录制列表"))
            }
        }
    }

    // MARK: Toggle

    func setEnabled(_ enabled: Bool) async {
        guard bound, let service, state == .ready, busy == nil,
              let config, config.enabled != enabled else { return }
        let current = epoch
        busy = .toggle
        notice = nil
        actionError = nil
        configError = nil
        defer { if current == epoch { busy = nil } }
        do {
            let saved = try await service.setRecordingEnabled(enabled)
            guard current == epoch else { return }
            self.config = saved
            notice = saved.enabled
                ? L("录制已开启：仅对之后新建的终端生效；已有终端、分屏与输入法状态不受影响。")
                : L("录制已关闭：仅对之后新建的终端生效；已有终端不受影响。")
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                // Re-read the stored setting; never resend the toggle.
                await loadConfig()
                notice = L("录制开关切换结果待确认：已重新读取服务端配置供核对，未自动重发。")
            } else if failure.isPermission {
                actionError = L("当前令牌无权修改终端录制：需要不受限的管理员令牌，未改变设置。")
            } else {
                actionError = failure.message(context: L("切换录制开关"))
            }
        }
    }

    // MARK: Delete

    func beginDelete(_ recording: RecordingInfo) {
        guard bound, state == .ready, busy == nil, pendingDelete == nil else { return }
        guard list.contains(where: { $0.id == recording.id }) else {
            actionError = L("该录制已不在当前列表中，请刷新后再试。")
            return
        }
        pendingDelete = RecordingDeletePlan(recording: recording, epoch: epoch)
    }

    func cancelDelete() {
        pendingDelete = nil
    }

    @discardableResult
    func submitDelete(_ plan: RecordingDeletePlan) -> Task<Bool, Never>? {
        guard busy == nil, pendingDelete == plan, plan.epoch == epoch else { return nil }
        pendingDelete = nil
        return Task {
            guard busy == nil, pendingDelete == nil else { return false }
            return await performDelete(plan)
        }
    }

    @discardableResult
    func confirmDelete() async -> Bool {
        guard let plan = pendingDelete, let task = submitDelete(plan) else { return false }
        return await task.value
    }

    private func performDelete(_ plan: RecordingDeletePlan) async -> Bool {
        guard plan.epoch == epoch else {
            actionError = L("daemon 实例已变化，旧确认已失效，未发送请求。请刷新后重新选择。")
            return false
        }
        guard bound, let service, state == .ready else {
            actionError = L("当前没有可用的终端录制接口，未发送请求。")
            return false
        }
        guard list.contains(where: { $0.id == plan.recording.id }) else {
            actionError = L("录制列表已变化（目标已不存在），旧确认已失效，未发送请求。请刷新后重新选择。")
            return false
        }
        let current = epoch
        busy = .delete(plan.recording.id)
        notice = nil
        actionError = nil
        defer { if current == epoch { busy = nil } }
        do {
            let deleted = try await service.deleteRecording(id: plan.recording.id)
            guard current == epoch else { return true }
            list.removeAll { $0.id == deleted.id }
            notice = L("已永久删除录制「\(deleted.targetLabel)」（\(deleted.id)，\(P3Bytes.human(Int64(deleted.sizeBytes)))），不可恢复。")
            await loadList(force: true)
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                await loadList(force: true)
                if list.contains(where: { $0.id == plan.recording.id }) {
                    notice = L("删除结果待确认：回查列表中仍能找到该录制，未自动重发。请刷新核对。")
                } else {
                    notice = L("删除结果待确认：回查列表已找不到该录制。未自动重发。")
                }
            } else if failure.isPermission {
                actionError = L("当前令牌无权删除终端录制：需要不受限的管理员令牌，未删除。")
            } else if failure.isUnsupported {
                actionError = L("当前 daemon 不支持删除终端录制。")
            } else {
                actionError = failure.message(context: L("删除录制"))
                await loadList(force: true)
            }
            return true
        }
    }
}
