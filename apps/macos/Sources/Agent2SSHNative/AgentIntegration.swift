import AppKit
import Foundation

struct GuidedSetup: Decodable, Sendable {
    struct Prompts: Decodable, Sendable {
        let mcp, skill, both, report: String

        func compose(_ text: String, withReport: Bool) -> String {
            withReport ? text + "\n\n" + report : text
        }
    }

    struct Report: Decodable, Sendable, Equatable {
        let receipt: UUID
        let id, kind, status, updated: String

        var summary: String {
            let state = switch status {
            case "verified": L("已验证")
            case "configured": L("待验证")
            case "failed": L("失败")
            default: status
            }
            let date = try? Date(updated, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let time = date?.formatted(date: .numeric, time: .shortened) ?? updated
            return "\(id) · \(kind == "mcp" ? "MCP" : "Skill") · \(state) · \(time)"
        }
    }

    let prompts: Prompts
    let reports: [Report]
    let reportError: String?
}

/// The shell command the copy button hands to the user.
///
/// The CLI's real contract is positional: `agent2ssh integrate add <client>` and
/// `agent2ssh integrate rm <client>` (the old `integrate mcp --client ...` was
/// never a subcommand). The command names the bundled CLI explicitly and quotes
/// every argument, so it works before `agent2ssh` is added to `PATH` and when the
/// app lives in a path containing spaces. It carries only the packed CLI path and
/// the client id — never a binding key, daemon token or config content.
enum AgentIntegrationCommand {
    private static let safeShellCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")

    /// POSIX single-quote escaping: safe atoms pass through, everything else is
    /// enclosed in single quotes with embedded `'` written as `'\''`.
    static func shellQuote(_ value: String) -> String {
        guard !value.isEmpty,
              value.unicodeScalars.allSatisfy({ safeShellCharacters.contains($0) })
        else {
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return value
    }

    static func registration(clientId: String, cliPath: String) -> String {
        "\(shellQuote(cliPath)) integrate add \(shellQuote(clientId))"
    }

    static func removal(clientId: String, cliPath: String) -> String {
        "\(shellQuote(cliPath)) integrate rm \(shellQuote(clientId))"
    }
}

/// Clipboard entry point used by the settings view. The pasteboard is injectable
/// so tests can exercise the production copy path without touching the user's
/// real clipboard.
@MainActor
enum AgentIntegrationClipboard {
    @discardableResult
    static func copyRegistration(clientId: String, cliPath: String,
                                 to pasteboard: NSPasteboard) -> String {
        let command = AgentIntegrationCommand.registration(clientId: clientId, cliPath: cliPath)
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)
        return command
    }
}

/// One MCP client the daemon knows about.
///
/// The list is **never** hard-coded in Swift: `GET /integrations/mcp` decides which
/// clients exist, what they are called and where their config lives. A client this
/// build has never heard of still renders, because the panel only needs these
/// fields.
struct McpClient: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// The client is installed on this machine.
    let detected: Bool
    /// agent2ssh is registered in the client's config.
    let configured: Bool
    /// A registration exists but is stale — the binary it points at moved, or the
    /// binding was rotated. **This can be true at the same time as `configured`**,
    /// which is exactly the state that must be shown as "configured, needs rebind"
    /// rather than as either "configured" or "not configured".
    let needsRebind: Bool
    /// The config file on the daemon's machine. Never a path this client derived.
    let configPath: String
    /// The backup the daemon keeps before its first write, when there was a file.
    let backupPath: String?

    /// What the row says at a glance. Ordered so the *most* actionable state wins:
    /// a stale registration is more important than a healthy one.
    var state: State {
        if configured && needsRebind { return .needsRebind }
        if configured { return .configured }
        if detected { return .detectedNotConfigured }
        return .notDetected
    }

    enum State: Equatable, Sendable {
        case notDetected
        case detectedNotConfigured
        case configured
        case needsRebind

        var title: String {
            switch self {
            case .notDetected: L("未检测到")
            case .detectedNotConfigured: L("已检测，未配置")
            case .configured: L("已配置")
            case .needsRebind: L("已配置，需重新绑定")
            }
        }

        var isTrouble: Bool { self == .needsRebind }
    }

    /// Whether "configure" makes sense. A client that is not installed can still be
    /// configured if its config file exists (a half-installed client), so the
    /// daemon's own answer decides — this only hides the button when there is
    /// plainly nothing to write to.
    var canConfigure: Bool { detected || configured }
}

/// `GET /cli/path`.
struct CliPathState: Decodable, Equatable, Sendable {
    let installed: Bool
    /// The directory that would be / is on `PATH`.
    let pathEntry: String
    /// The shell profile the daemon would edit — on the daemon's machine.
    let shellConfigPath: String
    /// The profile changed, so an already-open terminal does not have the new
    /// `PATH` yet.
    let needsRestart: Bool
    let backupPath: String?

}

/// `GET /integrations/skills`.
struct SkillHarness: Decodable, Identifiable, Equatable, Sendable {
    let harnessId: String
    let name: String
    /// The agent is installed on this machine.
    let detected: Bool
    /// Nil when nothing is installed — and also when the daemon could not tell.
    let installedVersion: String?
    /// The version embedded in this build.
    let bundledVersion: String
    /// An older version is installed and can be replaced.
    let updatable: Bool
    /// Where it is installed. **Nil is a real answer**: the daemon may not have a
    /// path for a harness it has not installed, and this client must not invent
    /// one.
    let installPath: String?

    var id: String { harnessId }

    var state: State {
        if installedVersion == nil {
            return detected ? .notInstalled : .notDetected
        }
        return updatable ? .updatable : .installed
    }

    enum State: Equatable, Sendable {
        case notDetected
        case notInstalled
        case installed
        case updatable

        var title: String {
            switch self {
            case .notDetected: L("未检测到该 Agent")
            case .notInstalled: L("未安装")
            case .installed: L("已安装")
            case .updatable: L("可更新")
            }
        }
    }

    /// Whether the install button does anything useful.
    var canInstall: Bool { detected }
}
