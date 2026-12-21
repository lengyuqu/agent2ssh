import Foundation

/// Maps an audit record's `host` onto an execution target, or refuses.
///
/// The acceptance finding: with `poc` selected and a draft in the workbench,
/// opening a `local` audit record left the target on `poc` and put a local
/// command in it. The cause was that the prefill kept whatever target was
/// already there and only replaced it when the name happened to be a known SSH
/// host — so `local`, a named local environment, a missing alias and a stale one
/// all silently kept the unrelated SSH host.
///
/// This type answers one question: *what does this audit row's host mean right
/// now?* Every answer except `.local`, `.target` and a **verified**
/// `.namedEnvironment` requires the user to choose again, because a wrong guess
/// here runs a command on the wrong machine — or in the wrong shell, which for a
/// named environment is the same class of mistake.
enum AuditTargetMapping: Equatable, Sendable {
    /// The row names an SSH host this client's list contains, exactly.
    case target(String)
    /// The row names `local` — the daemon's own machine.
    case local
    /// The row names `local:<environment>`, and the environment list says that
    /// environment exists and is valid right now. The associated value is the
    /// daemon's full id (`local:probe`), kept verbatim.
    case namedEnvironment(String)
    /// The row names an alias this client's host list does not contain. It may be
    /// a host that was deleted, renamed, or never existed here.
    case missingHost(String)
    /// The row names `local:<environment>` but the environment is not usable: it
    /// was deleted, renamed, its definition is invalid, the list could not be
    /// read, or the list has not been loaded yet.
    case unavailableEnvironment(String, reason: String)
    /// The row carries no host at all, so nothing can be mapped.
    case noHost

    /// The target to prefill, or nil when the user has to choose.
    var target: SingleTarget? {
        switch self {
        case .target(let name): .host(name)
        case .local: .local
        case .namedEnvironment(let id): .namedEnvironment(id)
        case .missingHost, .unavailableEnvironment, .noHost: nil
        }
    }

    /// Whether this mapping can be used without asking the user.
    var isUsable: Bool { target != nil }

    /// Why the target is missing, in the form the workbench needs.
    ///
    /// Kept distinct from `refusal` because the two answer different questions:
    /// `refusal` is the sentence shown to the user, `reason` is which of the
    /// "no target" cases this is. Collapsing them into one nil is exactly how a
    /// `local` record became "no target specified" and kept the SSH host.
    var reason: UnmappedReason? {
        switch self {
        case .target, .local, .namedEnvironment: nil
        case .missingHost(let alias): .missingHost(alias)
        case .unavailableEnvironment(let id, let why): .unavailableEnvironment(id, reason: why)
        case .noHost: .noHost
        }
    }

    /// The ways a record can name no usable target.
    enum UnmappedReason: Equatable, Sendable {
        case missingHost(String)
        case unavailableEnvironment(String, reason: String)
        case noHost
    }

    /// The explanation shown when the target cannot be mapped. Every message
    /// says the same two things: nothing was run, and the user must choose.
    var refusal: String? {
        switch self {
        case .target, .local, .namedEnvironment: nil
        case .missingHost(let alias):
            L("审计记录的主机「\(alias)」不在当前主机列表中（可能已删除或改名）。请重新选择目标，未执行任何命令。")
        case .unavailableEnvironment(let id, let why):
            L("审计记录来自本机环境「\(id)」，但它当前不可用：\(why) 请重新选择目标，未执行任何命令。")
        case .noHost:
            L("这条审计记录没有主机信息，无法确定目标。请重新选择目标，未执行任何命令。")
        }
    }

    /// Map a record's host.
    ///
    /// `hosts` is the client's current host list; `environments` is the daemon's
    /// local-environment catalog as last read.
    ///
    /// `local` is matched case-sensitively, exactly as the daemon does: an SSH
    /// alias spelled `Local` is a host, not the local machine.
    ///
    /// A named environment is only mapped when the catalog **confirms** it is
    /// selectable. Without that confirmation the honest answer is "choose again":
    /// pre-selecting an environment the daemon no longer has would run the next
    /// command in whatever the client guessed instead.
    static func of(host: String, hosts: [Host],
                   environments: LocalEnvironmentCatalog = .unavailable) -> AuditTargetMapping {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .noHost }
        if trimmed == "local" { return .local }
        if trimmed.hasPrefix("local:") {
            if environments.isUsable(id: trimmed) {
                return .namedEnvironment(trimmed)
            }
            let why = environments.refusal(for: trimmed)
                ?? L("daemon 的环境列表里没有这个环境。")
            return .unavailableEnvironment(trimmed, reason: why)
        }
        guard hosts.contains(where: { $0.name == trimmed }) else {
            return .missingHost(trimmed)
        }
        return .target(trimmed)
    }
}
