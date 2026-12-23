import CommonCrypto
import Darwin
import Foundation

/// `POST /hosts/import-netcatty` — the daemon's own Netcatty importer.
///
/// The client never decodes a Netcatty backup: the vault is Electron
/// `safeStorage` (Chromium OSCrypt) and the decryption, mapping, key writing and
/// conflict resolution all live in the daemon. This type only carries the path
/// and the three options, and reads back the report.
struct NetcattyImportRequest: Encodable, Equatable, Sendable {
    /// An absolute path the **daemon** can read, not a security-scoped URL.
    var path: String
    /// `true` plans and writes nothing. It is always sent explicitly: omitting
    /// it lets the daemon default to a real write.
    var dryRun: Bool
    /// Service name the backup belongs to, when the caller knows it.
    var service: String?
    /// Map hosts but drop `password` and `key_path`; keys referenced by the
    /// backup are then not written either.
    var skipCredentials: Bool

    var incremental: Bool? = nil
    var expectedPlan: String? = nil
    var selectedIndices: [Int]? = nil
    var overwriteConflicts: [Int]? = nil
    var copyConflicts: [Int]? = nil

    enum CodingKeys: String, CodingKey {
        case incremental, expectedPlan, selectedIndices, overwriteConflicts, copyConflicts
        case path, service
        case dryRun = "dryRun"
        case skipCredentials = "skipCredentials"
    }
}

/// What the daemon reports, for a dry run and for a real import alike.
///
/// The one thing this must never do is present a plan as an outcome. `dryRun`
/// says which it is, and `hostsImported` means "planned" in a dry run — the UI
/// labels it accordingly rather than reading the field name.
struct NetcattyImportReport: Decodable, Equatable, Sendable {
    let dryRun: Bool
    /// Hosts present in the backup, before any conflict is considered.
    let hostsPlanned: Int
    /// Hosts this run added (dry run: would add).
    let hostsImported: [String]
    /// Names already taken in this configuration; skipped, never overwritten.
    let hostsSkippedExisting: [String]
    /// `(original, renamed)` pairs for labels repeated inside the backup.
    let hostsRenamed: [Renamed]
    let keysWritten: [String]
    let keysSkippedExisting: [String]
    /// Passwords verified as sealed on disk after the write. **Zero does not
    /// mean the backup had no passwords** — a dry run never seals anything, and
    /// a locked store cannot either.
    let passwordsSealed: Int
    let groupsCreated: [String]
    let snippetsImported: [String]
    let snippetsSkippedExisting: [String]
    let jumpHostsLinked: Int
    let warnings: [String]
    /// Forwarding rules, each rendered as the command that recreates it. The
    /// import does not create them.
    let forwardsNotImported: [String]

    var planToken: String? = nil
    var incremental: Bool? = nil
    var hostsUpdated: [String]? = nil
    var hostsDispositions: [Disposition]? = nil

    struct Disposition: Decodable, Equatable, Sendable, Identifiable {
        let recordIndex: Int
        let sourceLabel: String
        let hostname: String
        let port: Int
        let alias: String
        let disposition: String
        let reason: String
        let changes: [String]
        let conflictAlias: String?
        let target: Target?

        var id: Int { recordIndex }
        var selectable: Bool {
            ["imported", "updated", "conflict"].contains(disposition)
        }
    }

    struct Target: Decodable, Equatable, Sendable {
        let alias: String
        let hostname: String
        let port: Int
        let username: String?
        let group: String
        let jumpAlias: String?
        var keyPath: String? = nil
        var proxyId: String? = nil
    }

    struct Renamed: Decodable, Equatable, Sendable {
        let from: String
        let to: String

        init(from decoder: any Decoder) throws {
            // The daemon serializes these as two-element arrays.
            var container = try decoder.unkeyedContainer()
            from = try container.decode(String.self)
            to = try container.decode(String.self)
        }
    }

    enum CodingKeys: String, CodingKey {
        case dryRun, hostsPlanned, hostsImported, hostsSkippedExisting, hostsRenamed
        case keysWritten, keysSkippedExisting, passwordsSealed, groupsCreated
        case snippetsImported, snippetsSkippedExisting, jumpHostsLinked, warnings
        case forwardsNotImported
        case planToken, incremental, hostsUpdated, hostsDispositions
    }

    /// The line the preview and the result both open with, worded for which one
    /// it is.
    var headline: String {
        if dryRun {
            return L("预览：备份含 \(hostsPlanned) 台主机，预计新增 \(hostsImported.count) 台")
        }
        return L("导入完成：新增 \(hostsImported.count) 台主机（备份含 \(hostsPlanned) 台）")
    }

    /// Everything the preview has to disclose, in the order a person reads it:
    /// what changes, what is skipped, then what needs attention.
    var detailLines: [String] {
        var lines = [String]()
        let verb = dryRun ? L("预计新增") : L("已新增")
        let skipVerb = dryRun ? L("将跳过") : L("已跳过")
        if hostsImported.isEmpty {
            lines.append(L("\(verb)主机：无"))
        } else {
            lines.append(L("\(verb)主机 \(hostsImported.count) 台：\(hostsImported.joined(separator: L("、")))"))
        }
        if let hostsUpdated, !hostsUpdated.isEmpty {
            lines.append(L("更新主机 \(hostsUpdated.count) 台：\(hostsUpdated.joined(separator: L("、")))"))
        }
        if !hostsSkippedExisting.isEmpty {
            lines.append(L("\(skipVerb)已存在的主机 \(hostsSkippedExisting.count) 台：\(hostsSkippedExisting.joined(separator: L("、")))"))
        }
        if !hostsRenamed.isEmpty {
            let pairs = hostsRenamed.map { "\($0.from) → \($0.to)" }.joined(separator: L("、"))
            lines.append(L("备份内重名已改名 \(hostsRenamed.count) 台：\(pairs)"))
        }
        if !groupsCreated.isEmpty {
            lines.append(L("\(dryRun ? L("将新增") : L("已新增"))分组：\(groupsCreated.joined(separator: L("、")))"))
        }
        if !keysWritten.isEmpty {
            lines.append(L("\(dryRun ? L("将写入") : L("已写入"))密钥 \(keysWritten.count) 个：\(keysWritten.joined(separator: L("、")))"))
        }
        if !keysSkippedExisting.isEmpty {
            lines.append(L("已存在并跳过的密钥 \(keysSkippedExisting.count) 个：\(keysSkippedExisting.joined(separator: L("、")))"))
        }
        if !snippetsImported.isEmpty {
            lines.append(L("\(dryRun ? L("将导入") : L("已导入"))命令片段 \(snippetsImported.count) 条：\(snippetsImported.joined(separator: L("、")))"))
        }
        if !snippetsSkippedExisting.isEmpty {
            lines.append(L("已存在并跳过的片段 \(snippetsSkippedExisting.count) 条：\(snippetsSkippedExisting.joined(separator: L("、")))"))
        }
        if jumpHostsLinked > 0 {
            lines.append(L("跳板关联 \(jumpHostsLinked) 处"))
        }
        if !warnings.isEmpty {
            lines.append(L("警告 \(warnings.count) 条：\(warnings.joined(separator: L("；")))"))
        }
        if !forwardsNotImported.isEmpty {
            lines.append(L("未导入的转发规则 \(forwardsNotImported.count) 条（不会自动创建）：\(forwardsNotImported.joined(separator: L("；")))"))
        }
        return lines
    }
}

/// One step of the import flow. The sheet is a single window through these, so
/// the preview cannot be skipped and a confirmed preview cannot silently become
/// a different import.
enum NetcattyImportStage: Equatable, Sendable {
    /// Nothing chosen yet.
    case choosing
    /// A file is chosen and options can be set; no request sent.
    case options
    /// A dry run is in flight.
    case previewing
    /// The plan is on screen; only an explicit confirm may write.
    case previewed(NetcattyImportReport)
    /// The real import is in flight.
    case importing
    /// Finished, with the daemon's own report.
    case imported(NetcattyImportReport)

    var isBusy: Bool { self == .previewing || self == .importing }

    /// Whether the preview shown still describes the current inputs. A changed
    /// file, path, service or `skipCredentials` invalidates it, and so does a
    /// changed daemon instance.
    var hasPlan: Bool {
        if case .previewed = self { return true }
        return false
    }
}

/// What a preview was built from: the options **and** a digest of the file's
/// contents at that moment.
///
/// Comparing options alone cannot tell that the backup was rewritten under the
/// same path — the exact case where a confirmation imports more hosts than the
/// preview showed. Size and modification time are not enough either: a backup
/// can be replaced by one of the same size, and a coarse timestamp cannot see
/// a change inside the same second. So the digest is over the bytes.
struct NetcattyImportPreview: Equatable, Sendable {
    let options: NetcattyImportOptions
    /// SHA-256 of the file the preview read, and its size.
    let contentDigest: String
    let contentBytes: UInt64
    /// The daemon instance that answered the preview.
    let revision: UUID

    /// Whether this preview still describes what a confirm would send.
    func matches(options current: NetcattyImportOptions, digest: String?,
                 bytes: UInt64?, revision: UUID) -> Bool {
        options == current && contentDigest == digest && contentBytes == bytes
            && self.revision == revision
    }
}

/// Reads the bytes a preview will be judged against, without loading them into
/// memory and without blocking the main thread.
///
/// The digest is computed over a bounded stream, so a huge file cannot stall the
/// UI, and it is read from the **same path** the daemon will read. It is not a
/// security boundary — the file can still change between this read and the
/// daemon's — it is the check that catches "the user edited the backup after
/// previewing it", which is the failure that matters.
enum NetcattyContentDigest {
    enum Failure: LocalizedError {
        case missing(String)
        case notRegular(String)
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .missing(let path): L("备份文件不存在：\(path)")
            case .notRegular(let path): L("备份路径不是普通文件：\(path)")
            case .unreadable(let reason): L("无法读取备份文件：\(reason)")
            }
        }
    }

    /// The digest and size of the regular file at `path`.
    static func read(path: String) async throws -> (digest: String, bytes: UInt64) {
        try await Task.detached(priority: .userInitiated) {
            let url = URL(fileURLWithPath: path)
            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: url)
            } catch let error as NSError {
                if error.code == ENOENT { throw Failure.missing(path) }
                throw Failure.unreadable(error.localizedDescription)
            }
            // The type is checked on the opened descriptor, so a path swapped
            // for a directory or a link between check and read cannot slip in.
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else {
                try? handle.close()
                throw Failure.unreadable(String(cString: strerror(errno)))
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                try? handle.close()
                throw Failure.notRegular(path)
            }
            defer { try? handle.close() }
            var context = CC_SHA256_CTX()
            CC_SHA256_Init(&context)
            var total: UInt64 = 0
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                chunk.withUnsafeBytes { buffer in
                    guard let base = buffer.baseAddress else { return }
                    CC_SHA256_Update(&context, base, CC_LONG(buffer.count))
                }
                total += UInt64(chunk.count)
            }
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            CC_SHA256_Final(&digest, &context)
            return (digest.map { String(format: "%02x", $0) }.joined(), total)
        }.value
    }
}

/// The options the preview was built from, so a change can be detected before
/// the user confirms something they did not see.
struct NetcattyImportOptions: Equatable, Sendable {
    var path: String
    var service: String?
    var skipCredentials: Bool
    var incremental: Bool? = nil

    var request: NetcattyImportRequest {
        NetcattyImportRequest(path: path, dryRun: true, service: service,
                              skipCredentials: skipCredentials, incremental: incremental)
    }

    /// The same options as a real import. Never built implicitly from a preview.
    var confirmRequest: NetcattyImportRequest {
        NetcattyImportRequest(path: path, dryRun: false, service: service,
                              skipCredentials: skipCredentials, incremental: incremental)
    }

    static func isCredentialConflict(_ error: any Error) -> Bool {
        guard let daemonError = error as? DaemonError, daemonError.status == 409,
              daemonError.code != "import_plan_changed" else { return false }
        return daemonError.message.localizedCaseInsensitiveContains("credential store")
    }
}
