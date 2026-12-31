import Foundation
import Observation

struct HostContextProfileDraft {
    private(set) var base: HostContextProfile
    var sudo: HostContextPrivilege
    var su: HostContextPrivilege

    init(_ profile: HostContextProfile) {
        base = profile
        sudo = profile.sudo
        su = profile.su
    }

    var patch: HostContextProfileWrite.Patch {
        .init(sudo: sudo == base.sudo ? nil : sudo, su: su == base.su ? nil : su)
    }
    var dirty: Bool { patch.sudo != nil || patch.su != nil }

    mutating func adoptRevision(_ latest: HostContextProfile) {
        let changes = patch
        self = .init(latest)
        sudo = changes.sudo ?? latest.sudo
        su = changes.su ?? latest.su
    }
}

struct HostContextMemoryDraft {
    var entry: HostContextEntry?
    var content: HostContextContent

    init(_ entry: HostContextEntry? = nil) {
        self.entry = entry
        content = entry?.content ?? .init()
    }

    var dirty: Bool { content != (entry?.content ?? .init()) }

    mutating func adoptRevision(_ latest: HostContextEntry) {
        guard let original = entry?.content else { return }
        let changes = content
        self = .init(latest)
        if changes.title != original.title { content.title = changes.title }
        if changes.body != original.body { content.body = changes.body }
        if changes.category != original.category { content.category = changes.category }
        if changes.tags != original.tags { content.tags = changes.tags }
    }
}

@MainActor @Observable
final class HostContextModel {
    let host: String
    let api: HostContextAPI

    struct PendingWrite {
        let operation: HostContextReceipt.Operation
        let requestId: String
    }

    private(set) var info: HostContextInfo?
    private(set) var issue: HostContextIssue?
    private(set) var working = false
    private(set) var pending: PendingWrite?
    private(set) var bindingChanged = false
    private(set) var routeReview: HostContextRouteReview?
    private(set) var changeCount = 0
    @ObservationIgnored private var syncRefreshTab: HostContextTab?

    var profileDraft: HostContextProfileDraft?
    private(set) var currentProfile: HostContextProfile?

    var query = ""
    var includeArchived = false
    private(set) var found: [HostContextEntrySummary]?
    private var searchCursor: String?
    private var loadedQuery = ""
    private var loadedArchived = false
    var nextSearch: String? {
        query == loadedQuery && includeArchived == loadedArchived ? searchCursor : nil
    }
    var draft: HostContextMemoryDraft?
    private(set) var currentEntry: HostContextEntry?
    private(set) var history: [HostContextEntrySummary]?
    private(set) var nextHistory: String?
    private(set) var historical: HostContextEntry?

    init(host: String, api: HostContextAPI) {
        self.host = host
        self.api = api
    }

    var dirty: Bool { profileDraft?.dirty == true || draft?.dirty == true }
    var binding: String? {
        guard !bindingChanged, let binding = info?.binding, !binding.isEmpty else { return nil }
        return binding
    }
    var suspended: Bool {
        [issue, info?.profileError, info?.memoryError].contains { $0?.code == "binding_suspended" }
    }
    var canWrite: Bool { binding != nil && !suspended && pending == nil && !working }

    func load(_ tab: HostContextTab) async {
        await perform {
            if info == nil { try await reloadInfo() }
            if tab == .memory && found == nil { try await searchPage(cursor: nil) }
        }
    }

    func refresh(_ tab: HostContextTab) async {
        guard pending == nil else { return }
        await perform {
            try await reloadInfo()
            if tab == .memory { try await refreshMemory(search: true) }
        }
    }

    private func refreshMemory(search: Bool) async throws {
        if search { try await searchPage(cursor: nil) }
        else {
            found = nil
            searchCursor = nil
        }
        guard let binding, let entry = draft?.entry else { return }
        let latest = try await latestEntry(entry.entryId, binding: binding)
        if latest.revision == entry.revision {
            currentEntry = nil
        } else if draft?.dirty == true {
            currentEntry = latest
            history = nil
            nextHistory = nil
            historical = nil
        } else {
            setDraft(.init(latest))
        }
    }

    func refreshAfterSync(_ tab: HostContextTab) async {
        syncRefreshTab = tab
        await runPendingSyncRefresh()
    }

    private func runPendingSyncRefresh() async {
        guard let tab = syncRefreshTab, !working, pending == nil, !bindingChanged else { return }
        syncRefreshTab = nil
        // Keep all locally edited fields and reconcile them against current
        // daemon revisions using the same path as the explicit Refresh button.
        await perform {
            try await reloadInfo()
            try await refreshMemory(search: tab == .memory)
        }
    }

    func search(more: Bool = false) async {
        let cursor = more ? nextSearch : nil
        guard !more || cursor != nil else { return }
        await perform { try await searchPage(cursor: cursor) }
    }

    private func searchPage(cursor: String?) async throws {
        guard let binding else { return }
        let requestedQuery = query
        let requestedArchived = includeArchived
        if cursor == nil {
            found = nil
            searchCursor = nil
        }
        let page = try await api.search(host, binding: binding, query: requestedQuery,
                                        archived: requestedArchived, cursor: cursor)
        try Task.checkCancellation()
        found = cursor == nil ? page.entries : (found ?? []) + page.entries
        searchCursor = page.nextCursor
        loadedQuery = requestedQuery
        loadedArchived = requestedArchived
    }

    private func reloadInfo(adoptingRoute: Bool = false) async throws {
        let updated = try await api.info(host)
        try Task.checkCancellation()
        guard updated.host == host else { throw HostContextIssue(code: "binding_conflict") }
        if let prior = info, !prior.binding.isEmpty, !updated.binding.isEmpty,
           prior.binding != updated.binding, !adoptingRoute {
            bindingChanged = true
            throw HostContextIssue(code: "binding_conflict")
        }
        info = updated
        if let latest = updated.profile {
            if profileDraft?.dirty == true {
                currentProfile = profileDraft?.base.revision == latest.revision ? nil : latest
            } else {
                profileDraft = .init(latest)
                currentProfile = nil
            }
        }
    }

    func adoptProfileRevision() {
        if let currentProfile { profileDraft?.adoptRevision(currentProfile) }
        currentProfile = nil
        issue = nil
    }

    func discardProfile() {
        if let latest = currentProfile ?? info?.profile {
            profileDraft = .init(latest)
        }
        currentProfile = nil
        issue = nil
    }

    func saveProfile() async {
        guard canWrite, let binding, let profileDraft, profileDraft.dirty, currentProfile == nil else { return }
        let write = PendingWrite(operation: .profilePatch, requestId: UUID().uuidString)
        await perform(write: write) {
            let result = try await api.patch(.init(host: host, binding: binding,
                expectedRevision: profileDraft.base.revision, requestId: write.requestId, patch: profileDraft.patch))
            try verify(result.receipt, write: write)
            self.profileDraft = .init(result.profile)
            changeCount += 1
            try await reloadInfo()
        }
    }

    func open(_ entryId: String) async {
        guard draft?.dirty != true, let binding else { return }
        await perform {
            let entry = try await latestEntry(entryId, binding: binding)
            setDraft(.init(entry))
        }
    }

    func newEntry() {
        guard draft?.dirty != true else { return }
        setDraft(.init())
    }

    func discardEntry() {
        setDraft(currentEntry.map(HostContextMemoryDraft.init))
    }

    private func setDraft(_ next: HostContextMemoryDraft?) {
        draft = next
        currentEntry = nil
        history = nil
        nextHistory = nil
        historical = nil
    }

    func loadCurrentEntry() async {
        guard let binding, let entry = draft?.entry else { return }
        await perform {
            currentEntry = try await latestEntry(entry.entryId, binding: binding)
        }
    }

    private func latestEntry(_ entryId: String, binding: String) async throws -> HostContextEntry {
        let entry = try await api.read(host, binding: binding, entryId: entryId)
        try Task.checkCancellation()
        guard entry.entryId == entryId else { throw HostContextIssue(code: "data_unavailable") }
        return entry
    }

    func adoptEntryRevision() {
        guard let currentEntry, currentEntry.entryId == draft?.entry?.entryId else { return }
        draft?.adoptRevision(currentEntry)
        self.currentEntry = nil
        issue = nil
    }

    func readHistory(more: Bool = false) async {
        guard let binding, let entry = draft?.entry else { return }
        let cursor = more ? nextHistory : nil
        await perform {
            let page = try await api.history(host, binding: binding, entryId: entry.entryId, cursor: cursor)
            guard page.entryId == entry.entryId else { throw HostContextIssue(code: "data_unavailable") }
            history = cursor == nil ? page.revisions : (history ?? []) + page.revisions
            nextHistory = page.nextCursor
        }
    }

    func readVersion(_ revision: String) async {
        guard let binding, let entry = draft?.entry else { return }
        await perform {
            let value = try await api.read(host, binding: binding, entryId: entry.entryId, revision: revision)
            guard value.entryId == entry.entryId, value.revision == revision else {
                throw HostContextIssue(code: "data_unavailable")
            }
            historical = value
        }
    }

    func writeMemory(_ action: HostContextMemoryWrite.Action) async {
        guard canWrite, let binding, let draft, currentEntry == nil else { return }
        if action == .create || action == .replace {
            guard draft.content.isValid else { return }
        }
        if action != .create {
            guard let entry = draft.entry, !entry.pinned, !entry.archived || action == .restore else { return }
        }
        if action == .restore, historical == nil { return }
        let write = PendingWrite(operation: .memoryWrite, requestId: UUID().uuidString)
        let request = HostContextMemoryWrite(action: action, host: host, binding: binding,
            requestId: write.requestId, entry: draft.entry, content: draft.content, restoreRevision: historical?.revision)
        await perform(write: write) {
            let receipt = try await api.write(request)
            try verify(receipt, write: write)
            await acceptMemory(receipt, binding: binding)
        }
    }

    func togglePin() async {
        guard canWrite, let binding, let entry = draft?.entry, !entry.archived,
              draft?.dirty != true, currentEntry == nil else { return }
        let write = PendingWrite(operation: .memoryWrite, requestId: UUID().uuidString)
        await perform(write: write) {
            let receipt = try await api.pin(host, binding: binding, entry: entry, requestId: write.requestId)
            try verify(receipt, write: write)
            await acceptMemory(receipt, binding: binding)
        }
    }

    private func acceptMemory(_ receipt: HostContextReceipt, binding: String) async {
        changeCount += 1
        setDraft(nil)
        do {
            if let entryId = receipt.entryId {
                let entry = try await latestEntry(entryId, binding: binding)
                setDraft(.init(entry))
            }
            try await searchPage(cursor: nil)
        } catch {
            issue = asIssue(error)
        }
    }

    private func verify(_ receipt: HostContextReceipt, write: PendingWrite) throws {
        guard receipt.operation == write.operation, receipt.requestId == write.requestId,
              !receipt.revision.isEmpty, write.operation != .memoryWrite || receipt.entryId?.isEmpty == false else {
            throw HostContextIssue(code: "result_unknown")
        }
    }

    func lookupReceipt() async {
        guard let pending else { return }
        await perform {
            let receipt = try await api.receipt(host, operation: pending.operation, requestId: pending.requestId)
            try verify(receipt, write: pending)
            self.pending = nil
            if pending.operation == .profilePatch {
                profileDraft = nil
                changeCount += 1
                try await reloadInfo()
            } else if let binding {
                await acceptMemory(receipt, binding: binding)
            }
        }
    }

    func prepareRouteReview() async {
        guard pending == nil, suspended else { return }
        await perform {
            let review = try await api.review(host)
            guard review.host == host, review.route.profiles.first?.name == host else {
                throw HostContextIssue(code: "data_unavailable")
            }
            routeReview = review
        }
    }

    func confirmRoute(_ tab: HostContextTab) async {
        guard pending == nil, let routeReview else { return }
        self.routeReview = nil
        await perform {
            do {
                try await api.confirm(routeReview)
            } catch let failure as HostContextIssue where failure.code == "result_unknown" {
                throw HostContextIssue(code: "route_result_unknown")
            }
            changeCount += 1
            try await reloadInfo(adoptingRoute: !dirty)
            if tab == .memory { try await searchPage(cursor: nil) }
        }
    }

    func dismissRouteReview() { routeReview = nil }

    private func perform(write: PendingWrite? = nil, _ operation: () async throws -> Void) async {
        guard !working, !bindingChanged, !Task.isCancelled else { return }
        working = true
        let wasSuspended = suspended
        issue = nil
        defer {
            working = false
            if syncRefreshTab != nil, pending == nil, !bindingChanged {
                Task { [weak self] in await self?.runPendingSyncRefresh() }
            }
        }
        do {
            try await operation()
        } catch {
            guard !(error is CancellationError) else { return }
            let issue = asIssue(error)
            self.issue = issue
            if issue.code == "binding_conflict" || issue.code == "remote_instance_changed" {
                bindingChanged = true
            }
            if issue.code == "result_unknown", let write { pending = write }
        }
        if wasSuspended, info == nil, issue == nil {
            issue = HostContextIssue(code: "binding_suspended")
        }
    }

    private func asIssue(_ error: any Error) -> HostContextIssue {
        (error as? HostContextIssue) ?? .init(code: "data_unavailable")
    }
}
