import Foundation

// MARK: - Container discovery (PA05, contract `containers.discover`)

struct ContainerRuntimeInfo: Decodable, Identifiable, Equatable, Sendable {
    let runtime: String
    let displayName: String
    let binary: String?
    let supported: Bool
    let available: Bool
    let selected: Bool
    let unsupportedReason: String?
    let serviceRunning: Bool?
    let startCommand: String?

    var id: String { runtime }

    /// A service can only be started when the runtime is installed, the
    /// daemon reports its service as not running and it knows a start command.
    var canStartService: Bool {
        supported && available && serviceRunning == false && !(startCommand ?? "").isEmpty
    }

    var statusTitle: String {
        if !supported { return L("当前平台不支持") }
        if !available { return L("未安装") }
        if serviceRunning == true { return L("服务运行中") }
        if serviceRunning == false { return L("服务未启动") }
        return L("已安装")
    }
}

struct ContainerRuntimesResponse: Decodable, Equatable, Sendable {
    let runtimes: [ContainerRuntimeInfo]
    let selected: String?
    let reason: String?
}

struct ContainerDiscoveryTarget: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let platform: String
    let context: String
    let containerId: String
    let containerName: String
    let image: String
    let status: String
    let execArgs: [String]
    let execBinary: String
    let namespace: String?
    /// Opaque instance identity used to notice a same-name replacement:
    /// Kubernetes pod `metadata.uid` or Apple `configuration.creationDate`
    /// (Apple container names are ids and can be reused). Absent for Docker
    /// and wslc, whose immutable container id is already in the target id.
    let instanceId: String?

    /// The copyable exec command, quoted for a POSIX shell. The client only
    /// puts this on the clipboard; it never executes it.
    var execCommand: String {
        ShellQuote.command(binary: execBinary, args: execArgs)
    }

    /// True when the reported status looks like a stopped/exited container.
    var isStopped: Bool {
        let text = status.lowercased().trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("up ") || text == "running" || text == "up" { return false }
        return text.hasPrefix("exited") || text.hasPrefix("created")
            || text.hasPrefix("stopped") || text.hasPrefix("dead")
            || text == "paused" || text.contains("exit") || text.contains("stop")
    }
}

/// Identity and argv observed in discovery, sent as evidence rather than used
/// as a client-supplied command. The daemon derives its own capture argv.
struct ContainerCaptureTarget: Encodable, Hashable, Sendable {
    let platform: String
    let context: String
    let targetId: String
    let containerId: String
    let name: String
    let namespace: String?
    let instanceId: String?
    let execBinary: String
    let execArgs: [String]

    private enum CodingKeys: String, CodingKey {
        case platform, context, targetId, containerId, namespace, instanceId, execBinary, execArgs
    }

    init(_ target: ContainerDiscoveryTarget) {
        platform = target.platform
        context = target.context
        targetId = target.id
        containerId = target.containerId
        name = target.containerName
        namespace = target.namespace
        instanceId = target.instanceId
        execBinary = target.execBinary
        execArgs = target.execArgs
    }

    var host: String { "local:\(platform):\(containerId)" }

    static func failureMessage(_ error: any Error) -> String {
        switch (error as? DaemonError)?.code {
        case "container_target_missing", "container_target_recreated", "container_target_changed",
             "container_target_not_running":
            return L("容器已停止、移除或更换。请刷新并重新选择。")
        case "container_runtime_unavailable":
            return L("容器运行时不可用，请检查服务并刷新。\(error.localizedDescription)")
        default:
            return error.localizedDescription
        }
    }

}

struct ContainersResponse: Decodable, Equatable, Sendable {
    let containers: [ContainerDiscoveryTarget]
    let reason: String?
}

struct ContainerServiceStartBody: Encodable, Equatable, Sendable {
    let runtime: String?
}

struct ContainerServiceStart: Decodable, Equatable, Sendable {
    let runtime: String
    let displayName: String
    let started: Bool
    let startCommand: String?
}

/// POSIX shell quoting for the exec command shown in the UI.
///
/// The daemon hands over `exec_binary` + `exec_args` unquoted, so the client
/// formats them for the user's shell. Single quotes wrap anything that is not
/// in the safe set; an embedded single quote is emitted as `'\''`.
enum ShellQuote {
    private static let safe = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_@%+=:,./-")

    static func quote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        if value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func command(binary: String, args: [String]) -> String {
        ([binary] + args).map(quote).joined(separator: " ")
    }
}

@MainActor
protocol ContainerService: AnyObject {
    func containerRuntimes() async throws -> ContainerRuntimesResponse
    func containers(includeStopped: Bool, runtime: String?) async throws -> ContainersResponse
    func startContainerService(runtime: String?) async throws -> ContainerServiceStart
}
