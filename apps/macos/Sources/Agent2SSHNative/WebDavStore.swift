import Foundation
import Observation

/// Schedule the daemon-backed dataset sync for the local installation.
@MainActor @Observable
final class WebDavStore {
    let dataset: WebDavDatasetStore
    private(set) var epoch = UUID()
    var supportsWebDAV: Bool { dataset.supported }
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var intervalTask: Task<Void, Never>?
    @ObservationIgnored private var due = false

    init(autoBackupDefaults: UserDefaults = .standard,
         sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
        dataset = WebDavDatasetStore(defaults: autoBackupDefaults)
        dataset.onScheduleChange = { [weak self] in self?.schedule() }
    }

    deinit {
        debounceTask?.cancel()
        intervalTask?.cancel()
    }

    func bindDataset(_ service: (any WebDavDatasetService)?, revision: UUID?, identity: String?,
                     isLocal: Bool, available: (@MainActor () -> Bool)? = nil) {
        dataset.bind(service, revision: revision, identity: identity, isLocal: isLocal, available: available)
        schedule()
    }

    func reset() {
        epoch = UUID()
        dataset.reset(preserveDraft: true)
        schedule()
    }

    func loadIfNeeded() async { await dataset.loadIfNeeded() }

    static let changeCapability = "webdav.local_changes.v1"

    func noteLocalChange(_ event: DaemonEvent) {
        guard event.eventType == "webdav_local_changed", dataset.autoEnabled,
              let kinds = event.data?.kinds,
              dataset.selectedScope.contains(where: { kinds.contains($0.rawValue) }) else { return }
        noteAutoBackupChange()
    }

    func noteAutoBackupChange() {
        guard dataset.autoEnabled else { return }
        due = false
        debounceTask?.cancel()
        let sleep = self.sleep
        debounceTask = Task { [weak self] in
            do { try await sleep(.seconds(2)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            self.due = true
            await self.runIfReady()
        }
    }

    private func runIfReady() async {
        guard due, dataset.autoReady else { return }
        due = false
        await dataset.runAutomatic()
    }

    func resumeLocalService() async {
        await dataset.loadIfNeeded()
        await runIfReady()
    }

    private func schedule() {
        guard dataset.autoEnabled else {
            intervalTask?.cancel()
            debounceTask?.cancel()
            intervalTask = nil
            debounceTask = nil
            due = false
            return
        }
        if intervalTask == nil {
            let sleep = self.sleep
            intervalTask = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        try await sleep(.seconds(600))
                        guard !Task.isCancelled, let self else { return }
                        // Retry a blocked check without moving an edit's deadline.
                        if self.due { self.schedule() }
                        else if self.debounceTask == nil { self.noteAutoBackupChange() }
                    }
                } catch { return }
            }
            noteAutoBackupChange()
        } else if due && dataset.autoReady {
            // A preview, edit or earlier sync finished after the quiet window.
            Task { [weak self] in await self?.runIfReady() }
        }
    }
}
