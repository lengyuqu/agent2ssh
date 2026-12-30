import CoreServices
import Foundation

/// One stream per visible drawer. File events cover in-place rewrites as well
/// as directory entries. Coalesce build output without polling an idle Mac.
enum LocalDirectoryObservation {
    private final class Listener: Sendable {
        let path: String
        let changes: AsyncStream<Void>.Continuation
        init(_ path: String, _ changes: AsyncStream<Void>.Continuation) {
            self.path = path
            self.changes = changes
        }
    }

    // C callbacks may run on the stream's queue. Create them outside MainActor
    // and hand only immutable data and the thread-safe continuation to them.
    private static func makeStream(_ listener: Listener) -> FSEventStreamRef? {
        var context = FSEventStreamContext(version: 0,
            info: Unmanaged.passUnretained(listener).toOpaque(),
            retain: { raw in
                guard let raw else { return nil }
                _ = Unmanaged<Listener>.fromOpaque(raw).retain()
                return raw
            }, release: { raw in
                if let raw { Unmanaged<Listener>.fromOpaque(raw).release() }
            }, copyDescription: nil)
        return FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let listener = Unmanaged<Listener>.fromOpaque(info).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for i in 0..<count {
                let name = String(cString: names[i])
                if name == listener.path || FilePath.parent(name) == listener.path ||
                    flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                    listener.changes.yield(())
                    break
                }
            }
        }, &context, [listener.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
           0.25, UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
    }

    @MainActor static func watch(_ files: TerminalFiles, path: String) async {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // LocalFiles.list already uses realpath. Foundation may shorten this to
        // /tmp while FSEvents always returns the physical /private/tmp prefix.
        guard let stream = makeStream(Listener(path, continuation)) else { return }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "agent2ssh.local-directory", qos: .utility))
        let started = FSEventStreamStart(stream)
        defer {
            if started { FSEventStreamStop(stream) }
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        guard started else { return }
        // Closes the gap between the initial read and registering the stream.
        continuation.yield(())
        for await _ in changes {
            // Let editors finish atomic saves and allow a newly registered
            // stream to catch writes concurrent with its first directory read.
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            while files.local.loading || files.running || files.localPeer?.files.directoryPreview != nil {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            }
            guard !Task.isCancelled, files.local.path.utf8.elementsEqual(path.utf8) else { return }
            if files.local.error == nil && !files.local.hasPathDraft { files.refresh(.local) }
        }
    }
}
