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

    enum CodingKeys: String, CodingKey {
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
    }

    /// The line the preview and the result both open with, worded for which one
    /// it is.
    var headline: String {
        if dryRun {
            return "预览：备份含 \(hostsPlanned) 台主机，预计新增 \(hostsImported.count) 台"
        }
        return "导入完成：新增 \(hostsImported.count) 台主机（备份含 \(hostsPlanned) 台）"
    }

    /// Everything the preview has to disclose, in the order a person reads it:
    /// what changes, what is skipped, then what needs attention.
    var detailLines: [String] {
        var lines = [String]()
        let verb = dryRun ? "预计新增" : "已新增"
        let skipVerb = dryRun ? "将跳过" : "已跳过"
        if hostsImported.isEmpty {
            lines.append("\(verb)主机：无")
        } else {
            lines.append("\(verb)主机 \(hostsImported.count) 台：\(hostsImported.joined(separator: "、"))")
        }
        if !hostsSkippedExisting.isEmpty {
            lines.append("\(skipVerb)已存在的主机 \(hostsSkippedExisting.count) 台：\(hostsSkippedExisting.joined(separator: "、"))")
        }
        if !hostsRenamed.isEmpty {
            let pairs = hostsRenamed.map { "\($0.from) → \($0.to)" }.joined(separator: "、")
            lines.append("备份内重名已改名 \(hostsRenamed.count) 台：\(pairs)")
        }
        if !groupsCreated.isEmpty {
            lines.append("\(dryRun ? "将新增" : "已新增")分组：\(groupsCreated.joined(separator: "、"))")
        }
        if !keysWritten.isEmpty {
            lines.append("\(dryRun ? "将写入" : "已写入")密钥 \(keysWritten.count) 个：\(keysWritten.joined(separator: "、"))")
        }
        if !keysSkippedExisting.isEmpty {
            lines.append("已存在并跳过的密钥 \(keysSkippedExisting.count) 个：\(keysSkippedExisting.joined(separator: "、"))")
        }
        if !snippetsImported.isEmpty {
            lines.append("\(dryRun ? "将导入" : "已导入")命令片段 \(snippetsImported.count) 条：\(snippetsImported.joined(separator: "、"))")
        }
        if !snippetsSkippedExisting.isEmpty {
            lines.append("已存在并跳过的片段 \(snippetsSkippedExisting.count) 条：\(snippetsSkippedExisting.joined(separator: "、"))")
        }
        if jumpHostsLinked > 0 {
            lines.append("跳板关联 \(jumpHostsLinked) 处")
        }
        if !warnings.isEmpty {
            lines.append("警告 \(warnings.count) 条：\(warnings.joined(separator: "；"))")
        }
        if !forwardsNotImported.isEmpty {
            lines.append("未导入的转发规则 \(forwardsNotImported.count) 条（不会自动创建）：\(forwardsNotImported.joined(separator: "；"))")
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

/// The options the preview was built from, so a change can be detected before
/// the user confirms something they did not see.
struct NetcattyImportOptions: Equatable, Sendable {
    var path: String
    var service: String?
    var skipCredentials: Bool

    var request: NetcattyImportRequest {
        NetcattyImportRequest(path: path, dryRun: true, service: service,
                              skipCredentials: skipCredentials)
    }

    /// The same options as a real import. Never built implicitly from a preview.
    var confirmRequest: NetcattyImportRequest {
        NetcattyImportRequest(path: path, dryRun: false, service: service,
                              skipCredentials: skipCredentials)
    }
}
