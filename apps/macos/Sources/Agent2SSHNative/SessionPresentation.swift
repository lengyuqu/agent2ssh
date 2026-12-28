import Foundation

/// The session page compares four independently sourced values. Only a
/// successful service snapshot can supply a zero for a service-owned count.
struct SessionCounts {
    let interactiveTerminals: Int
    let retainedHosts: Int?
    let persistentTerminals: Int?
    let residentShells: Int?

    init(interactiveTerminals: Int, connections: [Connection]?,
         persistent: [PersistentSession]?, resident: [ResidentSessionSummary]?) {
        self.interactiveTerminals = interactiveTerminals
        retainedHosts = connections.map(Self.retainedHostCount)
        persistentTerminals = persistent?.count
        residentShells = resident?.count
    }

    static func retainedHostCount(_ connections: [Connection]) -> Int {
        connections.count { $0.connected && $0.healthy }
    }

    @MainActor
    static func interactiveTerminalCount(_ workspace: Workspace) -> Int {
        workspace.tabs.sessions.count { $0.isAttached }
    }

    @MainActor
    static func snapshot(_ workspace: Workspace) -> Self {
        let online = workspace.available && (workspace.remoteServiceName == nil || workspace.isPresentedService)
        let store = workspace.sessions
        return Self(
            interactiveTerminals: interactiveTerminalCount(workspace),
            connections: online && workspace.connectionsLoaded ? workspace.connections : nil,
            persistent: online && store.persistentLoaded && store.persistentError == nil ? store.persistent : nil,
            resident: online && store.residentLoaded && store.residentError == nil ? store.resident : nil
        )
    }
}

enum SessionOccupancyLabels {
    static func source(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "daemon_terminal": L("SSH 交互终端")
        case "daemon_container_terminal": L("容器终端")
        case "daemon_terminal_broadcast": L("终端广播")
        case "native": L("macOS 应用")
        case "native-file-browser": L("文件浏览")
        case "mcp": L("MCP 客户端")
        case "cli": L("命令行工具")
        case "daemon": L("服务端")
        default: L("自定义来源")
        }
    }

    static func kind(_ raw: String) -> String {
        switch raw {
        case "terminal": L("交互终端")
        case "agent": L("Agent 会话")
        default: L("其他")
        }
    }
}
