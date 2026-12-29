import Foundation

/// One row of `GET /local-environments`.
///
/// **`id` is already the complete target.** The daemon returns `local`,
/// `local:zsh`, `local:probe`; the client submits that string verbatim. Prefixing
/// it again is the bug this type exists to prevent: `local:local:probe` names
/// nothing, and the daemon refuses it — but only after the user believed they had
/// picked an environment.
struct LocalEnvironment: Decodable, Identifiable, Equatable, Sendable {
    /// The target to submit. Never re-derived, never re-prefixed.
    let id: String
    /// The shell the definition layers on: `default`, `zsh`, `bash`, `sh`, …
    let base: String
    let description: String
    /// How many variables the definition sets. The **values** are never sent by
    /// the daemon and never shown here.
    let envCount: Int
    /// `builtin` or `user`.
    let source: String
    /// The definition parses and passes validation. It does **not** promise the
    /// shell binary is installed on this machine.
    let valid: Bool
    /// Why the definition was rejected, when `valid` is false.
    let problem: String?
    let available: Bool?
    let program: String?
    let availabilityProblem: String?
    let terminalAvailable: Bool?
    let terminalProblem: String?

    private enum CodingKeys: String, CodingKey {
        case id, base, description, envCount, source, valid, problem, available, program, availabilityProblem
        case terminalAvailable, terminalProblem
    }

    init(id: String, base: String, description: String, envCount: Int,
         source: String, valid: Bool, problem: String? = nil, available: Bool? = nil,
         program: String? = nil, availabilityProblem: String? = nil,
         terminalAvailable: Bool? = nil, terminalProblem: String? = nil) {
        self.id = id
        self.base = base
        self.description = description
        self.envCount = envCount
        self.source = source
        self.valid = valid
        self.problem = problem
        self.available = available
        self.program = program
        self.availabilityProblem = availabilityProblem
        self.terminalAvailable = terminalAvailable
        self.terminalProblem = terminalProblem
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(String.self, forKey: .id) ?? ""
        base = try values.decodeIfPresent(String.self, forKey: .base) ?? ""
        description = try values.decodeIfPresent(String.self, forKey: .description) ?? ""
        envCount = try values.decodeIfPresent(Int.self, forKey: .envCount) ?? 0
        source = try values.decodeIfPresent(String.self, forKey: .source) ?? "builtin"
        let declaredValidity = try values.decodeIfPresent(Bool.self, forKey: .valid)
        valid = declaredValidity ?? true
        problem = try values.decodeIfPresent(String.self, forKey: .problem)
        available = try values.decodeIfPresent(Bool.self, forKey: .available)
        program = try values.decodeIfPresent(String.self, forKey: .program)
        availabilityProblem = try values.decodeIfPresent(String.self, forKey: .availabilityProblem)
        // Legacy exec rows default to valid. Interactive selection requires explicit proof.
        terminalAvailable = declaredValidity != nil
            ? try values.decodeIfPresent(Bool.self, forKey: .terminalAvailable) : nil
        terminalProblem = try values.decodeIfPresent(String.self, forKey: .terminalProblem)
    }

    /// Syntax only. The active service's catalog and the daemon check existence at open time.
    static func isTerminalID(_ id: String) -> Bool {
        if id == "local" { return true }
        guard id.wholeMatch(of: /local:[a-z0-9][a-z0-9_-]{0,31}/) != nil else { return false }
        switch id.dropFirst("local:".count) {
        case "cmd", "vs", "vsdev", "gitbash", "wsl", "dash", "powershell",
             "docker", "wslc", "apple", "local", "default": return false
        default: return true
        }
    }

    var terminalSelectable: Bool {
        Self.isTerminalID(id) && valid && available == true && terminalAvailable == true
    }

    var terminalDisabledReason: String? {
        guard !terminalSelectable else { return nil }
        return terminalProblem ?? problem ?? availabilityProblem ?? L("此环境无法启动交互终端。")
    }

    /// The default shell of the daemon's machine. Submitting it is `local`.
    var isDefault: Bool { id == "local" }

    var isBuiltin: Bool { source == "builtin" }

    var sourceTitle: String { isBuiltin ? L("内置") : L("自定义") }

    /// A diagnostic row rather than a target.
    ///
    /// When `environments.toml` fails to parse as a whole, the daemon emits a row
    /// whose id is the **file name** so the problem is visible. That row is not an
    /// executable target and must never be selectable.
    var isDiagnostic: Bool {
        id == "environments.toml" || id.isEmpty
    }

    /// Whether this row can be chosen as an execution target.
    var isSelectable: Bool {
        valid && available != false && !isDiagnostic && (isDefault || id.hasPrefix("local:"))
    }

    /// The environment's name without the `local:` prefix, for display.
    var shortID: String {
        id.hasPrefix("local:") ? String(id.dropFirst("local:".count)) : id
    }

    /// What the picker says under the name. Variables are summarised as a count —
    /// their names and values are the daemon's business and may be secrets.
    var detailLine: String {
        var parts: [String] = []
        if isDefault { parts.append(L("daemon 的默认 Shell")) } else { parts.append("base \(base)") }
        parts.append(sourceTitle)
        if envCount > 0 { parts.append(L("\(envCount) 个环境变量")) }
        if let program { parts.append(program) }
        if !description.isEmpty { parts.append(description) }
        return parts.joined(separator: " · ")
    }

    /// Why the row cannot be used, in the user's words.
    var disabledReason: String? {
        if isDiagnostic {
            return problem ?? L("这是配置文件整体的诊断行，不是可执行环境。")
        }
        if !valid {
            return problem ?? L("这个环境定义无效。")
        }
        if available == false {
            return L("当前无法启动此执行环境。")
        }
        return nil
    }
}

struct DiscoveredLocalShell: Decodable, Identifiable, Equatable, Sendable {
    let name: String
    let path: String
    let family: String

    var id: Data { Data(path.utf8) }
}

/// Older daemons omit the Shell inventory and executable availability.
struct LocalEnvironmentsResponse: Decodable, Equatable, Sendable {
    let environments: [LocalEnvironment]
    let shells: [DiscoveredLocalShell]?
    let loginShell: String?
    let defaultExecutionShell: String?

    init(environments: [LocalEnvironment], shells: [DiscoveredLocalShell]? = nil,
         loginShell: String? = nil, defaultExecutionShell: String? = nil) {
        self.environments = environments
        self.shells = shells
        self.loginShell = loginShell
        self.defaultExecutionShell = defaultExecutionShell
    }

    private enum CodingKeys: String, CodingKey {
        case environments, shells, loginShell, defaultExecutionShell
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        environments = try values.decodeIfPresent([LocalEnvironment].self, forKey: .environments) ?? []
        shells = try values.decodeIfPresent([DiscoveredLocalShell].self, forKey: .shells)
        loginShell = try values.decodeIfPresent(String.self, forKey: .loginShell)
        defaultExecutionShell = try values.decodeIfPresent(String.self, forKey: .defaultExecutionShell)
    }
}

/// The list as the workbench uses it: grouped, filtered, and able to answer
/// "what does this target mean right now".
struct LocalEnvironmentCatalog: Equatable, Sendable {
    let rows: [LocalEnvironment]
    /// Set when the list itself could not be read. The default `local` target is
    /// still usable in that case; named environments are not.
    let failure: String?
    let inventory: LocalEnvironmentsResponse?

    static let unavailable = LocalEnvironmentCatalog(rows: [], failure: nil)

    init(rows: [LocalEnvironment], failure: String? = nil, inventory: LocalEnvironmentsResponse? = nil) {
        self.rows = rows
        self.failure = failure
        self.inventory = inventory
    }

    /// Selectable rows, in the daemon's order: the default first, then built-ins,
    /// then user-defined ones.
    var selectable: [LocalEnvironment] { rows.filter(\.isSelectable) }

    /// Rows shown but disabled, with their reason.
    var disabled: [LocalEnvironment] { rows.filter { !$0.isSelectable } }

    var builtins: [LocalEnvironment] {
        selectable.filter { $0.isBuiltin && !$0.isDefault }
    }

    var custom: [LocalEnvironment] {
        selectable.filter { !$0.isBuiltin }
    }

    var defaultEnvironment: LocalEnvironment? {
        selectable.first { $0.isDefault }
    }

    func environment(id: String) -> LocalEnvironment? {
        rows.first { $0.id == id }
    }

    /// Whether the id is a selectable target right now.
    func isUsable(id: String) -> Bool {
        environment(id: id)?.isSelectable == true
    }

    /// Why the id cannot be used, for the reselect message.
    func refusal(for id: String) -> String? {
        if let row = environment(id: id) {
            if row.isDiagnostic {
                return L("「\(id)」是 environments.toml 的解析诊断行，不是可执行环境。请重新选择目标，未执行任何命令。")
            }
            if !row.valid {
                return L("本机环境「\(id)」的定义无效：\(row.problem ?? L("未说明原因"))。请重新选择目标，未执行任何命令。")
            }
            if !row.isSelectable {
                return L("当前无法启动此执行环境。")
            }
            return nil
        }
        if failure != nil {
            return L("本机环境列表未能读取（\(failure!)），无法确认「\(id)」是否可用。请刷新后重新选择，未执行任何命令。")
        }
        return L("本机环境「\(id)」不在 daemon 的列表中（可能已删除或改名）。请重新选择目标，未执行任何命令。")
    }

    /// Rows grouped for the picker, in the order the window shows them.
    var sections: [(title: String, rows: [LocalEnvironment])] {
        var result: [(String, [LocalEnvironment])] = []
        if let defaultEnvironment {
            result.append((L("默认本机"), [defaultEnvironment]))
        }
        if !builtins.isEmpty { result.append((L("内置 Shell"), builtins)) }
        if !custom.isEmpty { result.append((L("自定义环境"), custom)) }
        if !disabled.isEmpty { result.append((L("不可用"), disabled)) }
        return result
    }
}
