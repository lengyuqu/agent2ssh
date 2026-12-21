import Darwin
import Foundation
import Observation

/// Why a preview could not show text. Each case is a distinct thing the person
/// can act on, so the view never renders one reason as another — most
/// importantly, "the daemon returned no content" must never read as "empty".
enum FilePreviewFailure: Equatable, Sendable {
    /// The file exists but this process may not read it.
    case noPermission
    /// The path is gone — deleted, renamed or never there.
    case missing
    /// A symlink, device, socket or FIFO. Previewing it would either follow a
    /// link or read something that is not a file.
    case specialFile
    case directory
    /// The terminal that owns the SFTP attachment has gone.
    case disconnected
    /// The daemon did not declare `sftp.terminal.read`.
    case capabilityMissing
    /// The attachment is busy with a transfer on this pane. Serialising is the
    /// only honest answer: opening a second connection to dodge it is exactly
    /// what the contract forbids.
    case busy
    case failed(String)
}

/// What the preview panel shows. `text` is only ever produced from a complete,
/// valid UTF-8 sample — never from a truncated or binary read.
enum FilePreviewContent: Equatable, Sendable {
    case text(String)
    /// A real zero-byte file, or a text file whose content is the empty string.
    case empty
    /// NUL bytes in the sample: binary by the daemon's own rule.
    case binary
    /// Valid bytes that are not UTF-8. The daemon reports this as `binary`;
    /// a local read can tell the two apart and says so.
    case nonUTF8
    /// Larger than the preview cap. Only metadata was transferred.
    case truncated(size: UInt64?)
    case unreadable(FilePreviewFailure)
}

/// One preview request, frozen when it starts. The identity travels with the
/// response so a late answer can never paint over a newer preview.
struct FilePreviewRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let side: FileSide
    let path: String
    let name: String
    let listedSize: UInt64?
    let listedModified: Double?
    /// The daemon instance this preview was requested from.
    let revision: UUID
    /// The terminal whose SFTP attachment answers it; nil for a local read.
    let terminal: UUID?

    var isLocal: Bool { side == .local }
}

/// Bounded local read for the preview. Foundation alone would either follow a
/// symlink or load the whole file; this uses `O_NOFOLLOW` and stops at the cap.
enum LocalPreviewReader {
    /// Mirrors the daemon's rule so both sides classify the same way: a NUL
    /// byte means binary, and so does a sample that is not valid UTF-8.
    static func read(path: String, limit: UInt64) -> FilePreviewContent {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .unreadable(failure(errno)) }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unreadable(.failed(String(cString: strerror(errno)))) }
        switch info.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFDIR: return .unreadable(.directory)
        default: return .unreadable(.specialFile)
        }

        let size = UInt64(max(0, info.st_size))
        // A listing that already says "too large" is answered from metadata:
        // nothing is read, so no content crosses the wire for nothing.
        if size > limit { return .truncated(size: size) }

        var data = Data()
        data.reserveCapacity(Int(min(size, limit)))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var remaining = limit
        while remaining > 0 {
            let want = Int(min(UInt64(buffer.count), remaining))
            let read = Darwin.read(fd, &buffer, want)
            if read < 0 {
                if errno == EINTR { continue }
                return .unreadable(failure(errno))
            }
            if read == 0 { break }
            data.append(contentsOf: buffer[0..<read])
            remaining -= UInt64(read)
        }
        // The file may have grown since `fstat`. One extra byte proves it, and
        // is cheaper than trusting a stale size.
        if remaining == 0 {
            var extra: UInt8 = 0
            if Darwin.read(fd, &extra, 1) > 0 { return .truncated(size: size) }
        }

        if data.isEmpty { return .empty }
        if data.contains(0) { return .binary }
        guard let text = String(data: data, encoding: .utf8) else { return .nonUTF8 }
        return .text(text)
    }

    private static func failure(_ code: Int32) -> FilePreviewFailure {
        switch code {
        case EACCES, EPERM: .noPermission
        case ENOENT, ENOTDIR: .missing
        case ELOOP: .specialFile
        case EISDIR: .directory
        default: .failed(String(cString: strerror(code)))
        }
    }
}

/// Turns the daemon's `read` answer into a display state. Only a complete,
/// non-binary answer that actually carries `content` becomes text.
enum RemotePreviewInterpretation {
    static func interpret(_ result: FileReadResult) -> FilePreviewContent {
        if result.truncated { return .truncated(size: result.size) }
        if result.binary { return .binary }
        guard let content = result.content else {
            // No `content` and neither flag set is not an empty file; the
            // daemon did not send text, and claiming otherwise would be a lie.
            return .unreadable(.failed(L("daemon 返回了元数据但没有内容。")))
        }
        return content.isEmpty ? .empty : .text(content)
    }
}

/// Decides where a preview's bytes come from, before any I/O happens. Pure, so
/// every gate is testable without a daemon or a socket.
enum FilePreviewPlanner {
    static let byteLimit: UInt64 = 1_048_576

    enum Plan: Equatable, Sendable {
        /// Answered from the listing: the file is already known to be too large.
        case metadataOnly(FilePreviewContent)
        case local(path: String)
        case remote(path: String)
        case unavailable(FilePreviewFailure)
    }

    static func plan(side: FileSide, path: String, size: UInt64?, kind: FileEntry.Kind,
                     capabilities: Set<String>, attachmentBusy: Bool) -> Plan {
        switch kind {
        case .directory: return .unavailable(.directory)
        case .symlink, .other: return .unavailable(.specialFile)
        case .regular: break
        }
        if side == .local {
            if let size, size > byteLimit { return .metadataOnly(.truncated(size: size)) }
            return .local(path: path)
        }
        guard capabilities.contains("sftp.terminal.read") else { return .unavailable(.capabilityMissing) }
        // One attachment serves this pane. A transfer already using it means a
        // preview would race it; waiting is the contract's answer.
        if attachmentBusy { return .unavailable(.busy) }
        if let size, size > byteLimit { return .metadataOnly(.truncated(size: size)) }
        return .remote(path: path)
    }
}

/// The preview panel's state. It owns the request identity, so a response for
/// an older request can never overwrite a newer one, and closing always
/// cancels the read in flight.
@MainActor @Observable
final class FilePreviewModel {
    private(set) var request: FilePreviewRequest?
    private(set) var content: FilePreviewContent?
    private(set) var loading = false
    /// A diagnostic line that is not the user-facing state (e.g. the daemon's
    /// own wording). Shown as a tooltip, not as the body.
    private(set) var detail: String?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    var isPresented: Bool { request != nil }

    /// Opens a preview. `load` performs the actual read for this request; the
    /// model only guards ordering and lifetime around it.
    func present(_ request: FilePreviewRequest,
                 load: @escaping @MainActor () async throws -> FilePreviewContent) {
        work?.cancel()
        let generation = UUID()
        self.generation = generation
        self.request = request
        content = nil
        detail = nil
        loading = true
        work = Task { [weak self] in
            do {
                let value = try await load()
                guard let self, !Task.isCancelled, self.generation == generation,
                      self.request?.id == request.id else { return }
                content = value
                loading = false
                work = nil
            } catch {
                guard let self, !Task.isCancelled, self.generation == generation,
                      self.request?.id == request.id else { return }
                detail = error.localizedDescription
                content = .unreadable(Self.failure(from: error))
                loading = false
                work = nil
            }
        }
    }

    /// Presents immediately with a state that needs no I/O (too large, wrong
    /// kind, missing capability, busy attachment).
    func present(_ request: FilePreviewRequest, content value: FilePreviewContent) {
        work?.cancel()
        work = nil
        generation = UUID()
        self.request = request
        content = value
        detail = nil
        loading = false
    }

    func close() {
        work?.cancel()
        work = nil
        generation = UUID()
        request = nil
        content = nil
        detail = nil
        loading = false
    }

    /// A session that goes away takes its preview with it: the panel must not
    /// outlive the connection it was reading through.
    func invalidate() {
        guard request?.isLocal == false else { return }
        close()
    }

    private static func failure(from error: any Error) -> FilePreviewFailure {
        guard let daemon = error as? DaemonError else { return .failed(error.localizedDescription) }
        switch daemon.status {
        case 404: return .disconnected
        case 403: return .noPermission
        case 400:
            let text = daemon.message.lowercased()
            if text.contains("does not exist") { return .missing }
            if text.contains("only regular files") { return .specialFile }
            if text.contains("permission denied") { return .noPermission }
            return .failed(daemon.message)
        case 409: return .busy
        default: return .failed(daemon.message)
        }
    }
}
