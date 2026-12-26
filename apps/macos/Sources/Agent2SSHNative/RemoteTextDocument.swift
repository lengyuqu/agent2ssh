import CryptoKit
import Foundation

enum RemoteEditorLimits {
    /// Mirrors `SFTP_CONTENT_MAX_BYTES` in `src-tauri/src/types.rs`.
    static let maxBytes = 5 * 1024 * 1024
    /// Read transport timeout covering human approval and slow links.
    static let requestTimeout: TimeInterval = 300
}

enum RemoteTextDecodeFailure: Error, Equatable, Sendable {
    case binary
    case nonUTF8
    case tooLarge(size: Int)
}

/// Byte-level encoding facts of one remote file. Foundation's
/// `String(data:encoding:.utf8)` silently consumes a UTF-8 BOM, so the BOM is
/// stripped and re-applied explicitly here and never left to NSAttributedString.
struct RemoteTextEncoding: Equatable, Sendable {
    let hasBOM: Bool
    /// `"\r\n"` only for files whose newlines are all CRLF; otherwise `"\n"`.
    /// Mixed-ending files keep their existing lines verbatim and receive `"\n"`.
    let newline: String

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func decode(_ bytes: Data) -> Result<(String, RemoteTextEncoding), RemoteTextDecodeFailure> {
        if bytes.count > RemoteEditorLimits.maxBytes {
            return .failure(.tooLarge(size: bytes.count))
        }
        if bytes.contains(0) { return .failure(.binary) }
        var hasBOM = false
        var body = bytes
        if bytes.count >= 3, bytes[bytes.startIndex] == 0xEF,
           bytes[bytes.startIndex + 1] == 0xBB, bytes[bytes.startIndex + 2] == 0xBF {
            hasBOM = true
            body = bytes.subdata(in: (bytes.startIndex + 3)..<bytes.endIndex)
        }
        guard let text = String(data: body, encoding: .utf8) else {
            return .failure(.nonUTF8)
        }
        // Guard against any Foundation normalization: the round-trip must be
        // byte-identical for an untouched file to round-trip losslessly.
        guard Data(text.utf8) == body else {
            return .failure(.nonUTF8)
        }
        let raw = body
        let crlfCount = Self.countCRLF(raw)
        let lfCount = raw.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        let newline = crlfCount > 0 && lfCount == crlfCount ? "\r\n" : "\n"
        return .success((text, RemoteTextEncoding(hasBOM: hasBOM, newline: newline)))
    }

    func encode(_ text: String) -> Data {
        var body = Data(text.utf8)
        if hasBOM {
            var prefixed = Data([0xEF, 0xBB, 0xBF])
            prefixed.append(body)
            body = prefixed
        }
        return body
    }

    /// Normalizes only line-break characters in user-inserted text (Return or
    /// paste) to this document's newline convention. All other characters,
    /// including tabs, quotes and emoji, are untouched.
    func normalizeInsertedNewlines(_ inserted: String) -> String {
        // Iterate Unicode scalars, not Character: in Swift "\r\n" is a single
        // grapheme cluster, which would never match ch == "\r".
        let view = inserted.unicodeScalars
        var out = String.UnicodeScalarView()
        out.reserveCapacity(view.count)
        var index = view.startIndex
        while index < view.endIndex {
            let scalar = view[index]
            let next = view.index(after: index)
            if scalar.value == 0x0D {
                out.append(contentsOf: newline.unicodeScalars)
                if next < view.endIndex, view[next].value == 0x0A {
                    index = view.index(after: next)
                } else {
                    index = next
                }
            } else if scalar.value == 0x0A {
                out.append(contentsOf: newline.unicodeScalars)
                index = next
            } else {
                out.append(scalar)
                index = next
            }
        }
        return String(out)
    }

    private static func countCRLF(_ data: Data) -> Int {
        var count = 0
        let bytes = [UInt8](data)
        if bytes.count < 2 { return 0 }
        for index in 0..<(bytes.count - 1) where bytes[index] == 0x0D && bytes[index + 1] == 0x0A {
            count += 1
        }
        return count
    }
}

// MARK: - Line diff for conflict review

struct RemoteDiffLine: Equatable, Sendable, Identifiable {
    enum Kind: String, Sendable { case same, removed, added }
    let id: Int
    let kind: Kind
    let text: String
}

struct RemoteDiffSummary: Equatable, Sendable {
    let lines: [RemoteDiffLine]
    let added: Int
    let removed: Int
    let capped: Bool
}

enum RemoteLineDiff {
    /// Line diff between remote's current text and the local draft. Trims common
    /// prefix/suffix first and runs LCS on the changed middle (capped so a huge
    /// file never runs an unbounded O(n*m) table on the main actor).
    static func compute(remote: String, draft: String, maxMiddleLines: Int = 1_500) -> RemoteDiffSummary {
        let remoteLines = remote.components(separatedBy: "\n")
        let draftLines = draft.components(separatedBy: "\n")
        var prefix = 0
        let minCount = min(remoteLines.count, draftLines.count)
        while prefix < minCount, remoteLines[prefix] == draftLines[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < minCount - prefix,
              remoteLines[remoteLines.count - 1 - suffix] == draftLines[draftLines.count - 1 - suffix] {
            suffix += 1
        }

        let remoteMiddle = Array(remoteLines[prefix..<(remoteLines.count - suffix)])
        let draftMiddle = Array(draftLines[prefix..<(draftLines.count - suffix)])
        var output: [(RemoteDiffLine.Kind, String)] = []
        for line in remoteLines.prefix(prefix) { output.append((.same, line)) }

        var capped = false
        if remoteMiddle.count > maxMiddleLines || draftMiddle.count > maxMiddleLines {
            capped = true
            for line in remoteMiddle { output.append((.removed, line)) }
            for line in draftMiddle { output.append((.added, line)) }
        } else {
            output.append(contentsOf: lcs(remoteMiddle, draftMiddle))
        }
        for line in remoteLines.suffix(suffix) { output.append((.same, line)) }

        var id = 0
        let mapped = output.map { pair -> RemoteDiffLine in
            defer { id += 1 }
            return RemoteDiffLine(id: id, kind: pair.0, text: pair.1)
        }
        return RemoteDiffSummary(
            lines: mapped,
            added: mapped.filter { $0.kind == .added }.count,
            removed: mapped.filter { $0.kind == .removed }.count,
            capped: capped)
    }

    private static func lcs(_ a: [String], _ b: [String]) -> [(RemoteDiffLine.Kind, String)] {
        // Cap bounds the table to (1500+1)^2 Int cells (~9 MB).
        let n = a.count, m = b.count
        if n == 0 { return b.map { (.added, $0) } }
        if m == 0 { return a.map { (.removed, $0) } }
        let cols = m + 1
        var lengths = [Int](repeating: 0, count: (n + 1) * cols)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                let index = i * cols + j
                if a[i] == b[j] {
                    lengths[index] = lengths[(i + 1) * cols + (j + 1)] + 1
                } else {
                    lengths[index] = max(lengths[(i + 1) * cols + j], lengths[i * cols + (j + 1)])
                }
            }
        }
        var result: [(RemoteDiffLine.Kind, String)] = []
        var i = 0, j = 0
        while i < n && j < m {
            if a[i] == b[j] {
                result.append((.same, a[i])); i += 1; j += 1
            } else if lengths[(i + 1) * cols + j] >= lengths[i * cols + (j + 1)] {
                result.append((.removed, a[i])); i += 1
            } else {
                result.append((.added, b[j])); j += 1
            }
        }
        while i < n { result.append((.removed, a[i])); i += 1 }
        while j < m { result.append((.added, b[j])); j += 1 }
        return result
    }
}
