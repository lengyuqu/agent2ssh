import Foundation
import os

public struct Download: Sendable {
    private let progress: @Sendable (Int64) -> Void

    public init(progress: @escaping @Sendable (Int64) -> Void = { _ in }) {
        self.progress = progress
    }

    public func fetch(_ url: URL, limit: Int64) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let delegate = Transfer(url: url, limit: limit, progress: progress)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.result.withLock {
                    $0.continuation = continuation
                    task.resume()
                    if $0.cancelled { task.cancel() }
                }
            }
        } onCancel: {
            // Cancellation may precede continuation registration. Always let
            // resume start delivery, and synchronize the two on the delegate.
            delegate.result.withLock {
                $0.cancelled = true
                if $0.continuation != nil { task.cancel() }
            }
        }
    }
}

private final class Transfer: NSObject, URLSessionDownloadDelegate, Sendable {
    struct ResultState {
        var continuation: CheckedContinuation<URL, Error>?
        var result: Result<URL, Error>?
        var cancelled = false
    }

    let result = OSAllocatedUnfairLock(initialState: ResultState())
    private let url: URL
    private let limit: Int64
    private let progress: @Sendable (Int64) -> Void

    init(url: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.url = url
        self.limit = limit
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            result.withLock { $0.result = .failure(UpdateFailure.invalid) }
            downloadTask.cancel()
        } else {
            progress(totalBytesWritten)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let response = downloadTask.response as? HTTPURLResponse
        let local = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        result.withLock { state in
            guard state.result == nil, !state.cancelled else { return }
            state.result = Result {
                guard response?.statusCode == 200, response?.url == url else { throw UpdateFailure.network }
                try FileManager.default.moveItem(at: location, to: local)
                return local
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        result.withLock { state in
            let outcome = state.result ?? .failure(error ?? UpdateFailure.network)
            state.result = nil
            if state.cancelled {
                if let file = try? outcome.get() { try? FileManager.default.removeItem(at: file) }
                state.continuation?.resume(throwing: CancellationError())
            } else {
                state.continuation?.resume(with: outcome)
            }
            state.continuation = nil
        }
    }
}

public struct Offer: Sendable {
    public let manifest: Manifest
    public let signed: Data
    public let feed: Feed

    public static func check(_ app: URL) async throws -> Offer? {
        let installed = try Release(app)
        let feed = try Feed(app, release: installed)
        let file = try await Download().fetch(feed.url, limit: 256 * 1024)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let manifest = try Manifest.verify(data, key: feed.key)
        guard try manifest.release.newer(than: installed) else { return nil }
        return Offer(manifest: manifest, signed: data, feed: feed)
    }
}

public final class StagedUpdate: Sendable {
    public let directory: URL

    public init(_ offer: Offer, archive: URL, app: URL) throws {
        directory = app.deletingLastPathComponent().appending(path: ".agent2ssh-update-" + UUID().uuidString)
        try Application.destination(app)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            try offer.manifest.verify(archive)
            try Task.checkCancellation()
            let candidate = try Application.unpack(archive, into: directory)
            try Task.checkCancellation()
            let current = try Release(app)
            guard try offer.manifest.release.newer(than: current),
                  try Application.validate(app, expected: current, feed: offer.feed)
                    == Application.validate(candidate, expected: offer.manifest.release, feed: offer.feed)
            else { throw UpdateFailure.invalid }
            try offer.signed.write(to: directory.appending(path: "native-update.json"))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    public func discard() {
        try? FileManager.default.removeItem(at: directory)
    }
}
