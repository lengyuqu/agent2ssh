import Foundation

/// A point in the topology's own coordinate space. Kept as a tiny struct so the
/// layout arithmetic stays Foundation-only and testable without AppKit.
struct TopologyPoint: Equatable, Sendable {
    var x: Double
    var y: Double
}

/// The runtime state drawn on a node. Configuration relationships and live
/// connection state are deliberately separate: an edge says *how* things are
/// wired (jump, proxy, tunnel); a node's runtime state says what is actually
/// connected right now, and "unknown" is never shown as "offline" or
/// "disconnected".
enum TopologyRuntime: String, Equatable, Sendable {
    case connected
    case reconnecting
    case degraded
    case notConnected
    case active
    case starting
    case stopped
    case failed
    case unknown

    var title: String {
        switch self {
        case .connected: L("已保持连接")
        case .reconnecting: L("正在重连")
        case .degraded: L("连接异常")
        case .notConnected: L("未建立保持连接")
        case .active: L("监听中")
        case .starting: L("启动中")
        case .stopped: L("已停止")
        case .failed: L("失败")
        case .unknown: L("状态未知")
        }
    }

    var isProblem: Bool { self == .failed || self == .degraded }
    var isLive: Bool { self == .connected || self == .active }
}

struct TopologyNode: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case host, proxy, tunnel
        var id: String { rawValue }
        var title: String {
            switch self {
            case .host: L("主机")
            case .proxy: L("代理")
            case .tunnel: L("隧道")
            }
        }
        var systemImage: String {
            switch self {
            case .host: "server.rack"
            case .proxy: "network"
            case .tunnel: "arrow.left.arrow.right"
            }
        }
    }

    /// Stable across refreshes and independent of display names:
    /// `host:<alias>`, `proxy:<id>`, `tunnel:<uuid>`.
    let id: String
    let kind: Kind
    let label: String
    let subtitle: String
    let runtime: TopologyRuntime
    /// Host aliases this node points at, whether or not they resolved.
    let jumpHost: String?
    let viaHost: String?
    let missingReferences: [String]
    let inCycle: Bool
    let alias: String?
    let facts: [TopologyFact]
}

struct TopologyFact: Equatable, Sendable {
    let label: String
    let value: String
}

struct TopologyEdge: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case jump, proxy, tunnel, tunnelVia
        var title: String {
            switch self {
            case .jump: L("跳板关系")
            case .proxy: L("代理关系")
            case .tunnel: L("隧道归属")
            case .tunnelVia: L("隧道经跳板")
            }
        }
        /// Legend wording for the directed edge: from → to.
        var forwardLabel: String {
            switch self {
            case .jump: L("经跳板访问 →")
            case .proxy: L("经代理访问 →")
            case .tunnel: L("在此主机上创建隧道 →")
            case .tunnelVia: L("隧道通过跳板 →")
            }
        }
    }

    /// `<from>|<to>|<kind>` — stable as long as the relation exists.
    let id: String
    let from: String
    let to: String
    let kind: Kind
    let label: String
}

struct TopologyIssue: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case duplicateHost, duplicateProxy, missingJump, selfJump, missingProxy, missingVia, cycle
    }
    let id: String
    let kind: Kind
    let message: String
    let nodeIDs: [String]
}

struct TopologyGraph: Equatable, Sendable {
    let nodes: [TopologyNode]
    let edges: [TopologyEdge]
    let issues: [TopologyIssue]
    let online: Bool
    let statsAvailable: Bool

    func node(_ id: String) -> TopologyNode? { nodes.first { $0.id == id } }
    var hostNodes: [TopologyNode] { nodes.filter { $0.kind == .host } }
    var orphanIDs: [String] {
        let linked = Set(edges.flatMap { [$0.from, $0.to] })
        return nodes.filter { !linked.contains($0.id) }.map(\.id)
    }
}

struct TopologyLayout: Equatable, Sendable {
    static let nodeSize = (width: 196.0, height: 54.0)
    static let columnGap = 74.0
    static let rowGap = 22.0
    static let margin = 36.0

    let positions: [String: TopologyPoint]
    let columns: [String: Int]
    let size: (width: Double, height: Double)

    static func == (lhs: TopologyLayout, rhs: TopologyLayout) -> Bool {
        lhs.positions == rhs.positions && lhs.columns == rhs.columns
            && lhs.size.width == rhs.size.width && lhs.size.height == rhs.size.height
    }

    func point(_ id: String) -> TopologyPoint? { positions[id] }
}

enum TopologyModel {
    static let hostPrefix = "host:"
    static let proxyPrefix = "proxy:"
    static let tunnelPrefix = "tunnel:"

    static func hostID(_ alias: String) -> String { hostPrefix + alias }
    static func proxyID(_ id: String) -> String { proxyPrefix + id }
    static func tunnelID(_ id: UUID) -> String { tunnelPrefix + id.uuidString }

    /// Builds the read-only graph from the state the workspace already holds.
    /// Nothing is written, nothing is connected and no request is sent.
    @MainActor
    static func graph(of workspace: Workspace) -> TopologyGraph {
        build(hosts: workspace.hosts, proxies: workspace.proxies,
              rules: workspace.tunnels.rules, stats: workspace.tunnels.stats,
              statsAvailable: workspace.tunnels.capability == .live,
              connections: workspace.connections, online: workspace.available)
    }

    static func build(hosts: [Host], proxies: [HostProxy], rules: [ForwardRule],
                      stats: [UUID: ForwardStats], statsAvailable: Bool,
                      connections: [Connection], online: Bool) -> TopologyGraph {
        var nodes: [TopologyNode] = []
        var edges: [TopologyEdge] = []
        var issues: [TopologyIssue] = []

        // Duplicate aliases are not two hosts: the daemon keys hosts by name.
        // Keep the first entry and report the duplicate instead of drawing two
        // nodes with the same identity.
        var seenHosts = Set<String>()
        var hostMap: [String: Host] = [:]
        var uniqueHosts: [Host] = []
        for host in hosts {
            if seenHosts.insert(host.name).inserted {
                uniqueHosts.append(host)
                hostMap[host.name] = host
            } else {
                issues.append(TopologyIssue(id: "duplicate-host:\(host.name)", kind: .duplicateHost,
                                            message: L("主机别名重复：\(host.name)（只显示第一条）"),
                                            nodeIDs: [hostID(host.name)]))
            }
        }
        var proxyMap: [String: HostProxy] = [:]
        for proxy in proxies {
            if proxyMap[proxy.id] == nil {
                proxyMap[proxy.id] = proxy
            } else {
                issues.append(TopologyIssue(id: "duplicate-proxy:\(proxy.id)", kind: .duplicateProxy,
                                            message: L("代理 ID 重复：\(proxy.id)（只显示第一条）"),
                                            nodeIDs: [proxyID(proxy.id)]))
            }
        }

        // Jump cycles: a jump cycle makes the dependency chain unusable, so it
        // is reported once per cycle and the nodes involved are marked.
        let cycles = jumpCycles(hosts: uniqueHosts.map(\.name), jump: { hostMap[$0]?.jumpHost })
        var cycleHosts = Set<String>()
        for cycle in cycles {
            cycleHosts.formUnion(cycle)
            let ordered = cycle.sorted()
            issues.append(TopologyIssue(id: "cycle:" + ordered.joined(separator: ","), kind: .cycle,
                                        message: L("跳板关系形成循环：\(ordered.joined(separator: " → "))"),
                                        nodeIDs: ordered.map(hostID)))
        }

        let connectionMap = Dictionary(connections.map { ($0.host, $0) }, uniquingKeysWith: { first, _ in first })

        for host in uniqueHosts {
            var missing: [String] = []
            var jump: String?
            if let target = host.jumpHost, !target.isEmpty {
                if target == host.name {
                    missing.append(L("跳板机指向自身：\(target)"))
                    issues.append(TopologyIssue(id: "self-jump:\(host.name)", kind: .selfJump,
                                                message: L("主机 \(host.name) 的跳板机指向自身。"),
                                                nodeIDs: [hostID(host.name)]))
                } else if hostMap[target] != nil {
                    jump = target
                    let edge = TopologyEdge(id: "\(hostID(host.name))|\(hostID(target))|jump",
                                            from: hostID(host.name), to: hostID(target),
                                            kind: .jump, label: L("经 \(target) 跳板"))
                    edges.append(edge)
                } else {
                    missing.append(L("缺少跳板机：\(target)"))
                    issues.append(TopologyIssue(id: "missing-jump:\(host.name):\(target)", kind: .missingJump,
                                                message: L("主机 \(host.name) 引用的跳板机「\(target)」不存在。"),
                                                nodeIDs: [hostID(host.name)]))
                }
            }
            var proxy: HostProxy?
            if let id = host.proxyId, !id.isEmpty {
                if let found = proxyMap[id] {
                    proxy = found
                    edges.append(TopologyEdge(id: "\(hostID(host.name))|\(proxyID(id))|proxy",
                                              from: hostID(host.name), to: proxyID(id),
                                              kind: .proxy, label: L("经代理 \(found.name)")))
                } else {
                    missing.append(L("缺少代理：\(id)"))
                    issues.append(TopologyIssue(id: "missing-proxy:\(host.name):\(id)", kind: .missingProxy,
                                                message: L("主机 \(host.name) 引用的代理「\(id)」不存在。"),
                                                nodeIDs: [hostID(host.name)]))
                }
            }
            let runtime: TopologyRuntime
            if !online {
                runtime = .unknown
            } else if let entry = connectionMap[host.name] {
                if entry.reconnecting {
                    runtime = .reconnecting
                } else if entry.connected && entry.healthy {
                    runtime = .connected
                } else if entry.connected && !entry.healthy {
                    runtime = .degraded
                } else if entry.lastError != nil {
                    runtime = .failed
                } else {
                    runtime = .notConnected
                }
            } else {
                runtime = .notConnected
            }
            var facts = [
                TopologyFact(label: L("别名"), value: host.name),
                TopologyFact(label: L("地址"), value: host.address),
                TopologyFact(label: L("分组"), value: host.group ?? "default")
            ]
            if let jump { facts.append(TopologyFact(label: L("跳板机"), value: jump)) }
            else if let raw = host.jumpHost, !raw.isEmpty { facts.append(TopologyFact(label: L("跳板机（缺失）"), value: raw)) }
            if let proxy { facts.append(TopologyFact(label: L("代理"), value: "\(proxy.name) · \(proxy.protocolName.uppercased())")) }
            else if let raw = host.proxyId, !raw.isEmpty { facts.append(TopologyFact(label: L("代理（缺失）"), value: raw)) }
            if let error = connectionMap[host.name]?.lastError { facts.append(TopologyFact(label: L("连接错误"), value: error)) }
            if cycleHosts.contains(host.name) { facts.append(TopologyFact(label: L("提示"), value: L("处于跳板循环中"))) }
            for item in missing { facts.append(TopologyFact(label: L("缺失引用"), value: item)) }
            let subtitle = [host.user.map { "\($0)@\(host.host)" } ?? host.host,
                            host.port.map { ":\($0)" } ?? ""].joined()
            nodes.append(TopologyNode(id: hostID(host.name), kind: .host, label: host.name,
                                      subtitle: subtitle, runtime: runtime, jumpHost: jump ?? host.jumpHost,
                                      viaHost: nil, missingReferences: missing,
                                      inCycle: cycleHosts.contains(host.name), alias: host.name, facts: facts))
        }

        // Proxies: only listed when the daemon returned them. An unreferenced
        // proxy is still a real configured object and appears isolated.
        for proxy in proxyMap.values.sorted(by: { $0.id < $1.id }) {
            let referencing = uniqueHosts.filter { $0.proxyId == proxy.id }.count
            nodes.append(TopologyNode(
                id: proxyID(proxy.id), kind: .proxy, label: proxy.name,
                subtitle: "\(proxy.protocolName.uppercased()) · \(proxy.host):\(proxy.port)",
                runtime: online ? .unknown : .unknown, jumpHost: nil, viaHost: nil,
                missingReferences: [], inCycle: false, alias: nil,
                facts: [
                    TopologyFact(label: "ID", value: proxy.id),
                    TopologyFact(label: L("协议"), value: proxy.protocolName.uppercased()),
                    TopologyFact(label: L("地址"), value: "\(proxy.host):\(proxy.port)"),
                    TopologyFact(label: L("用户名"), value: proxy.username ?? L("未提供")),
                    TopologyFact(label: L("引用主机"), value: L("\(referencing) 台"))
                ]))
        }

        for rule in rules.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let id = tunnelID(rule.id)
            var missing: [String] = []
            if hostMap[rule.host] != nil {
                edges.append(TopologyEdge(id: "\(hostID(rule.host))|\(id)|tunnel",
                                          from: hostID(rule.host), to: id,
                                          kind: .tunnel, label: rule.label))
            } else {
                missing.append(L("所属主机不存在：\(rule.host)"))
                issues.append(TopologyIssue(id: "missing-tunnel-host:\(id):\(rule.host)", kind: .missingJump,
                                            message: L("隧道「\(rule.label)」所属主机「\(rule.host)」不存在。"),
                                            nodeIDs: [id]))
            }
            var via: String?
            if let target = rule.via, !target.isEmpty {
                if hostMap[target] != nil {
                    via = target
                    edges.append(TopologyEdge(id: "\(id)|\(hostID(target))|tunnelVia",
                                              from: id, to: hostID(target),
                                              kind: .tunnelVia, label: L("经 \(target)")))
                } else {
                    missing.append(L("缺少跳板机：\(target)"))
                    issues.append(TopologyIssue(id: "missing-via:\(id):\(target)", kind: .missingVia,
                                                message: L("隧道「\(rule.label)」引用的跳板机「\(target)」不存在。"),
                                                nodeIDs: [id]))
                }
            }
            let state = statsAvailable ? stats[rule.id] : nil
            let runtime: TopologyRuntime
            if !online || !statsAvailable {
                runtime = .unknown
            } else if let state {
                switch state.state {
                case .active: runtime = .active
                case .starting: runtime = .starting
                case .stopped: runtime = .stopped
                case .error, .stoppingError: runtime = .failed
                }
            } else {
                runtime = .unknown
            }
            let direction = rule.direction
            var facts = [
                TopologyFact(label: L("方向"), value: direction.title),
                TopologyFact(label: L("所属主机"), value: rule.host),
                TopologyFact(label: L("绑定端口"), value: rule.bindPort == 0 ? L("自动分配") : "\(rule.bindPort)"),
                TopologyFact(label: L("目标"), value: "\(rule.targetHost):\(rule.targetPort)"),
                TopologyFact(label: L("实时状态"), value: statsAvailable ? (state?.state.title ?? L("未知")) : L("此 daemon 不提供隧道统计"))
            ]
            if let port = state?.listeningPort { facts.append(TopologyFact(label: L("实际监听端口"), value: "\(port)")) }
            if let state, statsAvailable {
                facts.append(TopologyFact(label: L("连接数"), value: "\(state.connections)"))
                facts.append(TopologyFact(label: L("流量"), value: "↑\(state.bytesTx) B · ↓\(state.bytesRx) B"))
            }
            if let via { facts.append(TopologyFact(label: L("经跳板"), value: via)) }
            for item in missing { facts.append(TopologyFact(label: L("缺失引用"), value: item)) }
            nodes.append(TopologyNode(
                id: id, kind: .tunnel, label: rule.label,
                subtitle: "\(rule.host) · \(rule.direction.flag) \(rule.targetHost):\(rule.targetPort)",
                runtime: runtime, jumpHost: nil, viaHost: via,
                missingReferences: missing, inCycle: false, alias: rule.host, facts: facts))
        }

        return TopologyGraph(nodes: nodes, edges: edges, issues: issues, online: online,
                             statsAvailable: statsAvailable)
    }

    /// Finds every cycle in the jump-host function graph. Each host has at most
    /// one outgoing jump edge, so a simple color walk is enough.
    static func jumpCycles(hosts: [String], jump: (String) -> String?) -> [[String]] {
        var color: [String: Int] = [:] // 0 unseen, 1 visiting, 2 done
        var cycles: [[String]] = []
        var seenKeys = Set<String>()
        for start in hosts.sorted() where color[start] == nil {
            var path: [String] = []
            var index: [String: Int] = [:]
            var current: String? = start
            while let name = current {
                if color[name] == 2 { break }
                if let at = index[name] {
                    let cycle = Array(path[at...])
                    let key = cycle.sorted().joined(separator: ",")
                    if seenKeys.insert(key).inserted { cycles.append(cycle) }
                    break
                }
                if color[name] == 1 { break }
                color[name] = 1
                index[name] = path.count
                path.append(name)
                current = jump(name)
            }
            for name in path { color[name] = 2 }
        }
        return cycles
    }

    /// Deterministic layered layout:
    /// - hosts in columns by jump-chain depth (a jump host sits left of the
    ///   host that uses it), cycle members fall back to depth 0;
    /// - proxies after the host columns; tunnels after proxies;
    /// - rows sorted by stable identity.
    /// Same input always yields the same positions, so a refresh does not make
    /// existing nodes jump around.
    static func layout(_ graph: TopologyGraph) -> TopologyLayout {
        let hostByName = Dictionary(graph.nodes.filter { $0.kind == .host }.map { ($0.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
        var depth: [String: Int] = [:]

        func hostDepth(_ id: String, stack: Set<String>) -> Int {
            if let known = depth[id] { return known }
            guard !stack.contains(id), let node = hostByName[id],
                  let jump = node.jumpHost, let target = hostByName[hostID(jump)]?.id else {
                depth[id] = 0
                return 0
            }
            if stack.contains(target) || node.inCycle {
                depth[id] = 0
                return 0
            }
            var next = stack
            next.insert(id)
            let value = min(8, hostDepth(target, stack: next) + 1)
            depth[id] = value
            return value
        }
        for node in graph.nodes where node.kind == .host {
            _ = hostDepth(node.id, stack: [])
        }
        let maxHostDepth = depth.values.max() ?? 0
        let proxyColumn = maxHostDepth + 1
        let tunnelColumn = maxHostDepth + 2

        var columns: [String: Int] = [:]
        for node in graph.nodes {
            switch node.kind {
            case .host: columns[node.id] = depth[node.id] ?? 0
            case .proxy: columns[node.id] = proxyColumn
            case .tunnel: columns[node.id] = tunnelColumn
            }
        }
        let grouped = Dictionary(grouping: graph.nodes) { columns[$0.id] ?? 0 }
        var positions: [String: TopologyPoint] = [:]
        let columnStep = TopologyLayout.nodeSize.width + TopologyLayout.columnGap
        let rowStep = TopologyLayout.nodeSize.height + TopologyLayout.rowGap
        var maxRows = 0
        for column in grouped.keys.sorted() {
            let ordered = (grouped[column] ?? []).sorted { left, right in
                if left.kind != right.kind { return left.kind.rawValue < right.kind.rawValue }
                if left.label != right.label {
                    return left.label.localizedStandardCompare(right.label) == .orderedAscending
                }
                return left.id < right.id
            }
            maxRows = max(maxRows, ordered.count)
            for (row, node) in ordered.enumerated() {
                positions[node.id] = TopologyPoint(
                    x: TopologyLayout.margin + Double(column) * columnStep,
                    y: TopologyLayout.margin + Double(row) * rowStep)
            }
        }
        let width = TopologyLayout.margin * 2
            + (Double((columns.values.max() ?? 0) + 1)) * columnStep - TopologyLayout.columnGap
        let height = TopologyLayout.margin * 2
            + Double(max(1, maxRows)) * rowStep - TopologyLayout.rowGap
        return TopologyLayout(positions: positions, columns: columns,
                              size: (max(width, 320), max(height, 200)))
    }
}
