import Foundation
import Observation

@MainActor @Observable
final class WebDavDatasetStore {
    struct Preview: Identifiable {
        let plan: WebDavDatasetPlan
        var localVersion: WebDavLocalHistory.Entry?
        var choices: [UUID: WebDavDatasetChoice] = [:]
        var id: UUID { plan.id }
    }

    struct Pending: Codable {
        let id: UUID
        let planId: UUID?
        let target: String
        var datasetId: UUID?
        let scope: [WebDavDatasetKind]
        let sync: Bool

        var isUndo: Bool { planId == nil }
    }

    struct UndoConfirmation: Identifiable {
        let target: WebDavDatasetTarget
        let id: UUID
    }

    private struct AppliedOperation: Codable {
        let target: String
        let id: UUID
    }

    private struct Enrollment: Codable {
        let target: String
        let dataset: UUID
        let scope: [WebDavDatasetKind]
        var automatic: Bool
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var service: (any WebDavDatasetService)?
    @ObservationIgnored private var availability: (@MainActor () -> Bool)?
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var disconnectedDraft: (key: String, draft: WebDavDatasetUpdate)?
    @ObservationIgnored var onLocalChange: (@MainActor () -> Void)?
    @ObservationIgnored var onScheduleChange: (@MainActor () -> Void)?

    private var revision: UUID?
    private var serviceKey: String?
    private var enrollment: Enrollment?
    private var autoPaused = false
    private var latestApplied: AppliedOperation?
    private(set) var isLocal = false

    private(set) var config: WebDavDatasetConfig?
    private(set) var unconfigured = false
    var showsConfigurationForm: Bool { isLocal && (config != nil || unconfigured) }
    private(set) var status: WebDavDatasetStatus?
    private(set) var draft = WebDavDatasetUpdate()
    private(set) var dirty = false
    private(set) var working = false
    private(set) var error: String?
    private(set) var notice: String?
    private(set) var preview: Preview?
    private(set) var undoConfirmation: UndoConfirmation?
    private(set) var localHistory: WebDavLocalHistory?
    private(set) var backups: [WebDavDatasetBackup]?
    private(set) var download: WebDavDatasetDownload?
    private(set) var receipt: WebDavDatasetReceipt?
    private(set) var pending: Pending?
    private(set) var includeCredentials = true
    private(set) var automaticNeedsDeletionReview = false
    private(set) var automaticPendingConflicts = 0
    private(set) var palettePreviewID: UUID?
    @ObservationIgnored private var consumedPalettePreview: UUID?

    init(defaults: UserDefaults) { self.defaults = defaults }

    var supported: Bool { revision != nil }
    var showsAuto: Bool { isLocal && serviceKey != nil }
    var joined: Bool { enrollment != nil && enrollment?.target == config?.expectedTarget.fingerprint }
    var needsTargetReview: Bool { enrollment != nil && config != nil && !joined }
    var primaryAction: WebDavDatasetAction { joined ? .sync : .join }
    var autoEnabled: Bool {
        showsAuto && joined && enrollment?.automatic == true && enrollment?.scope == selectedScope
            && !autoPaused && !automaticNeedsDeletionReview
    }
    var automaticRequested: Bool { showsAuto && enrollment?.automatic == true }
    var hasModal: Bool { preview != nil || undoConfirmation != nil }
    var canUndo: Bool { canAct && latestApplied != nil && latestApplied?.target == config?.expectedTarget.fingerprint }
    var autoReady: Bool { autoEnabled && canAct }
    var selectedScope: [WebDavDatasetKind] { WebDavDatasetKind.scope(credentials: includeCredentials) }
    var canAct: Bool {
        available && !working && !dirty && !hasModal && pending == nil
            && config?.expectedTarget.enabled == true && config?.syncPasswordConfigured == true
    }
    var canPreviewSync: Bool { canAct }
    var canToggleAuto: Bool {
        showsAuto && !working && !hasModal
            && (automaticRequested || (canPreviewSync && joined && enrollment?.scope == selectedScope))
    }
    var canLookup: Bool { available && !working }
    // An uncertain publish may have been followed by rotation on a peer.
    // Keep the target, HTTP credentials and original operation ID pinned.
    private var pendingAllowsSave: Bool {
        guard let pending else { return true }
        guard !pending.isUndo, let config, config.syncPasswordConfigured,
              config.expectedTarget.fingerprint == pending.target,
              let replacement = draft.syncPassword, !replacement.isEmpty else { return false }
        var unchanged = WebDavDatasetUpdate(config)
        unchanged.syncPassword = replacement
        return draft == unchanged
    }

    var canSave: Bool {
        showsConfigurationForm && available && !working && !hasModal && pendingAllowsSave
            && dirty && !draft.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.remotePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var available: Bool { supported && service != nil && availability?() == true }
    private var enrollmentKey: String? { serviceKey.map { "webdav-dataset-enrollment-" + $0 } }
    private var pendingKey: String? { serviceKey.map { "webdav-dataset-operation-" + $0 } }
    private var latestAppliedKey: String? { serviceKey.map { "webdav-dataset-last-applied-" + $0 } }

    func bind(_ service: (any WebDavDatasetService)?, revision: UUID?, identity: String?,
              isLocal: Bool, available: (@MainActor () -> Bool)?) {
        let key = identity.map { RemoteTextEncoding.sha256Hex(Data($0.utf8)) }
        guard let service, let revision, key != nil else {
            if self.revision != nil { reset() }
            return
        }
        if self.revision != revision || serviceKey != key {
            // A process restart invalidates plans and in-memory results. Keep
            // the unsaved form during a rebind to the same configuration space.
            let retainedDraft = serviceKey == key && dirty ? draft : nil
            let offlineDraft = disconnectedDraft.flatMap { $0.key == key ? $0.draft : nil }
            reset()
            self.revision = revision
            serviceKey = key
            if let retained = retainedDraft ?? offlineDraft {
                draft = retained
                dirty = true
            }
            if let enrollmentKey, let bytes = defaults.data(forKey: enrollmentKey) {
                enrollment = try? JSONDecoder().decode(Enrollment.self, from: bytes)
                includeCredentials = enrollment?.scope.contains(.credential) ?? true
            }
            if let pendingKey, let bytes = defaults.data(forKey: pendingKey) {
                pending = try? JSONDecoder().decode(Pending.self, from: bytes)
            }
            if let latestAppliedKey, let bytes = defaults.data(forKey: latestAppliedKey) {
                latestApplied = try? JSONDecoder().decode(AppliedOperation.self, from: bytes)
            }
        }
        self.service = service
        self.isLocal = isLocal
        availability = available
    }

    func reset(preserveDraft: Bool = false) {
        if preserveDraft {
            if let serviceKey, dirty, isLocal { disconnectedDraft = (serviceKey, draft) }
        } else { disconnectedDraft = nil }
        epoch = UUID()
        revision = nil
        service = nil
        serviceKey = nil
        availability = nil
        config = nil
        unconfigured = false
        status = nil
        draft = .init()
        dirty = false
        working = false
        autoPaused = false
        latestApplied = nil
        isLocal = false
        error = nil
        notice = nil
        preview = nil
        undoConfirmation = nil
        backups = nil
        localHistory = nil
        download = nil
        receipt = nil
        pending = nil
        enrollment = nil
        includeCredentials = true
        automaticNeedsDeletionReview = false
        automaticPendingConflicts = 0
        palettePreviewID = nil
    }

    private func begin() -> (any WebDavDatasetService, UUID)? {
        guard available, let service, !working else { return nil }
        working = true
        error = nil
        notice = nil
        return (service, epoch)
    }

    private func finish(_ current: UUID) {
        guard current == epoch else { return }
        working = false
        onScheduleChange?()
    }

    func edit<Value>(_ field: WritableKeyPath<WebDavDatasetUpdate, Value>, _ value: Value) {
        guard isLocal, !working, !hasModal else { return }
        draft[keyPath: field] = value
        dirty = true
        onScheduleChange?()
    }

    func discardDraft() {
        guard showsConfigurationForm, !working else { return }
        draft = config.map(WebDavDatasetUpdate.init) ?? .init()
        dirty = false
        onScheduleChange?()
    }

    func setIncludeCredentials(_ enabled: Bool) {
        guard !working, !hasModal, pending == nil, includeCredentials != enabled else { return }
        includeCredentials = enabled
        disableAutomatic()
    }

    private func adopt(_ saved: WebDavDatasetConfig) {
        let previousTarget = config?.expectedTarget.fingerprint ?? enrollment?.target
        if let previousTarget, previousTarget != saved.expectedTarget.fingerprint {
            includeCredentials = true
        }
        if let config, config.expectedTarget != saved.expectedTarget {
            status = nil
            backups = nil
            localHistory = nil
            download = nil
            receipt = nil
            automaticPendingConflicts = 0
            cancelConfirmations()
        }
        unconfigured = false
        config = saved
        if !dirty { draft = .init(saved) }
        if needsTargetReview || !saved.syncPasswordConfigured || !saved.expectedTarget.enabled {
            disableAutomatic()
        }
    }

    func loadIfNeeded() async {
        if config == nil && !unconfigured { await reload() }
    }

    func reload() async {
        guard !hasModal, let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            let saved: WebDavDatasetConfig
            do {
                saved = try await service.datasetConfig()
            } catch let failure as DaemonError where failure.kind == .response &&
                failure.status == 412 && failure.code == "unsupported" {
                // A V2-capable daemon uses this response for a missing settings
                // file. Other errors must not unlock an empty replacement form.
                guard current == epoch, available else { return }
                disableAutomatic()
                config = nil
                status = nil
                localHistory = nil
                backups = nil
                download = nil
                receipt = nil
                unconfigured = true
                if !dirty { draft = .init() }
                return
            }
            guard current == epoch, available else { return }
            adopt(saved)
            if let operation = pending, !operation.isUndo {
                await lookup(operation.id, using: service, current: current)
            }
            if saved.expectedTarget.enabled, saved.syncPasswordConfigured, pending == nil {
                try await readStatus(saved.expectedTarget, using: service, current: current)
            }
        } catch { report(error, current: current) }
    }

    private func readStatus(_ target: WebDavDatasetTarget, using service: any WebDavDatasetService,
                            current: UUID) async throws {
        let latest = try await service.datasetStatus()
        guard current == epoch, available else { return }
        guard latest.expectedTarget == target || latest.expectedTarget == nil && latest.state == "unconfigured" else {
            throw Issue.targetChanged
        }
        status = latest
        automaticPendingConflicts = latest.remaining.conflicts
        if latest.state == "target_changed" || latest.state == "unconfigured" {
            disableAutomatic()
        } else if latest.state == "outcome_unknown" || latest.state == "recovery_required" {
            autoPaused = true
        }
    }

    func save() async {
        guard canSave, let (service, current) = begin() else { return }
        defer { finish(current) }
        var request = draft
        request.url = request.url.trimmingCharacters(in: .whitespacesAndNewlines)
        request.remotePath = request.remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.clearPassword || request.password?.isEmpty == true { request.password = nil }
        if request.syncPassword?.isEmpty == true { request.syncPassword = nil }
        let reconnecting = config?.syncPasswordConfigured == true && request.syncPassword != nil
        let outstanding = pending
        do {
            if let outstanding {
                guard let expected = config?.expectedTarget else { throw Issue.targetChanged }
                try await verify(expected, service: service, current: current)
                guard pending?.id == outstanding.id, pendingAllowsSave else { throw Issue.targetChanged }
            }
            let saved = try await service.datasetUpdate(request)
            guard current == epoch, available else { return }
            if let outstanding, saved.expectedTarget.fingerprint != outstanding.target {
                throw Issue.targetChanged
            }
            dirty = false
            adopt(saved)
            if reconnecting {
                if let outstanding {
                    await lookup(outstanding.id, using: service, current: current)
                    guard current == epoch, available else { return }
                }
                if let enrollmentKey { defaults.removeObject(forKey: enrollmentKey) }
                enrollment = nil
                includeCredentials = true
                automaticNeedsDeletionReview = false
                status = nil
                backups = nil
                download = nil
                if pending == nil { notice = L("已验证新口令。请预览并确认重新接入。") }
            } else {
                if request.password != nil || request.clearPassword || request.syncPassword != nil {
                    disableAutomatic()
                }
                notice = L("已保存 V2 配置。")
            }
        } catch {
            if outstanding != nil, current == epoch, let code = (error as? DaemonError)?.code {
                self.error = Issue.message(code)
            } else { report(error, current: current) }
        }
    }

    private func verify(_ expected: WebDavDatasetTarget, service: any WebDavDatasetService,
                        current: UUID) async throws {
        let latest = try await service.datasetConfig()
        guard current == epoch, available else { throw CancellationError() }
        adopt(latest)
        guard expected == latest.expectedTarget, latest.syncPasswordConfigured else { throw Issue.targetChanged }
    }

    func requestPalettePreview() {
        palettePreviewID = UUID()
    }

    func openPalettePreview(_ id: UUID) async {
        guard !working, palettePreviewID == id, consumedPalettePreview != id else { return }
        consumedPalettePreview = id
        await loadIfNeeded()
        guard !Task.isCancelled, palettePreviewID == id, canPreviewSync else { return }
        await prepare(primaryAction)
    }

    func prepare(_ action: WebDavDatasetAction, replacementScope: Set<WebDavDatasetKind> = []) async {
        let scope = action == .restoreReplaceScope
            ? WebDavDatasetKind.scope(credentials: true).filter(replacementScope.contains)
            : selectedScope
        let downloadId = action.isRestore ? download?.downloadId : nil
        guard canAct, (!action.isSync || canPreviewSync), let target = config?.expectedTarget,
              !scope.isEmpty, !action.isRestore || downloadId != nil,
              let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            let plan = try await makePlan(action, target: target, scope: scope, downloadId: downloadId,
                                          using: service, current: current)
            guard current == epoch, available else { return }
            preview = .init(plan: plan)
        } catch { report(error, current: current) }
    }

    private func makePlan(_ action: WebDavDatasetAction, target: WebDavDatasetTarget,
                          scope: [WebDavDatasetKind], downloadId: UUID? = nil,
                          using service: any WebDavDatasetService, current: UUID) async throws -> WebDavDatasetPlan {
        try await verify(target, service: service, current: current)
        let existingDataset = action == .sync && joined ? enrollment?.dataset : nil
        let plan = try await service.datasetPlan(.init(operation: action, expectedTarget: target,
            datasetId: existingDataset, scope: scope, downloadId: downloadId))
        guard current == epoch, available else { throw CancellationError() }
        guard plan.expectedTarget == target, plan.operation == action, Set(plan.scope) == Set(scope),
              existingDataset == nil || plan.datasetId == existingDataset else { throw Issue.targetChanged }
        return plan
    }

    func choose(_ choice: WebDavDatasetChoice?, for conflict: WebDavDatasetConflict, planId: UUID) {
        guard preview?.id == planId, !working,
              let displayed = preview?.plan.conflicts.first(where: { $0.id == conflict.id }) else { return }
        if let choice, !displayed.decisions.contains(choice) { return }
        preview?.choices[conflict.id] = choice
    }

    func cancelConfirmations() {
        preview = nil
        undoConfirmation = nil
        if !working { onScheduleChange?() }
    }

    func applyPreview(_ id: UUID) async {
        guard let preview, preview.id == id, preview.plan.expectedTarget == config?.expectedTarget,
              !dirty, pending == nil,
              let (service, current) = begin() else { return }
        self.preview = nil
        defer { finish(current) }
        do {
            try await verify(preview.plan.expectedTarget, service: service, current: current)
            if preview.localVersion != nil || preview.plan.operation == .restoreReplaceScope { disableAutomatic() }
            try await apply(preview.plan, choices: preview.choices, using: service, current: current)
        } catch { report(error, current: current) }
    }

    private func apply(_ plan: WebDavDatasetPlan, choices: [UUID: WebDavDatasetChoice],
                       using service: any WebDavDatasetService, current: UUID) async throws {
        let operation = Pending(id: UUID(), planId: plan.id, target: plan.expectedTarget.fingerprint,
                                datasetId: plan.datasetId, scope: plan.scope, sync: plan.operation.isSync)
        try savePending(operation)
        let decisions: [WebDavDatasetApply.Decision] = plan.conflicts.compactMap { conflict in
            choices[conflict.id].map { .init(conflictId: conflict.id, choice: $0) }
        }
        do {
            let reply = try await service.datasetApply(.init(planId: plan.id, operationId: operation.id,
                confirmedScope: plan.scope, decisions: decisions))
            try accept(reply, operation: operation, dataset: plan.datasetId, current: current)
        } catch {
            if current == epoch, Self.definitive(error) { try savePending(nil) }
            throw error
        }
    }

    private func savePending(_ item: Pending?) throws {
        guard let pendingKey else { throw Issue.changed }
        if let item {
            defaults.set(try JSONEncoder().encode(item), forKey: pendingKey)
        } else { defaults.removeObject(forKey: pendingKey) }
        pending = item
    }

    private func accept(_ reply: WebDavDatasetReceipt, operation: Pending?, dataset: UUID?, current: UUID) throws {
        guard current == epoch, available else { return }
        if let operation {
            guard reply.operationId == operation.id, reply.planId == operation.planId else { throw Issue.badReceipt }
        }
        localHistory = nil
        receipt = reply
        status = nil
        automaticPendingConflicts = reply.remaining.conflicts
        if reply.status.needsLookup {
            autoPaused = true
        } else if operation != nil {
            try savePending(nil)
            autoPaused = false
        }
        if reply.local == "applied" {
            if let operation, !reply.status.needsLookup {
                saveLatestApplied(.init(target: operation.target, id: operation.id))
            }
            onLocalChange?()
        }
        if let operation, operation.sync, [.completed, .partial].contains(reply.status),
           let dataset, let target = config?.expectedTarget, target.fingerprint == operation.target {
            automaticNeedsDeletionReview = false
            let wasAutomatic = autoEnabled && joined
            saveEnrollment(.init(target: operation.target, dataset: dataset, scope: operation.scope,
                                 automatic: wasAutomatic))
        }
        if let code = reply.error { error = Issue.message(code) }
    }

    func lookup(_ id: UUID) async {
        guard canLookup, let (service, current) = begin() else { return }
        defer { finish(current) }
        await lookup(id, using: service, current: current)
    }

    private func lookup(_ id: UUID, using service: any WebDavDatasetService, current: UUID) async {
        let operation = pending.flatMap { $0.id == id ? $0 : nil }
        guard operation?.isUndo != true else { return }
        do {
            let reply = try await service.datasetOperation(id)
            guard current == epoch, available else { return }
            guard reply.operationId == id else { throw Issue.badReceipt }
            try accept(reply, operation: operation, dataset: operation?.datasetId, current: current)
        } catch let failure as DaemonError where failure.status == 404 && operation != nil {
            guard current == epoch, available else { return }
            // A 404 is safe to release only on the same saved target and
            // for the V2 error that identifies an absent operation record.
            if failure.code == "operation_not_found", operation?.target == config?.expectedTarget.fingerprint {
                try? savePending(nil)
                autoPaused = false
                error = L("服务未找到这次操作。请重新预览后再提交。")
            } else { report(failure, current: current) }
        } catch { report(error, current: current) }
    }

    func loadLocalHistory(limit: Int? = nil) async {
        guard isLocal, canAct, let target = config?.expectedTarget,
              let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            try await verify(target, service: service, current: current)
            let result = try await service.datasetLocalHistory(limit.map { .init(expectedTarget: target, limit: $0) })
            try await verify(target, service: service, current: current)
            localHistory = result
        } catch { report(error, current: current) }
    }

    func previewLocal(_ entry: WebDavLocalHistory.Entry, replace: Bool) async {
        guard isLocal, canAct, let target = config?.expectedTarget,
              let saved = localHistory?.backups.first(where: { $0.id == entry.id }),
              let (service, current) = begin() else { return }
        defer { finish(current) }
        let scope = selectedScope.filter(saved.scope.contains)
        guard !scope.isEmpty else { return }
        do {
            let plan = try await makePlan(replace ? .restoreReplaceScope : .restoreMerge,
                                          target: target, scope: scope, downloadId: saved.id,
                                          using: service, current: current)
            preview = .init(plan: plan, localVersion: saved)
        } catch { report(error, current: current) }
    }

    func loadBackups() async {
        guard canAct, let target = config?.expectedTarget, let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            try await verify(target, service: service, current: current)
            let entries = try await service.datasetBackups()
            try await verify(target, service: service, current: current)
            backups = entries.backups
        } catch { report(error, current: current) }
    }

    func getBackup(id: UUID) async {
        guard canAct,
              let target = config?.expectedTarget, let (service, current) = begin() else { return }
        defer { finish(current) }
        download = nil
        do {
            try await verify(target, service: service, current: current)
            let fetched = try await service.datasetDownload(.init(expectedTarget: target, backupId: id))
            guard current == epoch, available else { return }
            download = fetched
        } catch { report(error, current: current) }
    }

    private func saveLatestApplied(_ operation: AppliedOperation?) {
        guard let latestAppliedKey else { return }
        if let operation, let bytes = try? JSONEncoder().encode(operation) {
            defaults.set(bytes, forKey: latestAppliedKey)
        } else { defaults.removeObject(forKey: latestAppliedKey) }
        latestApplied = operation
    }

    func prepareUndo() {
        guard canUndo, let target = config?.expectedTarget, let latestApplied else { return }
        undoConfirmation = .init(target: target, id: latestApplied.id)
    }

    func confirmUndo(_ confirmation: UndoConfirmation) async {
        guard undoConfirmation?.id == confirmation.id, latestApplied?.id == confirmation.id,
              config?.expectedTarget == confirmation.target, pending == nil,
              let (service, current) = begin() else { return }
        undoConfirmation = nil
        defer { finish(current) }
        do {
            try await verify(confirmation.target, service: service, current: current)
            let operation = Pending(id: confirmation.id, planId: nil, target: confirmation.target.fingerprint,
                                    scope: [], sync: false)
            try savePending(operation)
            try await undo(operation, target: confirmation.target, using: service, current: current)
        } catch { report(error, current: current) }
    }

    func retryUndo() async {
        guard let operation = pending, operation.isUndo, let target = config?.expectedTarget,
              operation.target == target.fingerprint, let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            try await verify(target, service: service, current: current)
            try await undo(operation, target: target, using: service, current: current)
        } catch { report(error, current: current) }
    }

    private func undo(_ operation: Pending, target: WebDavDatasetTarget,
                      using service: any WebDavDatasetService, current: UUID) async throws {
        do {
            let reply = try await service.datasetUndo(.init(expectedTarget: target, operationId: operation.id))
            guard current == epoch, available else { return }
            guard reply.operationId == operation.id, reply.undone else { throw Issue.badReceipt }
            try savePending(nil)
            saveLatestApplied(nil)
            disableAutomatic()
            receipt = nil
            status = nil
            notice = L("已撤销最近一次本机应用。")
            onLocalChange?()
        } catch {
            if current == epoch, Self.definitive(error) {
                try savePending(nil)
                if ["plan_stale", "operation_not_found"].contains((error as? DaemonError)?.code ?? "") {
                    saveLatestApplied(nil)
                }
            }
            throw error
        }
    }

    private func saveEnrollment(_ value: Enrollment) {
        guard let enrollmentKey, let bytes = try? JSONEncoder().encode(value) else { return }
        defaults.set(bytes, forKey: enrollmentKey)
        enrollment = value
    }

    private func disableAutomatic() {
        automaticNeedsDeletionReview = false
        automaticPendingConflicts = 0
        guard var enrollment, enrollment.automatic else { return }
        enrollment.automatic = false
        saveEnrollment(enrollment)
        onScheduleChange?()
    }

    func setAutomatic(_ enabled: Bool) async {
        guard canToggleAuto, let target = config?.expectedTarget else { return }
        if !enabled { disableAutomatic(); return }
        guard !automaticNeedsDeletionReview,
              let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            try await verify(target, service: service, current: current)
            guard var enrollment, enrollment.target == target.fingerprint,
                  enrollment.scope == selectedScope else { return }
            enrollment.automatic = true
            autoPaused = false
            saveEnrollment(enrollment)
        } catch { report(error, current: current) }
    }

    func syncNow() async {
        guard canPreviewSync, let target = config?.expectedTarget,
              let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            let plan = try await makePlan(primaryAction, target: target, scope: selectedScope,
                                          using: service, current: current)
            guard current == epoch, available else { return }
            if !plan.changes.hasWork && !plan.changes.pending.hasItems {
                receipt = nil
                automaticPendingConflicts = 0
                notice = L("已是最新，无待同步变更。")
                try await readStatus(target, using: service, current: current)
            } else if joined && plan.operation == .sync && plan.changes.deletions == 0
                && plan.conflicts.isEmpty && plan.changes.pending.needsCredentials == 0
                && plan.changes.pending.needsConfirmation == 0 {
                try await apply(plan, choices: [:], using: service, current: current)
            } else {
                preview = .init(plan: plan)
            }
        } catch { report(error, current: current) }
    }

    func runAutomatic() async {
        guard autoReady, let target = config?.expectedTarget,
              let (service, current) = begin() else { return }
        defer { finish(current) }
        do {
            let plan = try await makePlan(.sync, target: target, scope: selectedScope,
                                          using: service, current: current)
            guard autoEnabled else { return }
            if plan.changes.deletions > 0 {
                receipt = nil
                automaticNeedsDeletionReview = true
                automaticPendingConflicts = plan.changes.pending.conflicts
            } else if plan.changes.hasWork {
                try await apply(plan, choices: [:], using: service, current: current)
            } else {
                receipt = nil
                notice = plan.changes.pending.hasItems
                    ? L("自动检查完成。仍有项目待处理。") : L("自动检查完成，无变更。")
                try await readStatus(target, using: service, current: current)
                if current == epoch, autoEnabled {
                    automaticPendingConflicts = plan.changes.pending.conflicts
                }
            }
        } catch { report(error, current: current) }
    }

    private static func definitive(_ error: any Error) -> Bool {
        guard let daemon = error as? DaemonError, daemon.kind == .response,
              let status = daemon.status, (400..<500).contains(status) else { return false }
        // An instance transition can be detected by the broker after forwarding.
        // Keep the operation ID unless the V2 daemon explicitly rejected it.
        return ["local_backup_failed", "invalid_request", "access_denied", "operation_not_found", "unsupported",
                "target_changed", "remote_missing", "remote_changed", "plan_expired", "plan_stale",
                "operation_id_reused", "locked", "needs_credentials", "package_too_large",
                "authentication_failed", "invalid_package", "conditional_write_unsupported"].contains(daemon.code ?? "")
    }

    private func report(_ failure: any Error, current: UUID) {
        guard current == epoch, !(failure is CancellationError) else { return }
        if (failure as? Issue) == .targetChanged
            || ["target_changed", "remote_missing"].contains((failure as? DaemonError)?.code ?? "") {
            disableAutomatic()
        }
        if pending != nil {
            autoPaused = true
            error = L("结果待确认。请回查原操作编号。")
        } else if let issue = failure as? Issue {
            error = issue.localizedDescription
        } else if let code = (failure as? DaemonError)?.code {
            error = Issue.message(code)
        } else {
            error = L("无法读取 WebDAV V2 服务。请检查服务连接后重试。")
        }
    }

    enum Issue: LocalizedError {
        case changed, targetChanged, badReceipt

        var errorDescription: String? {
            switch self {
            case .changed: L("服务已变化，请刷新。")
            case .targetChanged: L("已保存的 WebDAV 目标已变化。请刷新并重新确认。")
            case .badReceipt: L("回执与提交的操作编号不一致。")
            }
        }

        static func message(_ code: String) -> String {
            switch code {
            case "locked": L("凭据库已锁定。请解锁后重试。")
            case "needs_credentials": L("缺少可用凭据。请核对口令和待补录项。")
            case "local_backup_failed": L("本机备份失败，同步已停止。请检查磁盘空间和目录权限后重试。")
            case "plan_expired", "plan_stale", "remote_changed":
                L("预览已过期或数据已变化。请重新预览并选择。")
            case "target_changed", "remote_missing":
                L("已保存的 WebDAV 目标已变化。请刷新并重新确认。")
            case "authentication_failed":
                L("无法验证 WebDAV 登录或同步口令。")
            case "migration_required":
                L("目标包含旧版备份。请使用独立的 V2 路径，再选择旧版备份合并恢复。")
            case "conditional_write_unsupported":
                L("WebDAV 服务不支持条件写入。无法提交同步变更。")
            case "unsupported":
                L("服务不支持此操作。读取备份历史失败时，可输入已知的备份 ID。")
            default: L("WebDAV V2 操作未完成（\(code)）。")
            }
        }
    }
}
