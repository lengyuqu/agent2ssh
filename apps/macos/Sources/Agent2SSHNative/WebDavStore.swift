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
    @ObservationIgnored private var queued = false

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

    func noteAutoBackupChange() {
        guard dataset.autoEnabled else { return }
        queued = true
        debounceTask?.cancel()
        debounceTask = nil
        schedule()
    }

    private func schedule() {
        guard dataset.autoEnabled else {
            intervalTask?.cancel()
            debounceTask?.cancel()
            intervalTask = nil
            debounceTask = nil
            queued = false
            return
        }
        let sleep = self.sleep
        if intervalTask == nil {
            queued = true
            intervalTask = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        try await sleep(.seconds(600))
                        guard !Task.isCancelled, let self else { return }
                        self.noteAutoBackupChange()
                    }
                } catch { return }
            }
        }
        guard queued, debounceTask == nil, dataset.autoReady else { return }
        debounceTask = Task { [weak self] in
            do { try await sleep(.seconds(2)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            guard self.queued, self.dataset.autoReady else { return }
            self.queued = false
            await self.dataset.runAutomatic()
        }
    }
}
