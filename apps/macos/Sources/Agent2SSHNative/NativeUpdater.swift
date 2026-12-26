import AppKit
import NativeUpdateKit
import Observation

@MainActor @Observable
final class NativeUpdater {
    static let shared = NativeUpdater()
    typealias QuitRequest = @MainActor (@escaping @MainActor (Bool) -> Void) -> Void

    enum State: Equatable {
        case idle, checking, current, available, downloading, verifying, ready, quitting, cancelled
        case failed(UpdateFailure)
    }

    private(set) var state = State.idle
    private(set) var offer: Offer?
    private(set) var received: Int64 = 0
    private(set) var restartResult = ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_UPDATE_RESULT"]
    private let app: URL
    private let defaults: UserDefaults
    private let preference = "nativeUpdate.automatic"
    private var started = false
    private var requestQuit: QuitRequest?
    private(set) var work: Task<Void, Never>?
    private var staged: StagedUpdate?
    private var installer: Process?

    var automatic: Bool {
        didSet { defaults.set(automatic, forKey: preference) }
    }

    init(app: URL = Bundle.main.bundleURL, defaults: UserDefaults = .standard) {
        self.app = app
        self.defaults = defaults
        automatic = defaults.bool(forKey: preference)
    }

    func start(requestQuit: QuitRequest? = nil) {
        if let requestQuit { self.requestQuit = requestQuit }
        guard !started else { return }
        started = true
        if automatic { check() }
    }

    func check() {
        guard work == nil, staged == nil else { return }
        offer = nil
        restartResult = nil
        state = .checking
        work = Task {
            defer { work = nil }
            do {
                let update = try await Offer.check(app)
                try Task.checkCancellation()
                offer = update
                state = update == nil ? .current : .available
            } catch {
                fail(error)
            }
        }
    }

    func download() {
        guard work == nil, staged == nil, let offer else { return }
        state = .downloading
        received = 0
        work = Task {
            defer { work = nil }
            do {
                let file = try await Download { [weak self = self] bytes in
                    Task { @MainActor in
                        guard let self, self.state == .downloading else { return }
                        self.received = bytes
                    }
                }.fetch(offer.feed.archiveURL(offer.manifest), limit: offer.manifest.size)
                defer { try? FileManager.default.removeItem(at: file) }
                try Task.checkCancellation()
                state = .verifying
                let target = app
                let validation = Task.detached(priority: .userInitiated) {
                    try StagedUpdate(offer, archive: file, app: target)
                }
                let result = try await withTaskCancellationHandler {
                    try await validation.value
                } onCancel: {
                    validation.cancel()
                }
                if Task.isCancelled {
                    result.discard()
                    throw CancellationError()
                }
                staged = result
                state = .ready
            } catch {
                fail(error)
            }
        }
    }

    func cancel() {
        guard state != .quitting else { return }
        work?.cancel()
        staged?.discard()
        staged = nil
        state = .cancelled
    }

    private func fail(_ error: Error) {
        if Task.isCancelled {
            state = .cancelled
        } else if let reason = error as? UpdateFailure {
            state = .failed(reason)
        } else {
            state = .failed(error is URLError ? .network : .invalid)
        }
    }

    func install() {
        guard state == .ready, let staged else { return }
        let process = Process()
        let gate = Pipe()
        process.standardInput = gate
        process.executableURL = app.appending(path: Application.installer)
        process.arguments = [String(getpid()), app.path, staged.directory.path]
        do {
            try Application.destination(app)
            try process.run()
        } catch {
            fail(error is UpdateFailure ? error : UpdateFailure.installer)
            staged.discard()
            self.staged = nil
            return
        }
        installer = process
        state = .quitting
        let complete: @MainActor (Bool) -> Void = { [weak self] allowed in
            guard let self, installer === process else { return }
            if allowed {
                let permit = staged.directory.appending(path: "approved")
                guard FileManager.default.createFile(atPath: permit.path, contents: Data()) else { return }
            } else {
                state = .ready
            }
            installer = nil
            try? gate.fileHandleForWriting.close()
        }
        if let requestQuit {
            requestQuit(complete)
        } else {
            // The standalone app has a synchronous veto. F83 supplies the async
            // completion above and calls it only after its final shutdown checks.
            let observer = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: nil
            ) { _ in MainActor.assumeIsolated { complete(true) } }
            NSApp.terminate(nil)
            NotificationCenter.default.removeObserver(observer)
            complete(false)
        }
    }
}
